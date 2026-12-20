package com.joylada.mahwafetch

import android.app.job.JobParameters
import android.app.job.JobService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.RequiresApi
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.IdentityHashMap

/** API 34+ adapter. Notification attachment and stop arbitration stay on the JobService main thread. */
class UserInitiatedDownloadJobService : JobService() {
    private class Invocation(
        val params: JobParameters,
        val batchId: String,
        val cancellation: BatchCancellation,
    ) {
        val state = UidtInvocationState(cancellation)
        lateinit var arbitration: UidtInvocationArbitration
        var job: Job? = null
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val invocations = IdentityHashMap<JobParameters, Invocation>()
    private lateinit var serviceScope: CoroutineScope

    override fun onCreate() {
        super.onCreate()
        serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    }

    override fun onStartJob(params: JobParameters): Boolean {
        if (Build.VERSION.SDK_INT < 34) return false
        val batchId = params.extras.getString(BatchWorker.EXTRA_BATCH_ID).orEmpty()
        DownloadNotifications.ensureChannel(this)
        attachNotification(params, batchId)

        val cancellation = BatchExecutionRegistry.signal(batchId)
        val invocation = Invocation(params, batchId, cancellation)
        invocation.arbitration = UidtInvocationArbitration(
            postToMain = { block -> mainHandler.post { block() } },
            onFinished = {
                invocations.remove(params)
                try {
                    jobFinished(params, invocation.state.wantsReschedule())
                } finally {
                    BatchExecutionRegistry.clear(batchId, cancellation)
                }
            },
        )
        invocations[params] = invocation
        invocation.job = serviceScope.launch {
            var coordinator: SchedulingCoordinator? = null
            try {
                if (batchId.isNotBlank() && params.jobId == UIDT_JOB_ID) {
                    val identity = "job:${params.jobId}:$batchId"
                    val activeCoordinator = SchedulingCoordinatorHolder.get(applicationContext)
                    coordinator = activeCoordinator
                    val manifest = withContext(Dispatchers.IO) {
                        activeCoordinator.enterAdapter(SchedulerBranch.UIDT, batchId, identity) {
                            invocation.state.markRetryQueryEligible()
                        }
                    }
                    if (manifest != null && !manifest.state.isTerminal()) {
                        invocation.state.markValidatedActiveBatch()
                        activeCoordinator.runAcceptedBatch(manifest, cancellation, invocation.state::recordRunnerResult)
                    } else {
                        invocation.state.markPermanentFailure()
                    }
                } else {
                    invocation.state.markPermanentFailure()
                }
            } catch (_: BatchAdapterRetryException) {
                // Durable RETRY_PREPARING remains reserved; exact current UIDT job requests platform backoff.
                invocation.state.markRetryQueryEligible()
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                invocation.state.recordCancellation()
                throw cancelled
            } catch (failure: Exception) {
                val result = BatchRunResult.Failure(
                    failure.message ?: "UIDT batch failed.", failure.batchFailureKind(),
                )
                invocation.state.recordRunnerResult(result)
                Log.e(TAG, "UIDT batch $batchId failed", failure)
                if (invocation.state.identityValidated) {
                    val activeCoordinator = coordinator
                    if (activeCoordinator != null) withContext(kotlinx.coroutines.NonCancellable) {
                        try {
                            activeCoordinator.finishBatch(batchId, result)
                        } catch (persistFailure: Exception) {
                            Log.e(TAG, "Could not persist UIDT failure for batch $batchId", persistFailure)
                        }
                    }
                }
            } finally {
                postTerminal(invocation)
            }
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        val invocation = invocations[params] ?: return false
        var reschedule = false
        val stopped = invocation.arbitration.stop {
            if (Build.VERSION.SDK_INT >= 31) Log.d(TAG, "UIDT stop reason=${params.stopReason}")
            reschedule = invocation.state.stopAndWantsReschedule()
            invocation.job?.cancel()
            invocations.remove(params)
            BatchExecutionRegistry.clear(invocation.batchId, invocation.cancellation)
        }
        if (!stopped) return false
        return reschedule
    }

    override fun onDestroy() {
        serviceScope.cancel()
        super.onDestroy()
    }

    private fun postTerminal(invocation: Invocation) {
        invocation.arbitration.postTerminal()
    }

    @RequiresApi(34)
    private fun attachNotification(params: JobParameters, batchId: String) {
        setNotification(
            params,
            DownloadNotifications.NOTIFICATION_ID,
            DownloadNotifications.notification(this, batchId),
            JobService.JOB_END_NOTIFICATION_POLICY_DETACH,
        )
    }

    private companion object {
        const val UIDT_JOB_ID = 0x4D46
        const val TAG = "MahwaFetchJob"
    }
}

internal fun uidtStopIsRecoverable(
    identityValidated: Boolean,
    batchKnownNonterminal: Boolean,
    explicitlyCancelled: Boolean,
    permanentFailure: Boolean,
): Boolean = identityValidated && batchKnownNonterminal && !explicitlyCancelled && !permanentFailure

internal fun shouldRescheduleUidt(
    identityValidated: Boolean,
    batchKnownNonterminal: Boolean,
    recoverableInterruption: Boolean,
    explicitlyCancelled: Boolean,
    permanentFailure: Boolean,
): Boolean = uidtStopIsRecoverable(
    identityValidated,
    batchKnownNonterminal,
    explicitlyCancelled,
    permanentFailure,
) && recoverableInterruption
