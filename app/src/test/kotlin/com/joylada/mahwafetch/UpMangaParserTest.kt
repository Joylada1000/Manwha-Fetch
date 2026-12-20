package com.joylada.mahwafetch

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class UpMangaParserTest {
    private val parser = UpMangaParser()

    @Test fun chapterOrderUsesBigDecimalAndKeepsStableTiesAndMissingValues() {
        val html = """
            <h1 class="entry-title">Story Name</h1>
            <ul id="chapterlist">
              <li data-num="1.1"><a href="/c/tie-a">tie A</a></li>
              <li data-num="100000000000000000000000000000000000000"><a href="/c/huge">huge</a></li>
              <li data-num="1000000000000000000000000000000000000002"><a href="/c/huge-larger">huge larger</a></li>
              <li data-num="1000000000000000000000000000000000000001"><a href="/c/huge-smaller">huge smaller</a></li>
              <li data-num="not-a-number"><a href="/c/missing-a">missing A</a></li>
              <li><a href="/c/missing-attribute">missing attribute</a></li>
              <li data-num="1.02"><a href="/c/early">early</a></li>
              <li data-num="1.10"><a href="/c/tie-b">tie B</a></li>
              <li data-num=""><a href="/c/missing-b">missing B</a></li>
            </ul>
            <ul><li data-num="0"><a href="/c/outside">outside chapter list</a></li></ul>
        """.trimIndent()

        val chapters = parser.parseStory(html, "https://www.up-manga.com/story/")

        assertEquals(
            listOf("early", "tie A", "tie B", "huge", "huge smaller", "huge larger", "missing A", "missing attribute", "missing B"),
            chapters.map { it.title },
        )
        assertEquals("https://www.up-manga.com/c/early", chapters.first().url)
        assertEquals("Story Name", chapters.first().storyName)
    }

    @Test fun extractsOnlyOrderedReaderImagesAndResolvesRelativeUrls() {
        val html = """
            <img src="https://ad.invalid/ad.jpg">
            <script>ts_reader.run({"sources":[{"images":["/p/1.jpg","https://www.up-manga.com/p/2.jpg"]},{"images":["../p/3.jpg"]}],"meta":{"text":"brace } and escaped quote \\\"", "parens":"call(foo)"}});</script>
        """.trimIndent()

        assertEquals(
            listOf(
                "https://www.up-manga.com/p/1.jpg",
                "https://www.up-manga.com/p/2.jpg",
                "https://www.up-manga.com/p/3.jpg",
            ),
            parser.parseImages(html, "https://www.up-manga.com/chapter/page"),
        )
    }

    @Test fun malformedOrUnbalancedReaderPayloadFailsClearly() {
        assertThrows(ParseException::class.java) {
            parser.parseImages("<script>ts_reader.run({\"sources\":[);</script>", "https://www.up-manga.com/c")
        }
        assertThrows(ParseException::class.java) {
            parser.parseImages("<script>ts_reader.run({\"sources\":[</script>", "https://www.up-manga.com/c")
        }
        assertThrows(ParseException::class.java) {
            parser.parseImages("<script>ts_reader.run({\"sources\":[{\"images\":[\"/p.jpg\"]}]</script>", "https://www.up-manga.com/c")
        }
        assertThrows(ParseException::class.java) {
            parser.parseImages("<script>other.run({\"sources\":[]});</script>", "https://www.up-manga.com/c")
        }
        assertThrows(ParseException::class.java) {
            parser.parseImages("<script>ts_reader.run();</script>", "https://www.up-manga.com/c")
        }
        assertThrows(ParseException::class.java) {
            parser.parseImages("<script>ts_reader.run(\"not an object\");</script>", "https://www.up-manga.com/c")
        }
        assertThrows(ParseException::class.java) {
            parser.parseImages("<script>ts_reader.run({\"sources\":[]}, true);</script>", "https://www.up-manga.com/c")
        }
    }

    @Test fun extractedChapterAndImageUrlsAreValidatedAfterResolution() {
        assertThrows(PermanentBatchFailure::class.java) {
            parser.parseStory(
                "<ul id='chapterlist'><li data-num='1'><a href='//evil.example/chapter'>bad</a></li></ul>",
                "https://www.up-manga.com/story/",
            )
        }
        assertThrows(PermanentBatchFailure::class.java) {
            parser.parseImages(
                "<script>ts_reader.run({\"sources\":[{\"images\":[\"http://www.up-manga.com/p.jpg\"]}]});</script>",
                "https://www.up-manga.com/chapter/",
            )
        }
        assertThrows(PermanentBatchFailure::class.java) {
            parser.parseImages(
                "<script>ts_reader.run({\"sources\":[{\"images\":[\"//evil.example/p.jpg\"]}]});</script>",
                "https://www.up-manga.com/chapter/",
            )
        }
    }
}
