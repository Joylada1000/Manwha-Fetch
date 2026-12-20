package com.joylada.mahwafetch

import com.sun.net.httpserver.HttpServer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.net.InetSocketAddress
import java.net.URL
import java.time.Instant
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

class MangaDexCatalogTest {
    private lateinit var server: HttpServer
    private val requests = CopyOnWriteArrayList<String>()
    private lateinit var url: String

    @Before fun start() {
        server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/") { exchange ->
            requests += exchange.requestURI.toString()
            val body = when {
                exchange.requestURI.path == "/manga/$MANGA_ID" -> metadata().toString()
                exchange.requestURI.path == "/manga/$MANGA_ID/feed" && exchange.requestURI.rawQuery?.contains("offset=0") == true ->
                    page(listOf(
                        chapter("1", "old", "2024-01-01T00:00:00Z", "2"),
                        chapter("1.0", "new", "2025-01-01T00:00:00Z", "1"),
                        chapter("One-Shot", "special", null, "3"),
                        chapter("3", "lexically later", "2025-01-01T01:00:00+02:00", "5"),
                        chapter("3.0", "chronologically later", "2025-01-01T00:30:00Z", "6"),
                        chapter("90", "other language", "2025-01-01T00:00:00Z", "7", language = "es-la"),
                        chapter("91", "external", "2025-01-01T00:00:00Z", "8", externalUrl = "https://example.org"),
                        chapter("92", "unavailable", "2025-01-01T00:00:00Z", "9", unavailable = true),
                        chapter("93", "future publish", "2025-01-01T00:00:00Z", "10", publishAt = "2027-01-01T00:00:00Z"),
                        chapter("96", "future readable", "2027-01-01T00:00:00Z", "13"),
                        chapter("94", "empty", "2025-01-01T00:00:00Z", "11", pages = 0),
                        chapter("95", "missing pages", "2025-01-01T00:00:00Z", "12", pages = null),
                    ), 13)
                exchange.requestURI.path == "/manga/$MANGA_ID/feed" && exchange.requestURI.rawQuery?.contains("offset=12") == true ->
                    page(listOf(chapter("2", "second", "2025-02-01T00:00:00Z", "4")), 13)
                exchange.requestURI.path == "/malformed" -> "{bad json}"
                exchange.requestURI.path == "/redirect" -> {
                    exchange.responseHeaders.add("Location", "https://attacker.example/data")
                    exchange.sendResponseHeaders(302, -1)
                    exchange.close()
                    return@createContext
                }
                else -> "{}"
            }.toByteArray()
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(200, body.size.toLong())
            exchange.responseBody.use { it.write(body) }
        }
        server.start()
        url = "https://mangadex.org/title/$MANGA_ID/sample-slug"
    }

    @After fun stop() { server.stop(0) }

    @Test fun paginatesEnglishFeedAndKeepsNewestDuplicateAndGroups() {
        val result = catalog().fetch(url)
        assertEquals("Example title", result.title)
        assertEquals(listOf("1", "2", "3", null), result.releases.map { it.chapter?.stripTrailingZeros()?.toPlainString() })
        assertEquals("new", result.releases.first().title)
        assertEquals("chronologically later", result.releases[2].title)
        assertEquals(listOf("Group 1"), result.releases.first().groups)
        assertTrue(requests.any { it.contains("translatedLanguage%5B%5D=en") })
        assertTrue(requests.any { it.contains("offset=12") })
        assertTrue(requests.first { it.contains("/feed?") }.contains("includeEmptyPages=0&includeExternalUrl=0&includeFutureUpdates=0&includeFuturePublishAt=0&includeUnavailable=0"))
    }

    @Test fun emptyEnglishFeedIsValid() {
        val empty = catalog { path ->
            if (path.contains("/feed?"))
                response(200, page(emptyList(), 0)) else response(200, metadata().toString())
        }.fetch(url)
        assertTrue(empty.releases.isEmpty())
    }

    @Test fun rejectsForeignStoryBeforeAnyRequest() {
        assertThrows(MangaDexCatalogException::class.java) { catalog().fetch("https://evil.example/title/$MANGA_ID") }
        assertTrue(requests.isEmpty())
    }

    @Test fun malformedJsonFailsClearly() {
        val malformed = catalog { response(200, "{bad json}") }
        assertThrows(MangaDexCatalogException::class.java) { malformed.fetch(url) }
    }

    @Test fun redirectsAreNotFollowed() {
        val catalog = catalog { path -> if (path.startsWith("/manga/")) response(302, "") else response(200, metadata().toString()) }
        assertThrows(MangaDexCatalogException::class.java) { catalog.fetch(url) }
    }

    private fun catalog(response: ((String) -> HttpResponse)? = null) = MangaDexCatalog(
        openConnection = { target ->
            val path = target.file
            if (response == null) URL("http://127.0.0.1:${server.address.port}$path").openConnection() as java.net.HttpURLConnection
            else FakeConnection(target, response(path))
        },
        now = { Instant.parse("2026-01-01T00:00:00Z") },
    )

    private data class HttpResponse(val status: Int, val content: String)
    private fun response(status: Int, content: String) = HttpResponse(status, content)

    private class FakeConnection(url: URL, private val response: HttpResponse) : java.net.HttpURLConnection(url) {
        override fun connect() {}
        override fun disconnect() {}
        override fun usingProxy() = false
        override fun getResponseCode() = response.status
        override fun getInputStream() = response.content.byteInputStream()
    }

    private fun metadata() = JSONObject().put("result", "ok").put("data", JSONObject().put("attributes", JSONObject().put("title", JSONObject().put("en", "Example title"))))
    private fun page(chapters: List<JSONObject>, total: Int) = JSONObject().put("result", "ok").put("total", total).put("data", JSONArray(chapters)).toString()
    private fun chapter(
        number: String?, title: String, readableAt: String?, group: String, pages: Int? = 1,
        language: String = "en", externalUrl: String? = null, unavailable: Boolean = false, publishAt: String? = null,
    ): JSONObject {
        val attributes = JSONObject().put("translatedLanguage", language).put("title", title).put("isUnavailable", unavailable)
        pages?.let { attributes.put("pages", it) }
        externalUrl?.let { attributes.put("externalUrl", it) }
        publishAt?.let { attributes.put("publishAt", it) }
        if (number != null) attributes.put("chapter", number)
        if (readableAt != null) attributes.put("readableAt", readableAt).put("updatedAt", readableAt)
        return JSONObject().put("id", UUID.nameUUIDFromBytes("$number-$title".toByteArray()).toString())
            .put("attributes", attributes)
            .put("relationships", JSONArray().put(JSONObject().put("id", "group-$group").put("type", "scanlation_group").put("attributes", JSONObject().put("name", "Group $group"))))
    }

    private companion object { const val MANGA_ID = "58e7285c-c8ea-4161-97ca-3fad43bfdc1b" }
}
