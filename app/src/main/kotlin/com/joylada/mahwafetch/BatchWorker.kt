package com.joylada.mahwafetch

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext

class BatchWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    private val workerTags = params.tags

    @OptIn(InternalCoroutinesApi::class)
    override suspend fun doWork(): Result {
        val batchId = inputData.getString(INPUT_BATCH_ID) ?: return Result.failure()
        setForeground(DownloadNotifications.foregroundInfo(applicationContext, batchId))

        val expectedTag = "up-manga-batch:$batchId"
        if (expectedTag !in workerTags) return Result.failure()
        val coordinator = SchedulingCoordinatorHolder.get(applicationContext)
        val manifest = try {
            coordinator.enterAdapter(SchedulerBranch.WORK_MANAGER, batchId, id.toString())
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: BatchAdapterRetryException) {
            return Result.retry()
        } catch (failure: Exception) {
            return failureResult(failure)
        } ?: return Result.failure()
        if (manifest.state == BatchState.FAILED) return Result.failure()

        val cancellation = BatchExecutionRegistry.signal(batchId)
        val workerJob = currentCoroutineContext()[Job]
        val stopBridge = workerJob?.invokeOnCompletion(
            onCancelling = true,
            invokeImmediately = true,
        ) { cause -> if (cause is CancellationException) cancellation.cancel(explicit = false) }
        try {
            val result = coordinator.runAcceptedBatch(manifest, cancellation)
            return when (result) {
                BatchRunResult.Complete -> Result.success()
                is BatchRunResult.Failure -> if (result.recoverable) Result.retry() else Result.failure()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            return failureResult(failure)
        } finally {
            stopBridge?.dispose()
            BatchExecutionRegistry.clear(batchId, cancellation)
        }
    }

    companion object {
        const val INPUT_BATCH_ID = "batch_id"
        const val EXTRA_BATCH_ID = "batch_id"
    }

    private fun failureResult(failure: Exception): Result =
        if (failure.batchFailureKind() == BatchFailureKind.RETRYABLE) Result.retry() else Result.failure()
}
