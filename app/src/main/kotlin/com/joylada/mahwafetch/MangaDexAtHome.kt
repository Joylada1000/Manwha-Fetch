package com.joylada.mahwafetch

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.nio.charset.StandardCharsets
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONException
import org.json.JSONObject

internal data class MangaDexImageManifest(
    val chapterId: String,
    val scope: MangaDexNodeScope,
    val baseUrl: String,
    val hash: String,
    val filenames: List<String>,
    val fetchedAtMillis: Long,
) {
    val expiresAtMillis: Long get() = fetchedAtMillis + MANIFEST_TTL_MILLIS
    val imageUrls: List<String> get() = filenames.map(scope::pageUrl)

    fun isExpired(nowMillis: Long = System.currentTimeMillis()): Boolean = nowMillis >= expiresAtMillis

    private companion object {
        const val MANIFEST_TTL_MILLIS = 15 * 60 * 1_000L
    }
}

/** Resolves one chapter's ordered MangaDex@Home `data` list. */
internal class MangaDexAtHomeClient(
    private val openConnection: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
    private val nowMillis: () -> Long = System::currentTimeMillis,
) {
    suspend fun fetch(chapterId: String, cancellation: BatchCancellation): MangaDexImageManifest = withContext(Dispatchers.IO) {
        if (runCatching { UUID.fromString(chapterId) }.isFailure) throw PermanentBatchFailure("MangaDex chapter ID is invalid.")
        MangaDexSharedRateLimits.awaitAtHome { checkActive(cancellation) }
        val connection = openConnection(URL("https://api.mangadex.org/at-home/server/$chapterId?forcePort443=true"))
        val registration = cancellation.onCancel(connection::disconnect)
        try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = TIMEOUT_MS
            connection.readTimeout = TIMEOUT_MS
            connection.requestMethod = "GET"
            connection.setRequestProperty("Accept", "application/json")
            connection.setRequestProperty("User-Agent", USER_AGENT)
            checkActive(cancellation)
            val status = connection.responseCode
            if (status == 429) {
                MangaDexSharedRateLimits.extendFromRateLimitHeader(connection.getHeaderField("X-RateLimit-Retry-After"))
                throw IOException("MangaDex@Home rate limited the request.")
            }
            if (status in 400..499) throw PermanentBatchFailure("MangaDex@Home rejected chapter (HTTP $status).")
            if (status !in 200..299) throw IOException("MangaDex@Home failed (HTTP $status).")
            if (connection.contentLengthLong > MAX_RESPONSE_BYTES) throw PermanentBatchFailure("MangaDex@Home response exceeded size limit.")
            val bytes = connection.inputStream.use { input ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(8_192)
                while (true) {
                    checkActive(cancellation)
                    val count = input.read(buffer)
                    if (count < 0) break
                    if (output.size() + count > MAX_RESPONSE_BYTES) throw PermanentBatchFailure("MangaDex@Home response exceeded size limit.")
                    output.write(buffer, 0, count)
                }
                output.toByteArray()
            }
            val json = try { JSONObject(String(bytes, StandardCharsets.UTF_8)) }
            catch (failure: JSONException) { throw PermanentBatchFailure("MangaDex@Home returned malformed JSON.").also { it.initCause(failure) } }
            val baseUrl = json.optString("baseUrl").takeIf(String::isNotBlank)
                ?: throw PermanentBatchFailure("MangaDex@Home response has no image base URL.")
            val chapter = json.optJSONObject("chapter") ?: throw PermanentBatchFailure("MangaDex@Home response has no chapter metadata.")
            val hash = chapter.optString("hash").takeIf(String::isNotBlank)
                ?: throw PermanentBatchFailure("MangaDex@Home response has no page hash.")
            val pages = chapter.optJSONArray("data") ?: throw PermanentBatchFailure("MangaDex@Home response has no original-quality pages.")
            val filenames = buildList {
                for (index in 0 until pages.length()) {
                    val filename = pages.optString(index).trim()
                    if (filename.isEmpty() || filename == "null") throw PermanentBatchFailure("MangaDex@Home page list is malformed.")
                    add(filename)
                }
            }
            if (filenames.isEmpty()) throw PermanentBatchFailure("MangaDex chapter has no readable pages.")
            val scope = MangaDexNodeScope.fromApi(baseUrl, hash)
            filenames.forEach(scope::pageUrl)
            MangaDexImageManifest(chapterId, scope, baseUrl, hash, filenames, nowMillis())
        } finally {
            registration.close()
            connection.disconnect()
        }
    }

    private fun checkActive(cancellation: BatchCancellation) {
        if (cancellation.cancelled || Thread.currentThread().isInterrupted) throw CancellationException("MangaDex request cancelled")
    }

    private companion object {
        const val MAX_RESPONSE_BYTES = 512 * 1024
        const val TIMEOUT_MS = 15_000
        const val USER_AGENT = "CodexFetch/0.1.7 (Android)"
    }
}

internal class MangaDexImageReporter(
    private val openConnection: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
) {
    suspend fun report(baseUrl: String, attempt: MangaDexPageAttempt, cancellation: BatchCancellation) = withContext(Dispatchers.IO) {
        if (baseUrl.contains("mangadex.org", ignoreCase = true) || cancellation.cancelled) return@withContext
        val connection = runCatching { openConnection(URL(REPORT_URL)) }.getOrNull() ?: return@withContext
        val registration = cancellation.onCancel(connection::disconnect)
        try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = REPORT_TIMEOUT_MS
            connection.readTimeout = REPORT_TIMEOUT_MS
            connection.requestMethod = "POST"
            connection.doOutput = true
            connection.setRequestProperty("Content-Type", "application/json")
            connection.setRequestProperty("Accept", "application/json")
            connection.setRequestProperty("User-Agent", USER_AGENT)
            val body = JSONObject().apply {
                put("url", attempt.url)
                put("success", attempt.success)
                put("bytes", attempt.bytes)
                put("duration", attempt.durationMillis)
                put("cached", attempt.cached)
            }.toString().toByteArray(StandardCharsets.UTF_8)
            connection.setFixedLengthStreamingMode(body.size)
            connection.outputStream.use { it.write(body) }
            if (connection.responseCode !in 200..299) return@withContext
        } catch (_: Exception) {
            // Best-effort reporting cannot change downloaded page result.
        } finally {
            registration.close()
            connection.disconnect()
        }
    }

    private companion object {
        const val REPORT_URL = "https://api.mangadex.network/report"
        const val REPORT_TIMEOUT_MS = 2_000
        const val USER_AGENT = "CodexFetch/0.1.7 (Android)"
    }
}
