package com.joylada.panelist

import android.app.job.JobParameters
import android.app.job.JobService
import android.os.Build
import android.util.Log
import java.util.IdentityHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/** API 34+ adapter. Everything here runs on the main thread, so stop and completion cannot race. */
class UserInitiatedDownloadJobService : JobService() {
    private class Invocation(val number: Int, val batchId: String) {
        /** Latest answer from Dart to "if the system stops this now, reschedule it?". */
        var rescheduleIfStopped = false
        var job: Job? = null
    }

    private val invocations = IdentityHashMap<JobParameters, Invocation>()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    override fun onStartJob(params: JobParameters): Boolean {
        if (Build.VERSION.SDK_INT < 34) return false
        val batchId = params.extras.getString(BatchWorker.EXTRA_BATCH_ID).orEmpty()
        val slot = params.jobId - UIDT_JOB_ID
        setNotification(
            params,
            DownloadNotifications.id(slot),
            DownloadNotifications.notification(this, batchId),
            JOB_END_NOTIFICATION_POLICY_DETACH,
        )
        val invocation = Invocation(numbers.incrementAndGet(), batchId)
        invocations[params] = invocation
        live[invocation.number] = invocation
        val engine = AppEngine.get(applicationContext)
        invocation.job = scope.launch {
            val identity = "job:${params.jobId}:$batchId"
            val reschedule = try {
                engine.call(
                    "runJob",
                    mapOf("invocation" to invocation.number, "slot" to slot, "batchId" to batchId, "identity" to identity),
                ) as Boolean
            } catch (failure: Exception) {
                Log.e(TAG, "UIDT batch $batchId failed", failure)
                invocation.rescheduleIfStopped
            }
            live.remove(invocation.number)
            if (invocations.remove(params) != null) {
                jobFinished(params, reschedule && batchId !in engine.cancelledBatches)
            }
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        val invocation = invocations.remove(params) ?: return false
        if (Build.VERSION.SDK_INT >= 31) Log.d(TAG, "UIDT stop reason=${params.stopReason}")
        live.remove(invocation.number)
        invocation.job?.cancel()
        val engine = AppEngine.get(applicationContext)
        engine.post("stop", mapOf("batchId" to invocation.batchId))
        return invocation.rescheduleIfStopped && invocation.batchId !in engine.cancelledBatches
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }

    companion object {
        private const val TAG = "PanelistJob"
        private val numbers = AtomicInteger()
        private val live = HashMap<Int, Invocation>()

        /** Main thread only. */
        fun updateState(number: Int, rescheduleIfStopped: Boolean) {
            live[number]?.rescheduleIfStopped = rescheduleIfStopped
        }
    }
}
