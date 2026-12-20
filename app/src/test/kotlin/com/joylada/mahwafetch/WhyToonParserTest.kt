package com.joylada.mahwafetch

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class WhyToonParserTest {
    private val parser = WhyToonParser()

    @Test fun parsesAllOwnedEpisodesBeyondVisibleListAndSortsNumerically() {
        val episodes = JSONArray()
        for (number in 44 downTo 1) episodes.put(JSONObject().put("no", number).put("name", "Episode $number"))
        val story = JSONObject().put("contentSlug", "mia-is-back").put("title", "Mia Is Back").put("episodes", episodes)
        val foreign = JSONObject().put("contentSlug", "recommended-story").put("episodes", JSONArray().put(JSONObject().put("no", 99)))
        val html = flight("visible DOM has only 24 episodes", story.toString(), foreign.toString())
        val chapters = parser.parseStory(html, "https://whytoon.com/content/mia-is-back")
        assertEquals(44, chapters.size)
        assertEquals("https://whytoon.com/content/mia-is-back/1", chapters.first().url)
        assertEquals("https://whytoon.com/content/mia-is-back/44", chapters.last().url)
    }

    @Test fun parsesReaderImagesAgainstFixedCdnInSourceOrder() {
        val images = JSONArray()
        for (number in 1..25) images.put("content/mia-is-back/1/$number.webp")
        val reader = JSONObject().put("slug", "mia-is-back").put("no", 1)
            .put("data", JSONObject().put("images", images))
        val pages = parser.parseImages(flight(reader.toString()), "https://whytoon.com/content/mia-is-back/1")
        assertEquals(25, pages.size)
        assertEquals("https://gd.whytoon.com/content/mia-is-back/1/1.webp", pages.first())
        assertEquals("https://gd.whytoon.com/content/mia-is-back/1/25.webp", pages.last())
    }

    @Test fun rejectsMissingOwnerMalformedOwnedImagesAndMismatchedEpisode() {
        assertThrows(ParseException::class.java) {
            parser.parseStory(flight(JSONObject().put("contentSlug", "other").put("episodes", JSONArray().put(JSONObject().put("no", 1))).toString()),
                "https://whytoon.com/content/mia-is-back")
        }
        assertThrows(ParseException::class.java) {
            parser.parseImages(flight(JSONObject().put("slug", "mia-is-back").put("no", 2)
                .put("data", JSONObject().put("images", JSONArray().put("/p.webp"))).toString()),
                "https://whytoon.com/content/mia-is-back/1")
        }
        assertThrows(ParseException::class.java) {
            parser.parseImages(flight(JSONObject().put("slug", "mia-is-back").put("no", 1)
                .put("data", JSONObject().put("images", JSONArray().put("https://evil.example/p.webp"))).toString()),
                "https://whytoon.com/content/mia-is-back/1")
        }
    }

    private fun flight(vararg values: String): String = values.joinToString("\n") { value ->
        "self.__next_f.push(${JSONArray().put(1).put(value)})"
    }
}
