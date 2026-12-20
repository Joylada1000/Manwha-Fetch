package com.joylada.mahwafetch

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class MangaParserTest {
    private val parser = MangaParser()

    @Test fun parsesGoMangaChapterListAndReaderPayloadInOrder() {
        val story = """
            <h1>Goddess</h1><ul id="chapterlist">
              <li data-num="2"><a href="/goddess-abundance-genius/chapter-2">Chapter 2</a></li>
              <li data-num="1"><a href="/goddess-abundance-genius/chapter-1">Chapter 1</a></li>
              <li data-num="1"><a href="/goddess-abundance-genius/chapter-1-alt">Alt 1</a></li>
            </ul>
        """.trimIndent()
        assertEquals(listOf("Chapter 1", "Alt 1", "Chapter 2"),
            parser.parseStory(story, "https://www.go-manga.com/goddess-abundance-genius/").map { it.title })

        val script = """<script>ts_reader.run({"sources":[{"images":["/pages/1.jpg","/pages/2.jpg"]}]});</script>"""
        assertEquals(listOf("https://www.go-manga.com/pages/1.jpg", "https://www.go-manga.com/pages/2.jpg"),
            parser.parseImages(script, "https://www.go-manga.com/chapter-1"))
    }

    @Test fun parsesGodDoujinChapterListAndReaderPayloadInOrder() {
        val story = """
            <h1>I Banged All My Classmates After Graduation</h1><ul id="chapterlist">
              <li data-id="{{id}}" data-num="{{number}}"><a href="#/chapter-{{number}}">Template chapter</a></li>
              <li data-num="2"><a href="/series/chapter-2">Chapter 2</a></li>
              <li data-num="1"><a href="/series/chapter-1">Chapter 1</a></li>
            </ul>
        """.trimIndent()
        val chapters = parser.parseStory(story, "https://god-doujin.com/manga/series/")
        assertEquals(listOf("Chapter 1", "Chapter 2"), chapters.map { it.title })
        assertEquals(listOf(
            "https://god-doujin.com/series/chapter-1",
            "https://god-doujin.com/series/chapter-2",
        ), chapters.map { it.url })

        val script = """<script>ts_reader.run({"sources":[{"images":["https://server1.webtoon168.com/img-api/page-1.jpeg","https://server1.webtoon168.com/img-api/page-2.jpeg"]}]});</script>"""
        assertEquals(listOf(
            "https://server1.webtoon168.com/img-api/page-1.jpeg",
            "https://server1.webtoon168.com/img-api/page-2.jpeg",
        ), parser.parseImages(script, chapters.first().url))
    }

    @Test fun GoMangaRejectsReaderDomWithoutCompleteOrderedPayload() {
        val html = """
            <img class="ts-main-image" src="/placeholder.png" data-src="/pages/1.jpg">
            <img class="ts-main-image" src="/placeholder.png" data-src="/pages/1.jpg">
            <img class="ts-main-image" src="/placeholder.png" data-src="/loading.gif">
            <img class="ts-main-image" src="/real.jpg">
        """.trimIndent()
        assertThrows(ParseException::class.java) {
            parser.parseImages(html, "https://www.go-manga.com/chapter-1")
        }
    }

    @Test fun comixNeverReturnsPartialChapterOrPageLists() {
        assertThrows(ParseException::class.java) {
            parser.parseStory("<a href='/chapter-1'>Chapter 1</a>", "https://comix.to/title/klv0e-story")
        }
        assertThrows(ParseException::class.java) {
            parser.parseImages("<img src='https://cdn.example/page.jpg'>", "https://comix.to/title/klv0e-story/chapter-1")
        }
    }
}
