package com.joylada.mahwafetch

import android.system.Os
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

internal data class TransferredChapterPages(val directory: File, val files: List<File>)

internal data class MangaDexPageAttempt(
    val url: String,
    val success: Boolean,
    val bytes: Long,
    val durationMillis: Long,
    val cached: Boolean,
)

/** Streams one chapter's pages to indexed app-private files; packaging remains a later step. */
internal class PageTransfer(
    private val validateUrl: (String) -> URI = MangaUrlPolicy::validateAnyImage,
    private val openConnection: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
    private val atomicRename: (String, String) -> Unit = { source, destination -> Os.rename(source, destination) },
) {
    @OptIn(InternalCoroutinesApi::class)
    suspend fun downloadChapter(
        imageUrls: List<String>,
        parentDirectory: File,
        cancellation: BatchCancellation,
        onPageComplete: suspend (completedPages: Int, totalPages: Int) -> Unit = { _, _ -> },
    ): TransferredChapterPages = downloadChapter(imageUrls, parentDirectory, cancellation, RetryAfterGate(), onPageComplete)

    @OptIn(InternalCoroutinesApi::class)
    suspend fun downloadChapter(
        imageUrls: List<String>,
        parentDirectory: File,
        cancellation: BatchCancellation,
        retryAfterGate: RetryAfterGate,
        onPageComplete: suspend (completedPages: Int, totalPages: Int) -> Unit = { _, _ -> },
        sourceUrl: String? = null,
        urlValidator: ((String) -> URI)? = null,
        onAttempt: suspend (MangaDexPageAttempt) -> Unit = {},
        refreshNodeOnFailure: Boolean = true,
    ): TransferredChapterPages {
        require(imageUrls.isNotEmpty()) { "Chapter has no image URLs." }
        checkCancellation(cancellation)
        if (!parentDirectory.exists() && !parentDirectory.mkdirs()) throw IOException("Cannot create page directory")
        val directory = File(parentDirectory, "chapter-${UUID.randomUUID()}")
        if (!directory.mkdir()) throw IOException("Cannot create chapter transfer directory")

        val abort = TransferAbort()
        val workerJob = currentCoroutineContext()[Job]
        val jobCancellation = workerJob?.invokeOnCompletion(
            onCancelling = true,
            invokeImmediately = true,
        ) { cause -> if (cause is CancellationException) cancellation.cancel(explicit = false) }
        val cancelRegistration = cancellation.onCancel(abort::stop)
        val nextIndex = AtomicInteger()
        val completedPages = AtomicInteger()
        val firstFailure = AtomicReference<Throwable?>()
        val files = arrayOfNulls<File>(imageUrls.size)
        try {
            coroutineScope {
                repeat(minOf(MAX_WORKERS, imageUrls.size)) {
                    launch(Dispatchers.IO) {
                        while (!abort.stopped.get()) {
                            checkCancellation(cancellation)
                            val index = nextIndex.getAndIncrement()
                            if (index >= imageUrls.size) return@launch
                            try {
                                files[index] = transferWithRetry(
                                    imageUrls[index], index, directory, cancellation, abort, retryAfterGate,
                                    sourceUrl?.let(MangaUrlPolicy::sourceForStory), urlValidator, onAttempt,
                                    refreshNodeOnFailure,
                                )
                                onPageComplete(completedPages.incrementAndGet(), imageUrls.size)
                            } catch (failure: Throwable) {
                                val reportedFailure = if (cancellation.cancelled && failure !is CancellationException) {
                                    CancellationException("Transfer cancelled", failure)
                                } else {
                                    failure
                                }
                                firstFailure.compareAndSet(null, reportedFailure)
                                abort.stop()
                                throw reportedFailure
                            }
                        }
                    }
                }
            }
            firstFailure.get()?.let { throw it }
            checkCancellation(cancellation)
            return TransferredChapterPages(directory, files.map { it ?: throw IOException("Page transfer stopped early") })
        } catch (failure: Throwable) {
            directory.deleteRecursively()
            throw firstFailure.get() ?: failure
        } finally {
            cancelRegistration.close()
            jobCancellation?.dispose()
            abort.stop()
        }
    }

    private suspend fun transferWithRetry(
        source: String,
        index: Int,
        directory: File,
        cancellation: BatchCancellation,
        abort: TransferAbort,
        gate: RetryAfterGate,
        mangaSource: MangaSource?,
        urlValidator: ((String) -> URI)?,
        onAttempt: suspend (MangaDexPageAttempt) -> Unit,
        refreshNodeOnFailure: Boolean,
    ): File {
        val numberedName = "page-${(index + 1).toString().padStart(5, '0')}"
        repeat(MAX_ATTEMPTS) { attempt ->
            checkCancellation(cancellation)
            if (abort.stopped.get()) throw CancellationException("Chapter transfer stopped")
            val temp = File(directory, "$numberedName-${UUID.randomUUID()}.part")
            try {
                val extension = requestImage(source, temp, cancellation, abort, gate, mangaSource, urlValidator, onAttempt)
                checkCancellation(cancellation)
                val final = File(directory, "$numberedName.$extension")
                atomicRename(temp.absolutePath, final.absolutePath)
                return final
            } catch (retry: RetryableTransferException) {
                temp.delete()
                if (attempt + 1 >= MAX_ATTEMPTS) {
                    if (urlValidator != null && refreshNodeOnFailure && retry.refreshNode) {
                        throw MangaDexManifestRefreshRequired("MangaDex node request failed after retries", retry)
                    }
                    throw IOException("Image request failed after bounded retries", retry)
                }
                delay(BACKOFF_MS[attempt])
            } catch (failure: Throwable) {
                temp.delete()
                throw failure
            }
        }
        throw IOException("Image request failed")
    }

    private suspend fun requestImage(
        source: String,
        temp: File,
        cancellation: BatchCancellation,
        abort: TransferAbort,
        gate: RetryAfterGate,
        mangaSource: MangaSource?,
        urlValidator: ((String) -> URI)?,
        onAttempt: suspend (MangaDexPageAttempt) -> Unit,
    ): String {
        var current = validateImageUrl(source, mangaSource, urlValidator)
        repeat(MAX_REDIRECTS + 1) { redirectCount ->
            checkCancellation(cancellation)
            if (abort.stopped.get()) throw CancellationException("Chapter transfer stopped")
            current = validateImageUrl(current.toString(), mangaSource, urlValidator)
            // This synchronized admission point serializes request starts against shared 429 deadlines.
            gate.awaitStart(cancellation, abort)
            val attemptUrl = current.toString()
            val attemptStarted = System.nanoTime()
            val connection = try {
                openConnection(current.toURL())
            } catch (failure: IOException) {
                if (cancellation.cancelled || abort.stopped.get()) throw CancellationException("Transfer cancelled", failure)
                if (shouldReportNode(current, urlValidator)) {
                    try {
                        onAttempt(MangaDexPageAttempt(
                            attemptUrl, false, 0L,
                            TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - attemptStarted), false,
                        ))
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Throwable) {
                        // Reporting is best effort and does not own transfer failures.
                    }
                }
                throw RetryableTransferException("Could not open image connection", failure)
            }
            abort.add(connection)
            var reportAttempt = false
            var attemptSuccess = false
            var attemptBytes = 0L
            var attemptCached = false
            try {
                connection.instanceFollowRedirects = false
                connection.connectTimeout = CONNECT_TIMEOUT_MS
                connection.readTimeout = READ_TIMEOUT_MS
                connection.requestMethod = "GET"
                if (mangaSource == MangaSource.GOD_DOUJIN) {
                    connection.setRequestProperty("Referer", "https://god-doujin.com/")
                }
                val status = try {
                    connection.responseCode
                } catch (failure: IOException) {
                    reportAttempt = shouldReportNode(current, urlValidator)
                    if (cancellation.cancelled || abort.stopped.get()) throw CancellationException("Transfer cancelled", failure)
                    throw RetryableTransferException("Image request failed", failure)
                }
                when (status) {
                    HttpURLConnection.HTTP_MOVED_PERM,
                    HttpURLConnection.HTTP_MOVED_TEMP,
                    HttpURLConnection.HTTP_SEE_OTHER,
                    307,
                    308 -> {
                        val location = connection.getHeaderField("Location")
                            ?: throw IOException("Image redirect has no Location header")
                        if (redirectCount == MAX_REDIRECTS) throw IOException("Too many image redirects")
                        current = if (urlValidator != null) MangaDexNodeScope.redirect(current, location, urlValidator)
                        else if (mangaSource != null) MangaUrlPolicy.redirectImage(mangaSource, current, location)
                        else validateUrl(current.resolve(location).toString())
                        return@repeat
                    }
                    HttpURLConnection.HTTP_UNAUTHORIZED, HttpURLConnection.HTTP_FORBIDDEN ->
                        if (urlValidator != null && status == HttpURLConnection.HTTP_FORBIDDEN) {
                            reportAttempt = shouldReportNode(current, urlValidator)
                            throw MangaDexManifestRefreshRequired("MangaDex node rejected page request (HTTP $status).")
                        } else {
                            reportAttempt = shouldReportNode(current, urlValidator)
                            throw PermanentBatchFailure("Image host refused access (HTTP $status).")
                        }
                    404, 410 -> {
                        reportAttempt = shouldReportNode(current, urlValidator)
                        if (urlValidator != null) throw MangaDexManifestRefreshRequired("MangaDex node page expired (HTTP $status).")
                        throw PermanentBatchFailure("Image request failed (HTTP $status)")
                    }
                    429 -> {
                        reportAttempt = shouldReportNode(current, urlValidator)
                        gate.extend(connection.getHeaderField("Retry-After"))
                        throw RetryableTransferException("Image host rate limited the request", refreshNode = false)
                    }
                    408 -> { reportAttempt = shouldReportNode(current, urlValidator); throw RetryableTransferException("Image request timed out (HTTP 408)") }
                    in 500..599 -> { reportAttempt = shouldReportNode(current, urlValidator); throw RetryableTransferException("Image server error (HTTP $status)") }
                    in 200..299 -> { reportAttempt = shouldReportNode(current, urlValidator); attemptCached = connection.getHeaderField("X-Cache")?.equals("HIT", true) == true }
                    else -> {
                        reportAttempt = shouldReportNode(current, urlValidator)
                        throw PermanentBatchFailure("Image request failed (HTTP $status)")
                    }
                }

                val mediaType = connection.contentType?.substringBefore(';')?.trim()
                if (mediaType?.startsWith("image/", ignoreCase = true) != true || mediaType.length <= "image/".length) {
                    throw PermanentBatchFailure("Image response has a non-image media type")
                }
                val signature = ByteArray(12)
                val input = try {
                    connection.inputStream
                } catch (failure: IOException) {
                    if (cancellation.cancelled || abort.stopped.get()) throw CancellationException("Transfer cancelled", failure)
                    throw RetryableTransferException("Could not read image response", failure)
                }
                input.use { stream ->
                    var headerSize = 0
                    while (headerSize < signature.size) {
                        val read = try {
                            stream.read(signature, headerSize, signature.size - headerSize)
                        } catch (failure: IOException) {
                            if (cancellation.cancelled || abort.stopped.get()) throw CancellationException("Transfer cancelled", failure)
                            throw RetryableTransferException("Could not read image response", failure)
                        }
                        if (read < 0) break
                        headerSize += read
                        attemptBytes += read
                    }
                    val extension = rasterExtension(signature, headerSize)
                        ?: throw PermanentBatchFailure("Image response is not a supported raster image")
                    val contentLength = connection.getHeaderField("Content-Length")
                    val expectedLength = contentLength?.trim()?.toLongOrNull()
                    if (contentLength != null && (expectedLength == null || expectedLength < 0L)) {
                        throw PermanentBatchFailure("Image response has an invalid Content-Length")
                    }
                    var actualLength = headerSize.toLong()
                    FileOutputStream(temp).use { output ->
                        output.write(signature, 0, headerSize)
                        val buffer = ByteArray(COPY_BUFFER_SIZE)
                        while (true) {
                            checkCancellation(cancellation)
                            if (abort.stopped.get()) throw CancellationException("Chapter transfer stopped")
                            val read = try {
                                stream.read(buffer)
                            } catch (failure: IOException) {
                                if (cancellation.cancelled || abort.stopped.get()) throw CancellationException("Transfer cancelled", failure)
                                throw RetryableTransferException("Could not read image response", failure)
                            }
                            if (read < 0) break
                            output.write(buffer, 0, read)
                            actualLength += read
                            attemptBytes += read
                        }
                        output.fd.sync()
                    }
                    if (expectedLength != null && actualLength != expectedLength) {
                        throw PermanentBatchFailure("Image byte count does not match Content-Length")
                    }
                    attemptSuccess = true
                    return extension
                }
            } finally {
                try {
                    if (reportAttempt) {
                        try {
                            onAttempt(MangaDexPageAttempt(
                                attemptUrl, attemptSuccess, attemptBytes,
                                TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - attemptStarted), attemptCached,
                            ))
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (_: Throwable) {
                            // MangaDex reporting is best effort; reporting failures must not fail image transfer.
                        }
                    }
                } finally {
                    abort.remove(connection)
                    connection.disconnect()
                }
            }
        }
        throw IOException("Image redirect loop ended unexpectedly")
    }

    private fun validateImageUrl(value: String, source: MangaSource?, override: ((String) -> URI)?): URI =
        when {
            override != null -> override(value)
            source == null -> validateUrl(value)
            else -> MangaUrlPolicy.validateImage(source, value)
        }

    private fun shouldReportNode(url: URI, validator: ((String) -> URI)?): Boolean =
        validator != null && !url.host.orEmpty().contains("mangadex.org", ignoreCase = true)

    private fun rasterExtension(bytes: ByteArray, size: Int): String? = when {
        size >= 8 && bytes.copyOfRange(0, 8).contentEquals(PNG_SIGNATURE) -> "png"
        size >= 3 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() && bytes[2] == 0xFF.toByte() -> "jpg"
        size >= 6 && String(bytes, 0, 6, Charsets.US_ASCII) in setOf("GIF87a", "GIF89a") -> "gif"
        size >= 12 && String(bytes, 0, 4, Charsets.US_ASCII) == "RIFF" &&
            String(bytes, 8, 4, Charsets.US_ASCII) == "WEBP" -> "webp"
        size >= 2 && bytes[0] == 'B'.code.toByte() && bytes[1] == 'M'.code.toByte() -> "bmp"
        else -> null
    }

    private fun checkCancellation(cancellation: BatchCancellation) {
        if (cancellation.cancelled) throw CancellationException("Batch cancelled")
    }

    internal class TransferAbort {
        val stopped = AtomicBoolean()
        val stoppedSignal = CompletableDeferred<Unit>()
        private val connections = ConcurrentHashMap.newKeySet<HttpURLConnection>()
        fun add(connection: HttpURLConnection) {
            if (stopped.get()) connection.disconnect() else {
                connections += connection
                if (stopped.get() && connections.remove(connection)) connection.disconnect()
            }
        }
        fun remove(connection: HttpURLConnection) { connections.remove(connection) }
        fun stop() {
            if (stopped.compareAndSet(false, true)) {
                stoppedSignal.complete(Unit)
                connections.toList().forEach(HttpURLConnection::disconnect)
                connections.clear()
            }
        }
    }

    internal class RetryAfterGate {
        private val lock = Any()
        private var reopenAtMillis = 0L

        suspend fun awaitStart(cancellation: BatchCancellation, abort: TransferAbort) {
            while (true) {
                if (cancellation.cancelled || abort.stopped.get()) throw CancellationException("Transfer cancelled")
                val wait = synchronized(lock) {
                    (reopenAtMillis - elapsedMillis()).coerceAtLeast(0L)
                        .also { if (it == 0L) return }
                }
                val stopped = withTimeoutOrNull(wait.coerceAtMost(MAX_GATE_SLEEP_MS)) {
                    abort.stoppedSignal.await()
                    true
                } == true
                if (stopped) throw CancellationException("Transfer cancelled")
            }
        }

        fun extend(value: String?) {
            val requested = parseRetryAfter(value, System.currentTimeMillis())
            val now = elapsedMillis()
            val deadline = if (requested > Long.MAX_VALUE - now) Long.MAX_VALUE else now + requested
            synchronized(lock) { reopenAtMillis = maxOf(reopenAtMillis, deadline) }
        }

        private fun parseRetryAfter(value: String?, now: Long): Long {
            val trimmed = value?.trim()
            if (!trimmed.isNullOrEmpty() && trimmed.all { it in '0'..'9' }) {
                val maxSeconds = Long.MAX_VALUE / 1_000L
                var seconds = 0L
                for (char in trimmed) {
                    val digit = char - '0'
                    if (seconds > (maxSeconds - digit) / 10L) return Long.MAX_VALUE
                    seconds = seconds * 10L + digit
                }
                return seconds * 1_000L
            }
            return try {
                (ZonedDateTime.parse(value, DateTimeFormatter.RFC_1123_DATE_TIME).toInstant().toEpochMilli() - now)
                    .coerceAtLeast(0L)
            } catch (_: Exception) {
                DEFAULT_RETRY_AFTER_MS
            }
        }

        private fun elapsedMillis(): Long = System.nanoTime() / 1_000_000L
    }

    private class RetryableTransferException(
        message: String,
        cause: Throwable? = null,
        val refreshNode: Boolean = true,
    ) : IOException(message, cause)

    private companion object {
        const val MAX_WORKERS = 6
        const val MAX_ATTEMPTS = 3
        const val MAX_REDIRECTS = 5
        const val CONNECT_TIMEOUT_MS = 15_000
        const val READ_TIMEOUT_MS = 20_000
        const val COPY_BUFFER_SIZE = 32 * 1024
        const val DEFAULT_RETRY_AFTER_MS = 1_000L
        const val MAX_GATE_SLEEP_MS = 60_000L
        val BACKOFF_MS = longArrayOf(250L, 500L)
        val PNG_SIGNATURE = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
    }
}
