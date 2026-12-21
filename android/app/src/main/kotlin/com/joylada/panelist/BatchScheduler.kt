package com.joylada.panelist

import android.app.job.JobInfo
import android.app.job.JobScheduler
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import androidx.annotation.RequiresApi
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.workDataOf
import java.util.UUID
import java.util.concurrent.TimeUnit

/** Queue slot n uses job ID UIDT_JOB_ID + n. */
const val UIDT_JOB_ID = 0x4D46

private fun workName(slot: Int) = if (slot == 0) "up-manga-active-batch" else "up-manga-active-batch-$slot"

/** User-initiated data transfer jobs from API 34, WorkManager below. Call off the main thread. */
class BatchScheduler(private val context: Context) {
    private val jobs = context.getSystemService(JobScheduler::class.java)
    private val work by lazy { WorkManager.getInstance(context) }

    fun submit(branch: String, identity: String, batchId: String, slot: Int, wifiOnly: Boolean): Boolean {
        if (branch == "UIDT") return Build.VERSION.SDK_INT >= 34 && scheduleJob(batchId, slot, wifiOnly)
        val request = OneTimeWorkRequestBuilder<BatchWorker>()
            .setId(UUID.fromString(identity))
            .setInputData(workDataOf(BatchWorker.INPUT_BATCH_ID to batchId, BatchWorker.INPUT_SLOT to slot))
            .setConstraints(
                Constraints.Builder()
                    .setRequiredNetworkType(if (wifiOnly) NetworkType.UNMETERED else NetworkType.CONNECTED)
                    .build(),
            )
            .addTag(tag(batchId))
            .build()
        work.enqueueUniqueWork(workName(slot), ExistingWorkPolicy.KEEP, request).result.get(TIMEOUT_S, TimeUnit.SECONDS)
        return true
    }

    fun query(branch: String, identity: String, batchId: String, slot: Int): Map<String, String?> {
        if (branch == "UIDT") {
            return if (Build.VERSION.SDK_INT >= 34) queryJob(identity, batchId) else observation("different", identity)
        }
        val infos = workInfos(slot)
        val exact = infos.firstOrNull { it.id.toString() == identity }
        val running = infos.firstOrNull { !it.state.isFinished }
        return when {
            exact != null && tag(batchId) !in exact.tags -> observation("different", exact.id.toString())
            exact != null && !exact.state.isFinished -> observation("unfinished")
            exact != null -> observation("terminal", exact.state.name)
            running != null -> observation("different", running.id.toString())
            else -> observation("absent")
        }
    }

    fun cancel(branch: String, identity: String, batchId: String, slot: Int): Any? {
        if (branch == "UIDT") {
            if (Build.VERSION.SDK_INT >= 34 && queryJob(identity, batchId)["kind"] == "unfinished") jobs.cancel(UIDT_JOB_ID + slot)
            return null
        }
        val id = runCatching { UUID.fromString(identity) }.getOrNull() ?: return null
        val exact = workInfos(slot).any { !it.state.isFinished && it.id == id && tag(batchId) in it.tags }
        if (exact) work.cancelWorkById(id).result.get(TIMEOUT_S, TimeUnit.SECONDS)
        return null
    }

    private fun workInfos(slot: Int): List<WorkInfo> =
        work.getWorkInfosForUniqueWork(workName(slot)).get(TIMEOUT_S, TimeUnit.SECONDS)

    private fun tag(batchId: String) = "up-manga-batch:$batchId"

    private fun observation(kind: String, detail: String? = null) = mapOf("kind" to kind, "detail" to detail)

    @RequiresApi(34)
    private fun scheduleJob(batchId: String, slot: Int, wifiOnly: Boolean): Boolean {
        val job = JobInfo.Builder(UIDT_JOB_ID + slot, ComponentName(context, UserInitiatedDownloadJobService::class.java))
            .setUserInitiated(true)
            .setRequiredNetworkType(if (wifiOnly) JobInfo.NETWORK_TYPE_UNMETERED else JobInfo.NETWORK_TYPE_ANY)
            .setExtras(PersistableBundle().apply { putString(BatchWorker.EXTRA_BATCH_ID, batchId) })
            .build()
        return try {
            jobs.schedule(job) == JobScheduler.RESULT_SUCCESS
        } catch (_: IllegalArgumentException) {
            false
        } catch (_: SecurityException) {
            false
        }
    }

    @RequiresApi(34)
    private fun queryJob(identity: String, batchId: String): Map<String, String?> {
        val jobId = identity.removePrefix("job:").substringBefore(':').toIntOrNull()
            ?: return observation("different", identity)
        val found = jobs.getPendingJob(jobId) ?: jobs.allPendingJobs.firstOrNull { it.id == jobId }
            ?: return observation("absent")
        val foundBatch = found.extras.getString(BatchWorker.EXTRA_BATCH_ID)
        val exact = identity == "job:$jobId:$batchId" && foundBatch == batchId
        return if (exact) observation("unfinished") else observation("different", "job:$jobId:$foundBatch")
    }

    private companion object {
        const val TIMEOUT_S = 20L
    }
}
