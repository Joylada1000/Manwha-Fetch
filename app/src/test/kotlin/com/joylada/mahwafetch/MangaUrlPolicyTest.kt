package com.joylada.mahwafetch

import java.net.URI
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class MangaUrlPolicyTest {
    @Test fun acceptsSupportedDocumentAndPurposeSpecificImageHosts() {
        assertEquals(MangaSource.UP_MANGA, MangaUrlPolicy.sourceForStory("https://www.up-manga.com/story"))
        assertEquals(MangaSource.GO_MANGA, MangaUrlPolicy.sourceForStory("https://www.go-manga.com/story"))
        assertEquals(MangaSource.GOD_DOUJIN, MangaUrlPolicy.sourceForStory("https://god-doujin.com/manga/story"))
        assertEquals(MangaSource.WHYTOON, MangaUrlPolicy.sourceForStory("https://whytoon.com/content/mia-is-back"))
        assertEquals(MangaSource.COMIX, MangaUrlPolicy.sourceForStory("https://comix.to/title/klv0e"))
        assertEquals(URI("https://gd.whytoon.com/content/p.webp"),
            MangaUrlPolicy.resolveImage(MangaSource.WHYTOON, URI("https://gd.whytoon.com/"), "content/p.webp"))
        assertEquals(URI("https://server1.webtoon168.com/img-api/page.jpeg"),
            MangaUrlPolicy.resolveImage(MangaSource.GOD_DOUJIN, URI("https://server1.webtoon168.com/"), "img-api/page.jpeg"))
        assertThrows(PermanentBatchFailure::class.java) {
            MangaUrlPolicy.validateAnyImage("https://server1.webtoon168.com/img-api/page.jpeg")
        }
    }

    @Test fun rejectsUnsafeUrlsCrossSourceRedirectsAndWrongPurposeHosts() {
        listOf("http://www.go-manga.com/story", "https://user@go-manga.com/story", "https://go-manga.com:8443/x",
            "https://evilgo-manga.com/x", "https://comix.to.example.org/x").forEach { value ->
            assertThrows(value, PermanentBatchFailure::class.java) { MangaUrlPolicy.sourceForStory(value) }
        }
        assertThrows(PermanentBatchFailure::class.java) {
            MangaUrlPolicy.redirectDocument(MangaSource.GO_MANGA, URI("https://go-manga.com/story"), "https://whytoon.com/story")
        }
        assertThrows(PermanentBatchFailure::class.java) {
            MangaUrlPolicy.validateImage(MangaSource.WHYTOON, "https://other.whytoon.com/page.jpg")
        }
        assertThrows(PermanentBatchFailure::class.java) {
            MangaUrlPolicy.validateImage(MangaSource.COMIX, "https://cdn.example/page.jpg")
        }
        assertThrows(PermanentBatchFailure::class.java) {
            MangaUrlPolicy.redirectImage(MangaSource.GOD_DOUJIN, URI("https://server1.webtoon168.com/page.webp"), "https://evil.example/page.webp")
        }
        assertThrows(PermanentBatchFailure::class.java) {
            MangaUrlPolicy.redirectImage(MangaSource.WHYTOON, URI("https://gd.whytoon.com/page.webp"), "https://cdn.example/page.webp")
        }
    }
}
