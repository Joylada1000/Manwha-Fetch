package com.joylada.panelist

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.withContext

class BatchWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        val batchId = inputData.getString(INPUT_BATCH_ID) ?: return Result.failure()
        val slot = inputData.getInt(INPUT_SLOT, 0)
        setForeground(DownloadNotifications.foregroundInfo(applicationContext, slot, batchId))
        if ("up-manga-batch:$batchId" !in tags) return Result.failure()
        val engine = withContext(Dispatchers.Main) { AppEngine.get(applicationContext) }
        return try {
            when (engine.call("runWork", mapOf("slot" to slot, "batchId" to batchId, "identity" to id.toString()))) {
                "success" -> Result.success()
                "failure" -> Result.failure()
                else -> Result.retry()
            }
        } catch (_: TimeoutCancellationException) {
            Result.retry()
        } catch (stopped: CancellationException) {
            engine.post("stop", mapOf("batchId" to batchId))
            throw stopped
        } catch (_: Exception) {
            Result.retry()
        }
    }

    companion object {
        const val INPUT_BATCH_ID = "batch_id"
        const val INPUT_SLOT = "slot"
        const val EXTRA_BATCH_ID = "batch_id"
    }
}
