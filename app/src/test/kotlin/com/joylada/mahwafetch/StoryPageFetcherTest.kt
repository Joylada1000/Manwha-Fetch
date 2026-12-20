package com.joylada.mahwafetch

import java.io.ByteArrayInputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class StoryPageFetcherTest {
    @Test fun fetchesSmallStoryThroughInjectableProductionTransport() {
        val connection = FakeConnection(URL("https://www.go-manga.com/story"), 200, "text/html; charset=UTF-8", "story".toByteArray())
        val fetched = StoryPageFetcher { connection }.fetch(java.net.URI("https://www.go-manga.com/story"), {}, {})
        assertEquals("story", fetched.html)
        assertEquals("https://www.go-manga.com/story", fetched.finalUrl)
        assertEquals("CodexFetch/0.1.5 (Android)", connection.getRequestProperty("User-Agent"))
    }

    @Test fun rejectsOversizedBodyAndCrossSourceRedirectBeforeOpeningSecondHost() {
        val oversized = FakeConnection(URL("https://whytoon.com/content/mia-is-back"), 200, "text/html", ByteArray(0)).apply {
            declaredLength = 4L * 1024 * 1024 + 1
        }
        assertThrows(UpMangaChapterFetcher.FatalFetchException::class.java) {
            StoryPageFetcher { oversized }.fetch(java.net.URI("https://whytoon.com/content/mia-is-back"), {}, {})
        }

        val redirect = FakeConnection(URL("https://www.go-manga.com/story"), 302, null, byteArrayOf(), "https://whytoon.com/content/mia-is-back")
        var opens = 0
        assertThrows(PermanentBatchFailure::class.java) {
            StoryPageFetcher { opens++; redirect }.fetch(java.net.URI("https://www.go-manga.com/story"), {}, {})
        }
        assertEquals(1, opens)
    }

    @Test fun rejectsChunkedStoryBodyPastFourMiBLimit() {
        val connection = FakeConnection(URL("https://go-manga.com/story"), 200, "text/html", ByteArray(0)).apply {
            declaredLength = -1
            stream = ByteArrayInputStream(ByteArray(4 * 1024 * 1024 + 1))
        }
        assertThrows(UpMangaChapterFetcher.FatalFetchException::class.java) {
            StoryPageFetcher { connection }.fetch(java.net.URI("https://go-manga.com/story"), {}, {})
        }
        assertEquals(true, connection.disconnected)
    }

    @Test fun checksCancellationWhileReadingAndDisconnects() {
        val input = object : InputStream() {
            private var reads = 0
            override fun read(): Int { reads++; return if (reads == 1) 'x'.code else -1 }
        }
        val connection = FakeConnection(URL("https://go-manga.com/story"), 200, "text/html", byteArrayOf()).apply { stream = input }
        var checks = 0
        assertThrows(InterruptedException::class.java) {
            StoryPageFetcher { connection }.fetch(java.net.URI("https://go-manga.com/story"), {
                if (++checks > 4) throw InterruptedException("cancelled")
            }, {})
        }
        assertEquals(true, connection.disconnected)
    }

    private class FakeConnection(
        url: URL,
        private val status: Int,
        private val type: String?,
        bytes: ByteArray,
        private val location: String? = null,
    ) : HttpURLConnection(url) {
        var declaredLength = bytes.size.toLong()
        var stream: InputStream = ByteArrayInputStream(bytes)
        var disconnected = false
        override fun disconnect() { disconnected = true }
        override fun usingProxy() = false
        override fun connect() = Unit
        override fun getResponseCode() = status
        override fun getContentType() = type
        override fun getContentLengthLong() = declaredLength
        override fun getInputStream() = stream
        override fun getHeaderField(name: String?) = if (name.equals("Location", true)) location else null
    }
}
