package com.joylada.mahwafetch

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.nio.charset.Charset
import java.nio.charset.StandardCharsets
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

internal data class FetchedChapterPage(val html: String, val finalUrl: String)

/** Fetches one bounded chapter document; parsing and downstream batch state stay outside this class. */
internal class UpMangaChapterFetcher(
    private val validateUrl: (String) -> URI = MangaUrlPolicy::validateAnyDocument,
    private val openConnection: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
) {
    suspend fun fetch(chapterUrl: String, cancellation: BatchCancellation): FetchedChapterPage =
        withContext(Dispatchers.IO) {
            repeat(MAX_ATTEMPTS) { attempt ->
                checkActive(cancellation)
                try {
                    return@withContext fetchOnce(chapterUrl, cancellation)
                } catch (failure: RetryableFetchException) {
                    if (attempt + 1 == MAX_ATTEMPTS) throw IOException("Chapter request failed after bounded retries", failure)
                    val retryAfterMs = failure.retryAfterMs
                    if (retryAfterMs == null) delay(RETRY_DELAYS_MS[attempt])
                    else waitRetryAfter(retryAfterMs, cancellation)
                } catch (failure: FatalFetchException) {
                    throw failure
                } catch (failure: PermanentBatchFailure) {
                    throw failure
                } catch (failure: IOException) {
                    if (attempt + 1 == MAX_ATTEMPTS || cancellation.cancelled) throw failure
                    delay(RETRY_DELAYS_MS[attempt])
                }
            }
            throw IOException("Chapter request failed")
        }

    private fun fetchOnce(start: String, cancellation: BatchCancellation): FetchedChapterPage {
        val source = MangaUrlPolicy.sourceForDocumentOrNull(start)
        var current = validateChapterUrl(source, start)
        repeat(MAX_REDIRECTS + 1) { redirectCount ->
            checkActive(cancellation)
            current = validateChapterUrl(source, current.toString())
            val connection = openConnection(current.toURL())
            val registration = cancellation.onCancel(connection::disconnect)
            try {
                connection.instanceFollowRedirects = false
                connection.connectTimeout = TIMEOUT_MS
                connection.readTimeout = TIMEOUT_MS
                connection.requestMethod = "GET"
                connection.setRequestProperty("Accept", "text/html,application/xhtml+xml")
                checkActive(cancellation)
                when (val status = connection.responseCode) {
                    HTTP_MOVED_PERMANENTLY, HTTP_FOUND, HTTP_SEE_OTHER, HTTP_TEMPORARY_REDIRECT, HTTP_PERMANENT_REDIRECT -> {
                        if (redirectCount == MAX_REDIRECTS) throw IOException("Too many chapter redirects")
                        val location = connection.getHeaderField("Location")
                            ?: throw IOException("Chapter redirect has no destination")
                        current = if (source != null) MangaUrlPolicy.redirectDocument(source, current, location)
                        else validateUrl(current.resolve(URI(location)).toString())
                    }
                    in 200..299 -> {
                        val mediaType = connection.contentType?.substringBefore(';')?.trim()?.lowercase(Locale.ROOT)
                        if (mediaType !in HTML_TYPES) throw FatalFetchException("Unexpected chapter content type: ${mediaType ?: "unknown"}")
                        if (connection.contentLengthLong > MAX_HTML_BYTES) throw FatalFetchException("Chapter document exceeds size limit")
                        val bytes = connection.inputStream.use { input ->
                            val output = ByteArrayOutputStream()
                            val buffer = ByteArray(8192)
                            while (true) {
                                checkActive(cancellation)
                                val count = input.read(buffer)
                                if (count < 0) break
                                if (output.size() + count > MAX_HTML_BYTES) throw FatalFetchException("Chapter document exceeds size limit")
                                output.write(buffer, 0, count)
                            }
                            output.toByteArray()
                        }
                        checkActive(cancellation)
                        return FetchedChapterPage(String(bytes, responseCharset(connection)), current.toString())
                    }
                    HTTP_UNAUTHORIZED, HTTP_FORBIDDEN -> throw FatalFetchException("${source?.displayName ?: "Manga source"} refused access (HTTP $status)")
                    HTTP_TOO_MANY_REQUESTS -> {
                        val retryAfterMs = parseRetryAfter(connection.getHeaderField("Retry-After"))
                        if (retryAfterMs > MAX_RETRY_AFTER_MS) {
                            throw FatalFetchException("Chapter server requested Retry-After beyond the 60-second retry limit")
                        }
                        throw RetryableFetchException("Chapter request rate limited (HTTP $status)", retryAfterMs)
                    }
                    HTTP_REQUEST_TIMEOUT -> throw RetryableFetchException("Chapter request timed out (HTTP $status)")
                    in 500..599 -> throw RetryableFetchException("Chapter server failed (HTTP $status)")
                    else -> throw FatalFetchException("Chapter request failed (HTTP $status)")
                }
            } finally {
                registration.close()
                connection.disconnect()
            }
        }
        throw IOException("Too many chapter redirects")
    }

    private fun validateChapterUrl(source: MangaSource?, value: String): URI =
        if (source == null) validateUrl(value) else MangaUrlPolicy.validateDocument(source, value)

    private fun responseCharset(connection: HttpURLConnection): Charset {
        val name = connection.contentType.orEmpty().split(';').firstNotNullOfOrNull { part ->
            part.trim().takeIf { it.startsWith("charset=", ignoreCase = true) }
                ?.substringAfter('=')?.trim()?.trim('"', '\'')
        }
        return name?.let { runCatching { Charset.forName(it) }.getOrNull() } ?: StandardCharsets.UTF_8
    }

    private fun checkActive(cancellation: BatchCancellation) {
        if (cancellation.cancelled || Thread.currentThread().isInterrupted) throw CancellationException("Chapter fetch cancelled")
    }

    private suspend fun waitRetryAfter(durationMs: Long, cancellation: BatchCancellation) {
        var remainingMs = durationMs
        while (remainingMs > 0L) {
            checkActive(cancellation)
            val waitMs = minOf(remainingMs, CANCELLATION_POLL_MS)
            val startedAt = System.nanoTime()
            delay(waitMs)
            remainingMs -= ((System.nanoTime() - startedAt) / NANOS_PER_MILLI).coerceAtLeast(1L)
        }
        checkActive(cancellation)
    }

    private fun parseRetryAfter(value: String?): Long {
        val trimmed = value?.trim()
        val requestedMs = if (!trimmed.isNullOrEmpty() && trimmed.all { it in '0'..'9' }) {
            (trimmed.toLongOrNull() ?: Long.MAX_VALUE).let { seconds ->
                if (seconds > Long.MAX_VALUE / 1_000L) Long.MAX_VALUE else seconds * 1_000L
            }
        } else {
            try {
                (ZonedDateTime.parse(trimmed, DateTimeFormatter.RFC_1123_DATE_TIME).toInstant().toEpochMilli() -
                    System.currentTimeMillis()).coerceAtLeast(0L)
            } catch (_: Exception) {
                DEFAULT_RETRY_AFTER_MS
            }
        }
        return requestedMs
    }

    private class RetryableFetchException(message: String, val retryAfterMs: Long? = null) : IOException(message)
    internal class FatalFetchException(message: String) : IOException(message)

    private companion object {
        const val MAX_ATTEMPTS = 3
        const val MAX_REDIRECTS = 5
        const val MAX_HTML_BYTES = 4 * 1024 * 1024
        const val TIMEOUT_MS = 15_000
        const val HTTP_REQUEST_TIMEOUT = 408
        const val HTTP_TOO_MANY_REQUESTS = 429
        const val DEFAULT_RETRY_AFTER_MS = 1_000L
        const val MAX_RETRY_AFTER_MS = 60_000L
        const val CANCELLATION_POLL_MS = 50L
        const val NANOS_PER_MILLI = 1_000_000L
        const val HTTP_UNAUTHORIZED = 401
        const val HTTP_FORBIDDEN = 403
        const val HTTP_MOVED_PERMANENTLY = HttpURLConnection.HTTP_MOVED_PERM
        const val HTTP_FOUND = HttpURLConnection.HTTP_MOVED_TEMP
        const val HTTP_SEE_OTHER = HttpURLConnection.HTTP_SEE_OTHER
        const val HTTP_TEMPORARY_REDIRECT = 307
        const val HTTP_PERMANENT_REDIRECT = 308
        val RETRY_DELAYS_MS = longArrayOf(250, 500)
        val HTML_TYPES = setOf("text/html", "application/xhtml+xml")
    }
}
