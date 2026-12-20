package com.joylada.mahwafetch

import android.content.Context
import android.system.Os
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.workDataOf
import androidx.lifecycle.Observer
import androidx.work.WorkInfo
import java.io.BufferedWriter
import java.io.File
import java.io.FileDescriptor
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStreamWriter
import java.nio.charset.StandardCharsets
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume
import org.json.JSONArray
import org.json.JSONObject

internal enum class SchedulerBranch { UIDT, WORK_MANAGER }
private const val UIDT_JOB_ID = 0x4D46

internal enum class BatchState {
    SCHEDULE_PENDING,
    RETRY_PREPARING,
    SCHEDULED,
    SCHEDULE_FAILED,
    INTERRUPTED,
    RUNNING,
    COMPLETE,
    FAILED,
    CANCELLED,
}

internal enum class ChapterRunState { QUEUED, DOWNLOADING, PACKAGING, PUBLISHING, COMPLETE, FAILED, CANCELLED }
internal enum class BatchFailureKind { RETRYABLE, PERMANENT, CANCELLED }
private const val BATCH_MANIFEST_SCHEMA_VERSION = 8

internal data class BatchChapterRecord(
    val title: String,
    val url: String,
    val number: String?,
    val state: ChapterRunState = ChapterRunState.QUEUED,
    val workDirectory: String? = null,
    val packagePath: String? = null,
    val publicationStateJson: String? = null,
    val error: String? = null,
    val publishedUri: String? = null,
    val publishedName: String? = null,
    val publishedLength: Long? = null,
    val publishedSha256: String? = null,
    val pagesCompleted: Int = 0,
    val totalPages: Int? = null,
    val retryCleanupPending: Boolean = false,
    val failureKind: BatchFailureKind? = null,
    val mangaDexChapterId: String? = null,
    val scanlationGroupCredits: List<String> = emptyList(),
)

internal data class BatchManifest(
    val batchId: String,
    val storyUrl: String,
    val outputFormat: String,
    val destinationUri: String,
    val chapters: List<BatchChapterRecord>,
    val state: BatchState,
    val ownsActiveSlot: Boolean,
    val schedulerBranch: SchedulerBranch,
    val schedulerIdentity: String,
    val scheduleAttempts: Int,
    val error: String? = null,
    val schemaVersion: Int = BATCH_MANIFEST_SCHEMA_VERSION,
    val sourceWorkBatchId: String? = null,
    val chapterConcurrency: Int = 2,
    val storyName: String? = null,
)

internal data class BatchRequest(
    val storyUrl: String,
    val outputFormat: ChapterOutputFormat,
    val destinationUri: String,
    val chapters: List<UpMangaChapter>,
    val chapterConcurrency: Int = 2,
)

internal interface ManifestIo {
    fun sync(fd: FileDescriptor)
    fun rename(source: String, destination: String)
    fun delete(file: File): Boolean
}

private object SystemManifestIo : ManifestIo {
    override fun sync(fd: FileDescriptor) = fd.sync()
    override fun rename(source: String, destination: String) = Os.rename(source, destination)
    override fun delete(file: File): Boolean = file.delete()
}

/** One app-private manifest is the batch record and the active-owner guard. */
internal class BatchStore(
    private val root: File,
    private val io: ManifestIo = SystemManifestIo,
) {
    @Synchronized
    fun read(batchId: String): BatchManifest? {
        requireSafeBatchId(batchId)
        val directory = File(root, batchId)
        val file = File(directory, MANIFEST_NAME)
        if (!file.exists()) return null
        return readFinal(directory, file)
    }

    @Synchronized
    fun readAll(): List<BatchManifest> {
        if (!root.exists()) return emptyList()
        return root.listFiles()?.asSequence()
            ?.filter(File::isDirectory)
            ?.mapNotNull { directory -> File(directory, MANIFEST_NAME).takeIf(File::exists)?.let { readFinal(directory, it) } }
            ?.toList().orEmpty()
    }

    @Synchronized
    fun save(manifest: BatchManifest) {
        requireSafeBatchId(manifest.batchId)
        require(manifest.schemaVersion == BATCH_MANIFEST_SCHEMA_VERSION) { "Unsupported batch manifest schema." }
        val directory = File(root, manifest.batchId)
        if (!directory.exists() && !directory.mkdirs()) throw IOException("Cannot create batch directory")
        val target = File(directory, MANIFEST_NAME)
        val temp = File(directory, TEMP_NAME)
        try {
            FileOutputStream(temp).use { stream ->
                OutputStreamWriter(stream, StandardCharsets.UTF_8).buffered().use { writer: BufferedWriter ->
                    writer.write(encode(manifest))
                    writer.flush()
                    io.sync(stream.fd)
                }
            }
            io.rename(temp.absolutePath, target.absolutePath)
        } catch (failure: Exception) {
            if (temp.exists()) io.delete(temp)
            throw failure
        }
    }

    private fun encode(manifest: BatchManifest): String = JSONObject().apply {
        put("schemaVersion", manifest.schemaVersion)
        put("batchId", manifest.batchId)
        put("storyUrl", manifest.storyUrl)
        put("storyName", manifest.storyName)
        put("outputFormat", manifest.outputFormat)
        put("destinationUri", manifest.destinationUri)
        put("chapters", JSONArray().apply {
            manifest.chapters.forEach { chapter ->
                put(JSONObject().apply {
                    put("title", chapter.title)
                    put("url", chapter.url)
                    put("number", chapter.number)
                    put("state", chapter.state.name)
                    put("workDirectory", chapter.workDirectory)
                    put("packagePath", chapter.packagePath)
                    put("publicationStateJson", chapter.publicationStateJson)
                    put("error", chapter.error)
                    put("publishedUri", chapter.publishedUri)
                    put("publishedName", chapter.publishedName)
                    put("publishedLength", chapter.publishedLength)
                    put("publishedSha256", chapter.publishedSha256)
                    put("pagesCompleted", chapter.pagesCompleted)
                    put("totalPages", chapter.totalPages)
                    put("retryCleanupPending", chapter.retryCleanupPending)
                    put("failureKind", chapter.failureKind?.name)
                    put("mangaDexChapterId", chapter.mangaDexChapterId)
                    put("scanlationGroupCredits", JSONArray(chapter.scanlationGroupCredits))
                })
            }
        })
        put("state", manifest.state.name)
        put("ownsActiveSlot", manifest.ownsActiveSlot)
        put("schedulerBranch", manifest.schedulerBranch.name)
        put("schedulerIdentity", manifest.schedulerIdentity)
        put("scheduleAttempts", manifest.scheduleAttempts)
        put("error", manifest.error)
        put("sourceWorkBatchId", manifest.sourceWorkBatchId)
        put("chapterConcurrency", manifest.chapterConcurrency)
    }.toString()

    private fun readFinal(directory: File, file: File): BatchManifest {
        val manifest = decode(file.readText(StandardCharsets.UTF_8))
        if (manifest.batchId != directory.name) throw IOException("Batch manifest identity does not match its directory.")
        val staleTemp = File(directory, TEMP_NAME)
        if (staleTemp.exists() && !io.delete(staleTemp)) throw IOException("Could not remove stale batch manifest temp file.")
        return manifest
    }

    private fun decode(text: String): BatchManifest {
        val json = JSONObject(text)
        val schemaVersion = json.optInt("schemaVersion", LEGACY_SCHEMA_VERSION)
        if (schemaVersion !in LEGACY_SCHEMA_VERSION..CURRENT_SCHEMA_VERSION) throw IOException("Unsupported batch manifest schema.")
        val chaptersJson = json.getJSONArray("chapters")
        val chapters = buildList(chaptersJson.length()) {
            for (index in 0 until chaptersJson.length()) {
                val item = chaptersJson.getJSONObject(index)
                add(BatchChapterRecord(
                    title = item.getString("title"),
                    url = item.getString("url"),
                    number = item.optString("number").takeIf(String::isNotEmpty),
                    state = runCatching { ChapterRunState.valueOf(item.optString("state", ChapterRunState.QUEUED.name)) }
                        .getOrElse { throw IOException("Batch manifest has an invalid chapter state.", it) },
                    workDirectory = item.optNullableString("workDirectory"),
                    packagePath = item.optNullableString("packagePath"),
                    publicationStateJson = item.optNullableString("publicationStateJson"),
                    error = item.optNullableString("error"),
                    publishedUri = item.optNullableString("publishedUri"),
                    publishedName = item.optNullableString("publishedName"),
                    publishedLength = if (item.has("publishedLength") && !item.isNull("publishedLength")) item.getLong("publishedLength") else null,
                    publishedSha256 = item.optNullableString("publishedSha256"),
                    pagesCompleted = item.optInt("pagesCompleted", 0),
                    totalPages = if (item.has("totalPages") && !item.isNull("totalPages")) item.getInt("totalPages") else null,
                    retryCleanupPending = item.optBoolean("retryCleanupPending", false),
                    failureKind = item.optNullableString("failureKind")?.let { value ->
                        runCatching { BatchFailureKind.valueOf(value) }.getOrDefault(BatchFailureKind.RETRYABLE)
                    } ?: when (ChapterRunState.valueOf(item.optString("state", ChapterRunState.QUEUED.name))) {
                        ChapterRunState.FAILED -> BatchFailureKind.RETRYABLE
                        ChapterRunState.CANCELLED -> BatchFailureKind.CANCELLED
                        else -> null
                    },
                    mangaDexChapterId = item.optNullableString("mangaDexChapterId"),
                    scanlationGroupCredits = item.optJSONArray("scanlationGroupCredits")?.let { credits ->
                        buildList(credits.length()) {
                            for (creditIndex in 0 until credits.length()) {
                                val credit = credits.optString(creditIndex).trim()
                                if (credit.isNotEmpty()) add(credit)
                            }
                        }
                    }.orEmpty(),
                ))
            }
        }
        val chapterConcurrency = if (schemaVersion < SCHEMA_WITH_CONCURRENCY) {
            1
        } else {
            val value = try {
                json.get("chapterConcurrency")
            } catch (failure: Exception) {
                throw IOException("Batch manifest has invalid chapter concurrency.", failure)
            }
            val concurrency = when (value) {
                is Int -> value
                is Long -> value.takeIf { it in 1L..4L }?.toInt()
                else -> null
            }
            concurrency?.takeIf { it in 1..4 }
                ?: throw IOException("Batch manifest has invalid chapter concurrency.")
        }
        return BatchManifest(
            schemaVersion = CURRENT_SCHEMA_VERSION,
            batchId = json.getString("batchId"),
            storyUrl = json.getString("storyUrl"),
            storyName = json.optNullableString("storyName") ?: ChapterFileNames.storyNameFromUrl(json.getString("storyUrl")),
            outputFormat = json.getString("outputFormat"),
            destinationUri = json.getString("destinationUri"),
            chapters = chapters,
            state = BatchState.valueOf(json.getString("state")),
            ownsActiveSlot = json.getBoolean("ownsActiveSlot"),
            schedulerBranch = SchedulerBranch.valueOf(json.getString("schedulerBranch")),
            schedulerIdentity = json.getString("schedulerIdentity"),
            scheduleAttempts = json.getInt("scheduleAttempts"),
            error = json.optNullableString("error"),
            sourceWorkBatchId = json.optNullableString("sourceWorkBatchId"),
            chapterConcurrency = chapterConcurrency,
        )
    }

    private fun requireSafeBatchId(batchId: String) {
        require(batchId.isNotBlank() && batchId != "." && batchId != ".." && File(batchId).name == batchId) {
            "Batch ID is invalid."
        }
    }

    private companion object {
        const val LEGACY_SCHEMA_VERSION = 1
        const val SCHEMA_WITH_CONCURRENCY = 6
        const val CURRENT_SCHEMA_VERSION = BATCH_MANIFEST_SCHEMA_VERSION
        const val MANIFEST_NAME = "manifest.json"
        const val TEMP_NAME = "manifest.json.tmp"
    }
}

private fun JSONObject.optNullableString(key: String): String? =
    if (!has(key) || isNull(key)) null else optString(key).takeIf(String::isNotEmpty)

internal sealed interface SchedulerObservation {
    data object ExactUnfinished : SchedulerObservation
    data class ExactTerminal(val state: String) : SchedulerObservation
    data class DifferentIdentity(val identity: String) : SchedulerObservation
    data object Absent : SchedulerObservation
}

internal interface SchedulingBackend {
    val sdkInt: Int
    fun newIdentity(branch: SchedulerBranch, batchId: String): String
    suspend fun submit(branch: SchedulerBranch, identity: String, batchId: String): Boolean
    suspend fun query(branch: SchedulerBranch, identity: String, batchId: String): SchedulerObservation
    suspend fun cancel(branch: SchedulerBranch, identity: String, batchId: String)
}

internal fun interface FolderAccessCheck {
    fun hasPersistedReadWriteAccess(uri: String): Boolean
}

internal sealed interface BatchRunResult {
    data object Complete : BatchRunResult
    data class Failure(val message: String, val kind: BatchFailureKind = BatchFailureKind.RETRYABLE) : BatchRunResult {
        constructor(message: String, recoverable: Boolean) : this(message,
            if (recoverable) BatchFailureKind.RETRYABLE else BatchFailureKind.PERMANENT)
        val recoverable: Boolean get() = kind == BatchFailureKind.RETRYABLE
    }
}

internal fun Throwable.batchFailureKind(): BatchFailureKind = when {
    this is CancellationException -> BatchFailureKind.CANCELLED
    this is PermanentBatchFailure || this is ParseException || this is UpMangaChapterFetcher.FatalFetchException || this is SecurityException ->
        BatchFailureKind.PERMANENT
    cause != null && cause !== this -> cause!!.batchFailureKind().takeIf { it == BatchFailureKind.PERMANENT } ?: BatchFailureKind.RETRYABLE
    else -> BatchFailureKind.RETRYABLE
}

internal class BatchAdapterRetryException(cause: Throwable) : IOException("Current batch work must retry after backoff.", cause)

internal interface BatchProgress {
    suspend fun chapter(index: Int): BatchChapterRecord?

    suspend fun updateChapter(
        index: Int,
        update: (BatchChapterRecord) -> BatchChapterRecord,
    ): BatchChapterRecord?
}

internal fun interface BatchRunner {
    suspend fun run(manifest: BatchManifest, cancellation: BatchCancellation, progress: BatchProgress): BatchRunResult

    suspend fun prepareRetry(manifest: BatchManifest): List<BatchChapterRecord> = manifest.chapters.map { chapter ->
        if (chapter.state == ChapterRunState.COMPLETE) {
            check(chapter.hasVerifiedPublication()) { "Completed chapter has no verified publication record." }
            chapter.copy(workDirectory = null, packagePath = null)
        } else chapter.copy(state = ChapterRunState.QUEUED, failureKind = null, workDirectory = null, packagePath = null,
            publicationStateJson = null, error = null, pagesCompleted = 0, totalPages = null,
            publishedUri = null, publishedName = null, publishedLength = null, publishedSha256 = null)
    }

    suspend fun prepareRetry(manifest: BatchManifest, cancellation: BatchCancellation,
        checkpoint: suspend (Int, BatchChapterRecord) -> Unit): List<BatchChapterRecord> = prepareRetry(manifest)
}

internal class SchedulingCoordinator(
    private val store: BatchStore,
    private val backend: SchedulingBackend,
    private val folderAccess: FolderAccessCheck,
    private val runner: BatchRunner,
) {
    private val mutex = Mutex()
    private val runnerMutex = Mutex()
    private val preparingRetries = ConcurrentHashMap.newKeySet<String>()

    suspend fun startBatch(request: BatchRequest): BatchManifest = withContext(Dispatchers.IO) {
        mutex.withLock {
            reconcileLocked()
            val existing = activeOwner()
            if (existing != null) throw IllegalStateException("Another batch is still active.")
            if (!folderAccess.hasPersistedReadWriteAccess(request.destinationUri)) {
                throw SecurityException("Destination folder access was revoked. Choose the folder again.")
            }
            require(request.chapters.isNotEmpty()) { "Select at least one chapter." }
            require(request.chapterConcurrency in 1..4) { "Chapter concurrency must be between 1 and 4." }
            val id = UUID.randomUUID().toString()
            val branch = if (backend.sdkInt >= 34) SchedulerBranch.UIDT else SchedulerBranch.WORK_MANAGER
            val manifest = BatchManifest(
                batchId = id,
                storyUrl = request.storyUrl,
                storyName = request.chapters.firstNotNullOfOrNull { it.storyName?.trim()?.takeIf(String::isNotEmpty) }
                    ?: ChapterFileNames.storyNameFromUrl(request.storyUrl),
                outputFormat = request.outputFormat.name,
                destinationUri = request.destinationUri,
                chapters = request.chapters.map { chapter ->
                    BatchChapterRecord(
                        title = chapter.title,
                        url = chapter.url,
                        number = chapter.number?.toPlainString(),
                        mangaDexChapterId = chapter.mangaDexChapterId,
                        scanlationGroupCredits = chapter.scanlationGroupCredits,
                    )
                },
                state = BatchState.SCHEDULE_PENDING,
                ownsActiveSlot = true,
                schedulerBranch = branch,
                schedulerIdentity = backend.newIdentity(branch, id),
                scheduleAttempts = 1,
                chapterConcurrency = request.chapterConcurrency,
            )
            store.save(manifest)
            submitAndConfirm(manifest)
        }
    }

    suspend fun retryBatch(previousBatchId: String): BatchManifest = withContext(Dispatchers.IO) {
        val (previous, reservation, cancellation) = mutex.withLock {
            reconcileLocked()
            check(activeOwner() == null) { "Another batch is still active." }
            val old = store.read(previousBatchId) ?: throw IllegalArgumentException("The prior batch was not found.")
            check(old.state.isTerminal() && !old.ownsActiveSlot) { "Only a terminal batch can be retried." }
            check(old.chapters.isNotEmpty()) { "The prior batch has no chapters to retry." }
            if (!folderAccess.hasPersistedReadWriteAccess(old.destinationUri)) {
                throw SecurityException("Destination folder access was revoked. Choose the folder again.")
            }
            val id = UUID.randomUUID().toString()
            val branch = if (backend.sdkInt >= 34) SchedulerBranch.UIDT else SchedulerBranch.WORK_MANAGER
            val fresh = old.copy(
                batchId = id,
                chapters = old.chapters,
                state = BatchState.RETRY_PREPARING,
                ownsActiveSlot = true,
                schedulerBranch = branch,
                schedulerIdentity = backend.newIdentity(branch, id),
                scheduleAttempts = 1,
                error = null,
                sourceWorkBatchId = old.sourceWorkBatchId ?: old.batchId,
            )
            val cancellation = BatchExecutionRegistry.signal(id)
            store.save(fresh)
            preparingRetries += id
            Triple(old, fresh, cancellation)
        }

        try {
            val chapters = runnerMutex.withLock {
                mutex.withLock {
                    val current = store.read(reservation.batchId)
                    check(current?.ownsActiveSlot == true && current.schedulerIdentity == reservation.schedulerIdentity &&
                        current.state == BatchState.RETRY_PREPARING && !cancellation.cancelled) {
                        "Retry reservation identity changed."
                    }
                }
                runner.prepareRetry(reservation, cancellation) { index, chapter ->
                    mutex.withLock {
                        val current = store.read(reservation.batchId) ?: throw IllegalStateException("Retry reservation disappeared.")
                        check(current.ownsActiveSlot && current.schedulerIdentity == reservation.schedulerIdentity && current.state == BatchState.RETRY_PREPARING && !cancellation.cancelled) {
                            "Retry reservation identity changed."
                        }
                        require(index in current.chapters.indices)
                        require(chapter.title == previous.chapters[index].title && chapter.url == previous.chapters[index].url &&
                            chapter.number == previous.chapters[index].number) { "Retry checkpoint changed chapter identity." }
                        store.save(current.copy(chapters = current.chapters.toMutableList().also { it[index] = chapter }))
                    }
                }
            }
            mutex.withLock {
                val current = store.read(reservation.batchId)
                    ?: throw IllegalStateException("Retry reservation disappeared.")
                check(current.ownsActiveSlot && current.schedulerIdentity == reservation.schedulerIdentity &&
                    current.state == BatchState.RETRY_PREPARING) { "Retry reservation identity changed." }
                check(chapters.size == previous.chapters.size) { "Retry preparation changed chapter count." }
                check(chapters.indices.all { index ->
                    val old = previous.chapters[index]
                    val next = chapters[index]
                    old.title == next.title && old.url == next.url && old.number == next.number &&
                        next.state in setOf(ChapterRunState.COMPLETE, ChapterRunState.QUEUED) &&
                        (old.state != ChapterRunState.COMPLETE || (next.state == ChapterRunState.COMPLETE &&
                            old.hasVerifiedPublication() && next.hasVerifiedPublication() &&
                            old.publishedUri == next.publishedUri && old.publishedName == next.publishedName &&
                            old.publishedLength == next.publishedLength && old.publishedSha256 == next.publishedSha256))
                }) { "Retry preparation changed chapter identity or a completed publication proof." }
                check(!cancellation.cancelled) { "Retry reservation was cancelled before submission." }
                val pending = current.copy(chapters = chapters, state = BatchState.SCHEDULE_PENDING, sourceWorkBatchId = null).also(store::save)
                check(pending.ownsActiveSlot && pending.schedulerIdentity == reservation.schedulerIdentity) {
                    "Retry reservation was cancelled or changed before submission."
                }
                submitAndConfirm(pending)
            }
        } catch (failure: Exception) {
            val failedReservation = mutex.withLock {
                val current = store.read(reservation.batchId)
                if (failure !is CancellationException && current?.ownsActiveSlot == true && current.schedulerIdentity == reservation.schedulerIdentity && current.state == BatchState.RETRY_PREPARING) {
                    current.copy(state = BatchState.FAILED, ownsActiveSlot = false,
                        error = failure.message ?: "Could not prepare the retry.").also(store::save)
                } else null
            }
            if (failedReservation == null) throw failure
            failedReservation
        } finally {
            preparingRetries.remove(reservation.batchId)
        }
    }

    suspend fun reconcile(): BatchManifest? = withContext(Dispatchers.IO) {
        mutex.withLock { reconcileLocked() }
    }

    suspend fun readBatch(batchId: String): BatchManifest? = withContext(Dispatchers.IO) {
        mutex.withLock { store.read(batchId) }
    }

    suspend fun enterAdapter(
        branch: SchedulerBranch,
        batchId: String,
        schedulerIdentity: String,
        onRetryQueryEligibility: () -> Unit = {},
    ): BatchManifest? = withContext(Dispatchers.IO) {
        val reservation = mutex.withLock {
            val manifest = store.read(batchId) ?: return@withLock null
            if (!manifest.ownsActiveSlot || manifest.schedulerBranch != branch || manifest.schedulerIdentity != schedulerIdentity) {
                return@withLock null
            }
            if (!folderAccess.hasPersistedReadWriteAccess(manifest.destinationUri)) {
                return@withLock manifest.copy(
                    state = BatchState.FAILED,
                    ownsActiveSlot = false,
                    error = "Destination folder access was revoked before the batch started.",
                    chapters = manifest.chapters.map { chapter ->
                        if (chapter.state in TERMINAL_CHAPTER_STATES) chapter else chapter.copy(
                            state = ChapterRunState.FAILED,
                            error = "Destination folder access was revoked before the batch started.",
                            failureKind = BatchFailureKind.PERMANENT,
                        )
                    },
                ).also(store::save)
                return@withLock null
            }
            if (manifest.state == BatchState.RETRY_PREPARING && manifest.sourceWorkBatchId == null) manifest
            else when (manifest.state) {
                BatchState.SCHEDULE_PENDING -> manifest.copy(state = BatchState.SCHEDULED, error = null).also(store::save)
                BatchState.SCHEDULED, BatchState.RUNNING -> manifest
                else -> null
            }
        }
        if (reservation?.state != BatchState.RETRY_PREPARING || reservation.sourceWorkBatchId != null) return@withContext reservation
        if (BatchExecutionRegistry.wasExplicitlyCancelled(batchId)) return@withContext null

        // This fact permits only the exact current invocation to request platform retry while query suspends.
        onRetryQueryEligibility()
        val observation = try {
            backend.query(branch, schedulerIdentity, batchId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            throw BatchAdapterRetryException(failure)
        }
        if (observation != SchedulerObservation.ExactUnfinished) {
            mutex.withLock {
                val current = store.read(batchId) ?: return@withLock
                if (current.ownsActiveSlot && current.state == BatchState.RETRY_PREPARING &&
                    current.sourceWorkBatchId == null && current.schedulerBranch == branch &&
                    current.schedulerIdentity == schedulerIdentity) {
                    val terminal = when (observation) {
                        SchedulerObservation.Absent -> BatchState.INTERRUPTED
                        else -> BatchState.FAILED
                    }
                    store.save(current.copy(state = terminal, ownsActiveSlot = false,
                        error = "Automatic retry work is no longer exact and unfinished. Retry from the app."))
                }
            }
            return@withContext null
        }
        val stillReserved = mutex.withLock {
            val current = store.read(batchId)
            val matchesReservation = current?.let { it.ownsActiveSlot && it.state == BatchState.RETRY_PREPARING &&
                it.sourceWorkBatchId == null && it.schedulerBranch == branch &&
                it.schedulerIdentity == schedulerIdentity && !BatchExecutionRegistry.wasExplicitlyCancelled(batchId) } == true
            if (matchesReservation && current!!.chapters.any { it.failureKind == BatchFailureKind.PERMANENT }) {
                store.save(current.copy(state = BatchState.FAILED, ownsActiveSlot = false,
                    error = "Automatic retry contains a permanently failed chapter."))
                null
            } else current?.takeIf { matchesReservation }
        } ?: return@withContext null
        try {
            replayAutomaticPreparation(stillReserved)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure.batchFailureKind() == BatchFailureKind.PERMANENT) null
            else throw BatchAdapterRetryException(failure)
        }
    }

    private suspend fun replayAutomaticPreparation(reservation: BatchManifest): BatchManifest? = runnerMutex.withLock {
        try {
            val prepared = runner.prepareRetry(reservation, BatchExecutionRegistry.signal(reservation.batchId)) { index, chapter ->
                mutex.withLock {
                    val current = store.read(reservation.batchId) ?: throw IllegalStateException("Retry reservation disappeared.")
                    check(current.ownsActiveSlot && current.state == BatchState.RETRY_PREPARING &&
                        current.schedulerBranch == reservation.schedulerBranch && current.schedulerIdentity == reservation.schedulerIdentity) {
                        "Retry reservation identity changed."
                    }
                    require(index in current.chapters.indices)
                    store.save(current.copy(chapters = current.chapters.toMutableList().also { it[index] = chapter }))
                }
            }
            mutex.withLock {
                val current = store.read(reservation.batchId) ?: return@withLock null
                if (!current.ownsActiveSlot || current.state != BatchState.RETRY_PREPARING ||
                    current.schedulerIdentity != reservation.schedulerIdentity || prepared.size != current.chapters.size) return@withLock null
                current.copy(chapters = prepared, state = BatchState.SCHEDULED, error = null).also(store::save)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure.batchFailureKind() == BatchFailureKind.PERMANENT) mutex.withLock {
                val current = store.read(reservation.batchId)
                if (current?.ownsActiveSlot == true && current.state == BatchState.RETRY_PREPARING &&
                    current.schedulerIdentity == reservation.schedulerIdentity) {
                    store.save(current.copy(state = BatchState.FAILED, ownsActiveSlot = false, error = failure.message))
                }
            }
            throw failure
        }
    }

    suspend fun finishBatch(batchId: String, result: BatchRunResult): BatchManifest? = withContext(Dispatchers.IO) {
        mutex.withLock {
            val manifest = store.read(batchId) ?: return@withLock null
            if (manifest.state.isTerminal()) return@withLock manifest
            val next = if (BatchExecutionRegistry.wasExplicitlyCancelled(batchId)) {
                manifest.copy(
                    state = BatchState.CANCELLED,
                    ownsActiveSlot = false,
                    error = "Cancelled by user.",
                    chapters = manifest.chapters.map { chapter ->
                        if (chapter.state in TERMINAL_CHAPTER_STATES) chapter else chapter.copy(
                            state = ChapterRunState.CANCELLED,
                            error = "Cancelled by user.",
                        )
                    },
                )
            } else when (result) {
                BatchRunResult.Complete -> {
                    check(manifest.chapters.all { it.state == ChapterRunState.COMPLETE && it.hasVerifiedPublication() }) {
                        "Runner cannot complete a batch before every chapter is published."
                    }
                    manifest.copy(state = BatchState.COMPLETE, ownsActiveSlot = false, error = null)
                }
                is BatchRunResult.Failure -> if (result.kind == BatchFailureKind.CANCELLED) {
                    manifest.copy(state = BatchState.CANCELLED, ownsActiveSlot = false, error = result.message,
                    chapters = manifest.chapters.map { chapter ->
                        if (chapter.state in TERMINAL_CHAPTER_STATES) chapter else chapter.copy(
                            state = ChapterRunState.CANCELLED,
                            error = result.message,
                            failureKind = BatchFailureKind.CANCELLED,
                        )
                    })
                } else if (result.recoverable) {
                    manifest.copy(state = BatchState.SCHEDULED, ownsActiveSlot = true, error = result.message)
                } else {
                    manifest.copy(
                        state = BatchState.FAILED,
                        ownsActiveSlot = false,
                        error = result.message,
                        chapters = manifest.chapters.map { chapter ->
                            if (chapter.state in TERMINAL_CHAPTER_STATES) chapter else chapter.copy(
                                state = ChapterRunState.FAILED,
                                error = result.message,
                                failureKind = result.kind,
                            )
                        },
                    )
                }
            }
            store.save(next)
            next
        }
    }

    suspend fun runAcceptedBatch(
        manifest: BatchManifest,
        cancellation: BatchCancellation,
        onRunnerResult: (BatchRunResult) -> Unit = {},
    ): BatchRunResult =
        runnerMutex.withLock {
            val running = withContext(Dispatchers.IO) {
                mutex.withLock {
                    val current = store.read(manifest.batchId) ?: return@withLock null
                    if (!current.ownsActiveSlot || current.state.isTerminal() ||
                        current.schedulerIdentity != manifest.schedulerIdentity
                    ) return@withLock null
                    if (current.state == BatchState.RUNNING) current else current.copy(
                        state = BatchState.RUNNING,
                        error = null,
                    ).also(store::save)
                }
            } ?: return@withLock BatchRunResult.Failure(
                "Batch is no longer active.", BatchFailureKind.PERMANENT,
            ).also(onRunnerResult)

            val progress = object : BatchProgress {
                override suspend fun chapter(index: Int): BatchChapterRecord? =
                    readChapter(running.batchId, index, cancellation)

                override suspend fun updateChapter(
                    index: Int,
                    update: (BatchChapterRecord) -> BatchChapterRecord,
                ): BatchChapterRecord? = persistChapter(running.batchId, index, cancellation, update)
            }
            var result = runner.run(running, cancellation, progress)
            onRunnerResult(result)
            var finish = true
            if (result is BatchRunResult.Failure && result.kind == BatchFailureKind.RETRYABLE &&
                !cancellation.explicitlyCancelled) {
                result = try {
                    prepareAutomaticRetry(running, cancellation, result)
                } catch (failure: Exception) {
                    if (cancellation.explicitlyCancelled) {
                        BatchRunResult.Failure(failure.message ?: "Batch cancelled.", BatchFailureKind.CANCELLED)
                            .also(onRunnerResult)
                    } else if (failure.batchFailureKind() == BatchFailureKind.PERMANENT) {
                        BatchRunResult.Failure(failure.message ?: "Retry preparation failed.", BatchFailureKind.PERMANENT)
                            .also(onRunnerResult)
                    } else {
                        finish = false
                        BatchRunResult.Failure(failure.message ?: "Retry preparation will resume after scheduler backoff.")
                    }
                }
            }
            if (finish) withContext(NonCancellable) { finishBatch(running.batchId, result) }
            result
        }

    /** Called under runnerMutex; durable reservation makes interrupted cleanup replayable. */
    private suspend fun prepareAutomaticRetry(
        running: BatchManifest,
        cancellation: BatchCancellation,
        result: BatchRunResult.Failure,
    ): BatchRunResult.Failure {
        val reservation = withContext(Dispatchers.IO) {
            mutex.withLock {
                val current = store.read(running.batchId) ?: throw IllegalStateException("Batch disappeared before retry preparation.")
                if (!current.ownsActiveSlot || current.schedulerIdentity != running.schedulerIdentity ||
                    current.state != BatchState.RUNNING || cancellation.cancelled) {
                    throw CancellationException("Batch is no longer eligible for retry preparation.")
                }
                current.copy(state = BatchState.RETRY_PREPARING, sourceWorkBatchId = null, error = result.message)
                    .also(store::save)
            }
        }
        val prepared = runner.prepareRetry(reservation, cancellation) { index, chapter ->
            withContext(Dispatchers.IO) {
                mutex.withLock {
                    val current = store.read(reservation.batchId)
                        ?: throw IllegalStateException("Retry reservation disappeared.")
                    check(current.ownsActiveSlot && current.schedulerBranch == reservation.schedulerBranch &&
                        current.schedulerIdentity == reservation.schedulerIdentity &&
                        current.state == BatchState.RETRY_PREPARING && !cancellation.cancelled) {
                        "Retry reservation identity changed."
                    }
                    require(index in current.chapters.indices)
                    store.save(current.copy(chapters = current.chapters.toMutableList().also { it[index] = chapter }))
                }
            }
        }
        return withContext(Dispatchers.IO) {
            mutex.withLock {
                val current = store.read(reservation.batchId)
                    ?: throw IllegalStateException("Retry reservation disappeared.")
                check(current.ownsActiveSlot && current.schedulerIdentity == reservation.schedulerIdentity &&
                    current.state == BatchState.RETRY_PREPARING && !cancellation.cancelled) {
                    "Retry reservation identity changed."
                }
                check(prepared.size == current.chapters.size && prepared.indices.all { index ->
                    val before = current.chapters[index]
                    val after = prepared[index]
                    before.title == after.title && before.url == after.url && before.number == after.number &&
                        after.state in setOf(ChapterRunState.COMPLETE, ChapterRunState.QUEUED) &&
                        (before.state != ChapterRunState.COMPLETE || (after.state == ChapterRunState.COMPLETE &&
                            before.hasVerifiedPublication() && after.hasVerifiedPublication() &&
                            before.publishedUri == after.publishedUri && before.publishedName == after.publishedName &&
                            before.publishedLength == after.publishedLength && before.publishedSha256 == after.publishedSha256))
                }) { "Retry preparation changed chapter identity or completed publication proof." }
                store.save(current.copy(chapters = prepared, state = BatchState.SCHEDULED, error = result.message))
                result
            }
        }
    }

    private suspend fun readChapter(
        batchId: String,
        index: Int,
        cancellation: BatchCancellation,
    ): BatchChapterRecord? = withContext(Dispatchers.IO) {
        mutex.withLock {
            if (cancellation.cancelled) return@withLock null
            val manifest = store.read(batchId) ?: return@withLock null
            if (!manifest.ownsActiveSlot || manifest.state != BatchState.RUNNING || index !in manifest.chapters.indices) {
                return@withLock null
            }
            manifest.chapters[index]
        }
    }

    private suspend fun persistChapter(
        batchId: String,
        index: Int,
        cancellation: BatchCancellation,
        update: (BatchChapterRecord) -> BatchChapterRecord,
    ): BatchChapterRecord? = withContext(Dispatchers.IO) {
        mutex.withLock {
            if (cancellation.cancelled) return@withLock null
            val manifest = store.read(batchId) ?: return@withLock null
            if (!manifest.ownsActiveSlot || manifest.state != BatchState.RUNNING || index !in manifest.chapters.indices) {
                return@withLock null
            }
            val previous = manifest.chapters[index]
            val next = update(previous)
            require(next.title == previous.title && next.url == previous.url && next.number == previous.number) {
                "Runner may not change a selected chapter's identity."
            }
            require(next.pagesCompleted >= 0 && (next.totalPages == null || next.totalPages >= next.pagesCompleted)) {
                "Chapter page progress is invalid."
            }
            require(next.state.isAllowedAfter(previous.state)) {
                "Invalid chapter state transition: ${previous.state} -> ${next.state}."
            }
            if (next.state == ChapterRunState.COMPLETE && previous.state != ChapterRunState.COMPLETE) {
                val publication = next.publicationStateJson?.let(PublicationRecord::decode)
                require(publication?.state == PublicationState.COMPLETE && next.hasVerifiedPublication() &&
                    publication.finalUri == next.publishedUri && publication.expectedName == next.publishedName &&
                    publication.expectedLength == next.publishedLength && publication.expectedSha256.equals(next.publishedSha256, true)
                ) { "Chapter cannot complete without a verified publication record." }
            }
            val chapters = manifest.chapters.toMutableList().also { it[index] = next }
            store.save(manifest.copy(chapters = chapters))
            next
        }
    }

    fun requestExplicitCancel(batchId: String) {
        BatchExecutionRegistry.requestExplicitCancel(batchId)
    }

    suspend fun cancelBatch(batchId: String): BatchManifest? = withContext(Dispatchers.IO) {
        BatchExecutionRegistry.requestExplicitCancel(batchId)
        mutex.withLock {
            val manifest = store.read(batchId) ?: run {
                BatchExecutionRegistry.clear(batchId)
                return@withLock null
            }
            if (manifest.state.isTerminal()) {
                BatchExecutionRegistry.clear(batchId)
                return@withLock manifest
            }
            if (manifest.state == BatchState.RETRY_PREPARING) {
                val cancelled = manifest.copy(
                    state = BatchState.CANCELLED,
                    ownsActiveSlot = false,
                    error = "Cancelled by user.",
                    chapters = manifest.chapters.map { chapter ->
                        if (chapter.state in TERMINAL_CHAPTER_STATES) chapter else chapter.copy(
                            state = ChapterRunState.CANCELLED,
                            error = "Cancelled by user.",
                            failureKind = BatchFailureKind.CANCELLED,
                        )
                    },
                )
                store.save(cancelled)
                BatchExecutionRegistry.clear(batchId)
                return@withLock cancelled
            }
            val cancelled = manifest.copy(
                state = BatchState.CANCELLED,
                ownsActiveSlot = false,
                error = "Cancelled by user.",
                chapters = manifest.chapters.map { chapter ->
                    if (chapter.state !in TERMINAL_CHAPTER_STATES) chapter.copy(
                        state = ChapterRunState.CANCELLED,
                        error = "Cancelled by user.",
                        failureKind = BatchFailureKind.CANCELLED,
                    ) else chapter
                },
            )
            store.save(cancelled)
            BatchExecutionRegistry.clear(batchId)
            if (backend.query(manifest.schedulerBranch, manifest.schedulerIdentity, manifest.batchId) == SchedulerObservation.ExactUnfinished) {
                backend.cancel(manifest.schedulerBranch, manifest.schedulerIdentity, manifest.batchId)
            }
            cancelled
        }
    }

    private suspend fun reconcileLocked(): BatchManifest? {
        val owners = store.readAll().filter { it.ownsActiveSlot }
        if (owners.size > 1) throw IllegalStateException("Multiple batch manifests claim the active slot; recovery is blocked.")
        val owner = owners.singleOrNull() ?: return null
        if (owner.state.isTerminal()) {
            return owner.copy(ownsActiveSlot = false).also(store::save)
        }
        if (owner.state == BatchState.RETRY_PREPARING) {
            if (owner.sourceWorkBatchId != null) return if (owner.batchId in preparingRetries) owner else owner.copy(
                state = BatchState.INTERRUPTED,
                ownsActiveSlot = false,
                error = "Retry preparation stopped before scheduling. Retry from the app.",
            ).also(store::save)
            if (owner.batchId in preparingRetries) return owner
            return when (val observation = backend.query(owner.schedulerBranch, owner.schedulerIdentity, owner.batchId)) {
                SchedulerObservation.ExactUnfinished -> owner
                SchedulerObservation.Absent -> owner.copy(state = BatchState.INTERRUPTED, ownsActiveSlot = false,
                    error = "Automatic retry work is no longer scheduled. Retry from the app.").also(store::save)
                is SchedulerObservation.ExactTerminal, is SchedulerObservation.DifferentIdentity ->
                    owner.copy(state = BatchState.FAILED, ownsActiveSlot = false,
                        error = "Automatic retry work is no longer exact and unfinished. Retry from the app.").also(store::save)
            }
        }
        return reconcileObservation(owner, backend.query(owner.schedulerBranch, owner.schedulerIdentity, owner.batchId))
    }

    private suspend fun reconcileObservation(owner: BatchManifest, observation: SchedulerObservation): BatchManifest {
        return when (observation) {
            SchedulerObservation.ExactUnfinished -> {
                if (owner.state == BatchState.SCHEDULE_PENDING) owner.copy(state = BatchState.SCHEDULED, error = null).also(store::save)
                else owner
            }
            is SchedulerObservation.DifferentIdentity -> throw IllegalStateException("A different batch occupies the scheduler identity; recovery is blocked.")
            is SchedulerObservation.ExactTerminal -> failTerminalWork(owner, "Scheduled work ended as ${observation.state} before the batch completed.")
            SchedulerObservation.Absent -> when {
                owner.state == BatchState.SCHEDULE_PENDING && owner.scheduleAttempts < MAX_SUBMISSIONS -> {
                    val retry = owner.copy(scheduleAttempts = owner.scheduleAttempts + 1)
                    store.save(retry)
                    submitAndConfirm(retry)
                }
                owner.state == BatchState.SCHEDULE_PENDING -> failScheduling(owner, "The scheduler did not retain the batch. Retry from the app.")
                else -> owner.copy(state = BatchState.INTERRUPTED, ownsActiveSlot = false, error = "Scheduled work stopped before completion. Retry from the app.").also(store::save)
            }
        }
    }

    private suspend fun submitAndConfirm(manifest: BatchManifest): BatchManifest {
        val accepted = try {
            backend.submit(manifest.schedulerBranch, manifest.schedulerIdentity, manifest.batchId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
        if (manifest.schedulerBranch == SchedulerBranch.UIDT && accepted) {
            return manifest.copy(state = BatchState.SCHEDULED, error = null).also(store::save)
        }
        return when (val observation = try {
            backend.query(manifest.schedulerBranch, manifest.schedulerIdentity, manifest.batchId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            throw IOException("Could not verify scheduler state. The batch remains reserved for recovery.", failure)
        }) {
            SchedulerObservation.ExactUnfinished -> manifest.copy(state = BatchState.SCHEDULED, error = null).also(store::save)
            is SchedulerObservation.DifferentIdentity -> throw IllegalStateException("A different batch occupies the scheduler identity; recovery is blocked.")
            is SchedulerObservation.ExactTerminal -> failTerminalWork(manifest, "Scheduled work ended as ${observation.state} before the batch completed.")
            SchedulerObservation.Absent -> {
                val reason = if (!accepted) "The scheduler rejected this batch." else "The scheduler did not retain this batch."
                failScheduling(manifest, "$reason Retry from the app.")
            }
        }
    }

    private fun failScheduling(manifest: BatchManifest, error: String): BatchManifest = manifest.copy(
        state = BatchState.SCHEDULE_FAILED,
        ownsActiveSlot = false,
        error = error,
    ).also(store::save)

    private fun failTerminalWork(manifest: BatchManifest, error: String): BatchManifest = manifest.copy(
        state = BatchState.FAILED,
        ownsActiveSlot = false,
        error = error,
    ).also(store::save)

    private fun activeOwner(): BatchManifest? {
        val owners = store.readAll().filter { it.ownsActiveSlot }
        if (owners.size > 1) throw IllegalStateException("Multiple batch manifests claim the active slot.")
        return owners.singleOrNull()
    }

    private companion object {
        const val MAX_SUBMISSIONS = 2
    }
}

internal fun BatchState.isTerminal(): Boolean = this in setOf(
    BatchState.SCHEDULE_FAILED,
    BatchState.INTERRUPTED,
    BatchState.COMPLETE,
    BatchState.FAILED,
    BatchState.CANCELLED,
)

private val TERMINAL_CHAPTER_STATES = setOf(
    ChapterRunState.COMPLETE,
    ChapterRunState.FAILED,
    ChapterRunState.CANCELLED,
)

internal fun BatchChapterRecord.hasVerifiedPublication(): Boolean =
    !publishedUri.isNullOrBlank() && !publishedName.isNullOrBlank() && publishedLength != null && publishedLength >= 0 &&
        !publishedSha256.isNullOrBlank() && publishedSha256.matches(Regex("[0-9a-fA-F]{64}"))

private fun ChapterRunState.isAllowedAfter(previous: ChapterRunState): Boolean = when (previous) {
    ChapterRunState.QUEUED -> this in setOf(ChapterRunState.QUEUED, ChapterRunState.DOWNLOADING, ChapterRunState.FAILED, ChapterRunState.CANCELLED)
    ChapterRunState.DOWNLOADING -> this in setOf(ChapterRunState.DOWNLOADING, ChapterRunState.QUEUED, ChapterRunState.PACKAGING, ChapterRunState.FAILED, ChapterRunState.CANCELLED)
    ChapterRunState.PACKAGING -> this in setOf(ChapterRunState.PACKAGING, ChapterRunState.QUEUED, ChapterRunState.PUBLISHING, ChapterRunState.FAILED, ChapterRunState.CANCELLED)
    ChapterRunState.PUBLISHING -> this in setOf(ChapterRunState.PUBLISHING, ChapterRunState.QUEUED, ChapterRunState.COMPLETE, ChapterRunState.FAILED, ChapterRunState.CANCELLED)
    ChapterRunState.COMPLETE -> this == ChapterRunState.COMPLETE
    ChapterRunState.FAILED -> this in setOf(ChapterRunState.FAILED, ChapterRunState.QUEUED)
    ChapterRunState.CANCELLED -> this in setOf(ChapterRunState.CANCELLED, ChapterRunState.QUEUED)
}

internal object BatchExecutionRegistry {
    private val signals = ConcurrentHashMap<String, BatchCancellation>()
    fun signal(batchId: String): BatchCancellation = signals.computeIfAbsent(batchId) { BatchCancellation() }
    fun requestExplicitCancel(batchId: String) { signal(batchId).cancel(explicit = true) }
    fun wasExplicitlyCancelled(batchId: String): Boolean = signals[batchId]?.explicitlyCancelled == true
    fun clear(batchId: String, expected: BatchCancellation? = null) {
        if (expected == null) signals.remove(batchId) else signals.remove(batchId, expected)
    }
}

internal class BatchCancellation private constructor(private val parent: BatchCancellation?) {
    constructor() : this(null)

    private val callbackLock = Any()
    private val cancelCallbacks = linkedMapOf<Long, () -> Unit>()
    private var nextCallbackId = 0L
    private var parentRegistration: AutoCloseable? = null

    @Volatile private var locallyCancelled = false
    @Volatile private var locallyExplicitlyCancelled = false
    @Volatile private var locallyRecoverableInterruption = false

    val cancelled: Boolean get() = locallyCancelled || parent?.cancelled == true
    val explicitlyCancelled: Boolean get() = locallyExplicitlyCancelled || parent?.explicitlyCancelled == true
    val recoverableInterruption: Boolean get() = locallyRecoverableInterruption || parent?.recoverableInterruption == true

    init {
        if (parent != null) {
            val registration = parent.onCancel { cancelFromParent() }
            synchronized(callbackLock) {
                if (locallyCancelled) registration.close() else parentRegistration = registration
            }
        }
    }

    fun child(): BatchCancellation = BatchCancellation(this)

    fun cancel(explicit: Boolean) {
        val callbacks = synchronized(callbackLock) {
            if (explicit) locallyExplicitlyCancelled = true
            if (locallyCancelled) return@synchronized emptyList()
            locallyCancelled = true
            cancelCallbacks.values.toList().also { cancelCallbacks.clear() }
        }
        settleParentLink()
        dispatchCancelCallbacks(callbacks)
    }

    /** Unlink a completed child so a long-lived parent does not retain it. */
    fun settle() = settleParentLink()

    fun onCancel(callback: () -> Unit): AutoCloseable {
        val id = synchronized(callbackLock) {
            if (cancelled) null else (++nextCallbackId).also { cancelCallbacks[it] = callback }
        }
        if (id == null) dispatchCancelCallbacks(listOf(callback))
        return AutoCloseable { if (id != null) synchronized(callbackLock) { cancelCallbacks.remove(id) } }
    }

    fun markRecoverableInterruption() {
        locallyRecoverableInterruption = true
    }

    private fun cancelFromParent() {
        val callbacks = synchronized(callbackLock) {
            if (locallyCancelled) return@synchronized emptyList()
            locallyCancelled = true
            cancelCallbacks.values.toList().also { cancelCallbacks.clear() }
        }
        settleParentLink()
        dispatchCancelCallbacks(callbacks)
    }

    private fun settleParentLink() {
        val registration = synchronized(callbackLock) { parentRegistration.also { parentRegistration = null } }
        runCatching { registration?.close() }
    }

    private fun dispatchCancelCallbacks(callbacks: List<() -> Unit>) {
        if (callbacks.isEmpty()) return
        Thread({ callbacks.forEach { callback -> runCatching(callback) } }, "batch-cancel").apply {
            isDaemon = true
            start()
        }
    }
}

internal object SchedulingCoordinatorHolder {
    @Volatile private var instance: SchedulingCoordinator? = null

    fun get(context: Context): SchedulingCoordinator = instance ?: synchronized(this) {
        val appContext = context.applicationContext
        val batchRoot = File(appContext.noBackupFilesDir, "batches")
        val folderAccess = FolderAccessCheck { uri -> hasPersistedFolderAccess(appContext, uri) }
        instance ?: SchedulingCoordinator(
            store = BatchStore(batchRoot),
            backend = AndroidSchedulingBackend(appContext),
            folderAccess = folderAccess,
            runner = UpMangaBatchRunner(
                batchRoot = batchRoot,
                folderAccess = folderAccess,
                openTree = { uri -> AndroidSafDocumentTree(appContext, android.net.Uri.parse(uri)) },
                reportProgress = { batchId, text -> DownloadNotifications.update(appContext, batchId, text) },
            ),
        ).also { instance = it }
    }

    private fun hasPersistedFolderAccess(context: Context, value: String): Boolean = try {
        val uri = android.net.Uri.parse(value)
        val persisted = context.contentResolver.persistedUriPermissions.any {
            it.uri == uri && it.isReadPermission && it.isWritePermission
        }
        if (!persisted) false else {
            val documentUri = android.provider.DocumentsContract.buildDocumentUriUsingTree(
                uri,
                android.provider.DocumentsContract.getTreeDocumentId(uri),
            )
            context.contentResolver.query(
                documentUri,
                arrayOf(android.provider.DocumentsContract.Document.COLUMN_DOCUMENT_ID),
                null,
                null,
                null,
            )?.use { it.moveToFirst() } == true
        }
    } catch (_: Exception) {
        false
    }
}

private class AndroidSchedulingBackend(context: Context) : SchedulingBackend {
    private val appContext = context.applicationContext
    private val jobScheduler = appContext.getSystemService(android.app.job.JobScheduler::class.java)
    private val workManager = WorkManager.getInstance(appContext)
    override val sdkInt: Int get() = android.os.Build.VERSION.SDK_INT

    override fun newIdentity(branch: SchedulerBranch, batchId: String): String = when (branch) {
        SchedulerBranch.UIDT -> "job:${UIDT_JOB_ID}:$batchId"
        SchedulerBranch.WORK_MANAGER -> UUID.randomUUID().toString()
    }

    override suspend fun submit(branch: SchedulerBranch, identity: String, batchId: String): Boolean = when (branch) {
        SchedulerBranch.UIDT -> if (android.os.Build.VERSION.SDK_INT >= 34) scheduleUidt(batchId) else false
        SchedulerBranch.WORK_MANAGER -> {
            val request = OneTimeWorkRequestBuilder<BatchWorker>()
                .setId(UUID.fromString(identity))
                .setInputData(workDataOf(BatchWorker.INPUT_BATCH_ID to batchId))
                .addTag("up-manga-batch:$batchId")
                .build()
            workManager.enqueueUniqueWork(UNIQUE_WORK_NAME, ExistingWorkPolicy.KEEP, request).result.awaitCompletion()
            true
        }
    }

    override suspend fun query(
        branch: SchedulerBranch,
        identity: String,
        batchId: String,
    ): SchedulerObservation = when (branch) {
        SchedulerBranch.UIDT -> if (android.os.Build.VERSION.SDK_INT >= 34) {
            queryUidt(identity, batchId)
        } else {
            SchedulerObservation.DifferentIdentity(identity)
        }
        SchedulerBranch.WORK_MANAGER -> {
            val infos = workManager.awaitWorkInfos(UNIQUE_WORK_NAME)
            val exact = infos.firstOrNull { it.id.toString() == identity }
            when {
                exact != null && !workManagerIdentityMatches(identity, batchId, exact.id.toString(), exact.tags) -> SchedulerObservation.DifferentIdentity(exact.id.toString())
                exact != null && !exact.state.isFinished -> SchedulerObservation.ExactUnfinished
                exact != null -> SchedulerObservation.ExactTerminal(exact.state.name)
                infos.any { !it.state.isFinished } -> SchedulerObservation.DifferentIdentity(infos.first { !it.state.isFinished }.id.toString())
                else -> SchedulerObservation.Absent
            }
        }
    }

    override suspend fun cancel(branch: SchedulerBranch, identity: String, batchId: String) {
        when (branch) {
            SchedulerBranch.UIDT -> if (android.os.Build.VERSION.SDK_INT >= 34 &&
                queryUidt(identity, batchId) == SchedulerObservation.ExactUnfinished
            ) jobScheduler.cancel(UIDT_JOB_ID)
            SchedulerBranch.WORK_MANAGER -> {
                val workId = runCatching { UUID.fromString(identity) }.getOrNull() ?: return
                val exact = workManager.awaitWorkInfos(UNIQUE_WORK_NAME).any { info ->
                    !info.state.isFinished && workManagerIdentityMatches(identity, batchId, info.id.toString(), info.tags)
                }
                if (exact) workManager.cancelWorkById(workId).result.awaitCompletion()
            }
        }
    }

    @androidx.annotation.RequiresApi(34)
    private fun scheduleUidt(batchId: String): Boolean {
        val job = android.app.job.JobInfo.Builder(
            UIDT_JOB_ID,
            android.content.ComponentName(appContext, UserInitiatedDownloadJobService::class.java),
        ).setUserInitiated(true)
            .setRequiredNetworkType(android.app.job.JobInfo.NETWORK_TYPE_ANY)
            .setExtras(android.os.PersistableBundle().apply { putString(BatchWorker.EXTRA_BATCH_ID, batchId) })
            .build()
        return try {
            jobScheduler.schedule(job) == android.app.job.JobScheduler.RESULT_SUCCESS
        } catch (_: IllegalArgumentException) {
            false
        } catch (_: SecurityException) {
            false
        }
    }

    @androidx.annotation.RequiresApi(34)
    private fun queryUidt(identity: String, batchId: String): SchedulerObservation {
        val parsedId = identity.removePrefix("job:").substringBefore(':').toIntOrNull()
            ?: return SchedulerObservation.DifferentIdentity(identity)
        val direct = jobScheduler.getPendingJob(parsedId)
        val fromList = jobScheduler.allPendingJobs.firstOrNull { it.id == parsedId }
        val found = direct ?: fromList ?: return SchedulerObservation.Absent
        val foundBatch = found.extras?.getString(BatchWorker.EXTRA_BATCH_ID)
        return if (uidtIdentityMatches(identity, parsedId, foundBatch, batchId)) SchedulerObservation.ExactUnfinished
        else SchedulerObservation.DifferentIdentity("job:$parsedId:$foundBatch")
    }

    private companion object {
        const val UNIQUE_WORK_NAME = "up-manga-active-batch"
    }
}

internal fun uidtIdentityMatches(identity: String, jobId: Int, foundBatch: String?, batchId: String): Boolean =
    identity == "job:$UIDT_JOB_ID:$batchId" && jobId == UIDT_JOB_ID && foundBatch == batchId

internal fun workManagerIdentityMatches(identity: String, batchId: String, foundId: String, tags: Set<String>): Boolean =
    identity == foundId && "up-manga-batch:$batchId" in tags

/** Awaits completion only; identity queries decide whether enqueue actually succeeded. */
private suspend fun com.google.common.util.concurrent.ListenableFuture<*>.awaitCompletion() {
    suspendCancellableCoroutine<Unit> { continuation ->
        addListener(
            {
                if (isCancelled) continuation.cancel()
                else continuation.resume(Unit)
            },
            java.util.concurrent.Executor { it.run() },
        )
        continuation.invokeOnCancellation { cancel(false) }
    }
}

/** LiveData delivers the WorkManager query on main; suspension keeps the coordinator async. */
private suspend fun WorkManager.awaitWorkInfos(name: String): List<WorkInfo> = withTimeout(20_000) {
    suspendCancellableCoroutine { continuation ->
        val result = getWorkInfosForUniqueWorkLiveData(name)
        val observer = object : Observer<List<WorkInfo>> {
            override fun onChanged(value: List<WorkInfo>) {
                result.removeObserver(this)
                if (continuation.isActive) continuation.resume(value)
            }
        }
        val main = android.os.Handler(android.os.Looper.getMainLooper())
        main.post { if (continuation.isActive) result.observeForever(observer) }
        continuation.invokeOnCancellation { main.post { result.removeObserver(observer) } }
    }
}
