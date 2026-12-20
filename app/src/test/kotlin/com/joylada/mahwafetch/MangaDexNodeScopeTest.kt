package com.joylada.mahwafetch

import java.net.URI
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MangaDexNodeScopeTest {
    private val hash = "abc123"

    @Test
    fun preservesDynamicPortAndPathForSafePageSegments() {
        val scope = MangaDexNodeScope.fromApi("https://node-4.mangadex.network:8443/custom/node/", hash)
        assertEquals(
            "https://node-4.mangadex.network:8443/custom/node/data/abc123/1-page.jpg",
            scope.pageUrl("1-page.jpg"),
        )
    }

    @Test
    fun rejectsUntrustedBaseAndHostileSegments() {
        listOf(
            "http://node.mangadex.network/",
            "https://user@node.mangadex.network/",
            "https://node.mangadex.network/?x=1",
            "https://node.mangadex.network/#fragment",
            "https://evil-mangadex.network/",
            "https://node.mangadex.network/a/../b",
            "https://node.mangadex.network/a%2fb",
        ).forEach { base -> assertRejected { MangaDexNodeScope.fromApi(base, hash) } }
        val scope = MangaDexNodeScope.fromApi("https://node.mangadex.network/base", hash)
        listOf("../escape.jpg", "%2e%2e", "nested/page.jpg", "bad%2fpath.jpg", "")
            .forEach { name -> assertRejected { scope.pageUrl(name) } }
    }

    @Test
    fun pagesAndRedirectsMustStayOnExactOriginAndChapterDataPath() {
        val scope = MangaDexNodeScope.fromApi("https://node.mangadex.network/base", hash)
        val page = URI(scope.pageUrl("1.jpg"))
        assertEquals(page, scope.validatePageUrl(page.toString()))
        listOf(
            "https://other.mangadex.network/base/data/abc123/1.jpg",
            "https://node.mangadex.network/base/data/other/1.jpg",
            "https://node.mangadex.network/base/data/abc123/../escape.jpg",
            "https://node.mangadex.network/base/data/abc123/%2fescape.jpg",
            "https://node.mangadex.network/base/data/abc123/1.jpg?token=x",
            "https://node.mangadex.network/base/data/abc123/1.jpg#part",
        ).forEach { value -> assertRejected { scope.validatePageUrl(value) } }
        assertRejected { MangaDexNodeScope.redirect(page, "https://evil.example/x", scope::validatePageUrl) }
    }

    private fun assertRejected(block: () -> Any?) {
        assertTrue(runCatching(block).isFailure)
    }
}
