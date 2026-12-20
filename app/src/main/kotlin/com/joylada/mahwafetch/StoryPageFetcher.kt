package com.joylada.mahwafetch

import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.nio.charset.Charset
import java.nio.charset.StandardCharsets
import java.util.Locale

internal data class FetchedStoryPage(val html: String, val finalUrl: String)

/** Bounded, cancellable story-page transport. Source identity remains fixed through redirects. */
internal class StoryPageFetcher(
    private val openConnection: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
) {
    fun fetch(
        start: URI,
        checkActive: () -> Unit,
        onConnection: (HttpURLConnection?) -> Unit = {},
    ): FetchedStoryPage {
        val source = MangaUrlPolicy.sourceForStory(start.toString())
        var current = MangaUrlPolicy.validateDocument(source, start.toString())
        repeat(MAX_REDIRECTS + 1) { redirectCount ->
            checkActive()
            val connection = openConnection(current.toURL())
            onConnection(connection)
            try {
                connection.instanceFollowRedirects = false
                connection.connectTimeout = TIMEOUT_MS
                connection.readTimeout = TIMEOUT_MS
                connection.requestMethod = "GET"
                connection.setRequestProperty("Accept", "text/html,application/xhtml+xml")
                connection.setRequestProperty("User-Agent", USER_AGENT)
                checkActive()
                when (val status = connection.responseCode) {
                    HTTP_MOVED_PERMANENTLY, HTTP_FOUND, HTTP_SEE_OTHER, HTTP_TEMPORARY_REDIRECT, HTTP_PERMANENT_REDIRECT -> {
                        if (redirectCount == MAX_REDIRECTS) throw UpMangaChapterFetcher.FatalFetchException("Too many story redirects")
                        val location = connection.getHeaderField("Location")
                            ?: throw UpMangaChapterFetcher.FatalFetchException("Story redirect has no destination")
                        current = MangaUrlPolicy.redirectDocument(source, current, location)
                    }
                    in 200..299 -> {
                        val mediaType = connection.contentType?.substringBefore(';')?.trim()?.lowercase(Locale.ROOT)
                        if (mediaType !in HTML_TYPES) throw UpMangaChapterFetcher.FatalFetchException(
                            "${source.displayName} returned unexpected page type: ${mediaType ?: "unknown"}")
                        if (connection.contentLengthLong > MAX_HTML_BYTES) throw UpMangaChapterFetcher.FatalFetchException(
                            "Story document exceeds 4 MiB limit")
                        val bytes = connection.inputStream.use { input ->
                            val output = ByteArrayOutputStream()
                            val buffer = ByteArray(8192)
                            while (true) {
                                checkActive()
                                val count = input.read(buffer)
                                if (count < 0) break
                                if (output.size() + count > MAX_HTML_BYTES) throw UpMangaChapterFetcher.FatalFetchException(
                                    "Story document exceeds 4 MiB limit")
                                output.write(buffer, 0, count)
                            }
                            output.toByteArray()
                        }
                        checkActive()
                        return FetchedStoryPage(String(bytes, responseCharset(connection)), current.toString())
                    }
                    HTTP_UNAUTHORIZED, HTTP_FORBIDDEN -> throw UpMangaChapterFetcher.FatalFetchException(
                        "${source.displayName} refused access (HTTP $status); complete story data unavailable")
                    else -> throw UpMangaChapterFetcher.FatalFetchException(
                        "${source.displayName} story request failed (HTTP $status)")
                }
            } finally {
                onConnection(null)
                connection.disconnect()
            }
        }
        throw UpMangaChapterFetcher.FatalFetchException("Too many story redirects")
    }

    private fun responseCharset(connection: HttpURLConnection): Charset {
        val name = connection.contentType.orEmpty().split(';').firstNotNullOfOrNull { part ->
            part.trim().takeIf { it.startsWith("charset=", ignoreCase = true) }
                ?.substringAfter('=')?.trim()?.trim('"', '\'')
        }
        return name?.let { runCatching { Charset.forName(it) }.getOrNull() } ?: StandardCharsets.UTF_8
    }

    private companion object {
        const val MAX_REDIRECTS = 5
        const val MAX_HTML_BYTES = 4 * 1024 * 1024
        const val TIMEOUT_MS = 15_000
        const val USER_AGENT = "CodexFetch/0.1.5 (Android)"
        const val HTTP_UNAUTHORIZED = 401
        const val HTTP_FORBIDDEN = 403
        const val HTTP_MOVED_PERMANENTLY = HttpURLConnection.HTTP_MOVED_PERM
        const val HTTP_FOUND = HttpURLConnection.HTTP_MOVED_TEMP
        const val HTTP_SEE_OTHER = HttpURLConnection.HTTP_SEE_OTHER
        const val HTTP_TEMPORARY_REDIRECT = 307
        const val HTTP_PERMANENT_REDIRECT = 308
        val HTML_TYPES = setOf("text/html", "application/xhtml+xml")
    }
}
