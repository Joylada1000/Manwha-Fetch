package com.joylada.mahwafetch

import java.math.BigDecimal
import java.net.URI
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/** Parses complete story/reader payloads embedded in WhyToon's Next.js Flight stream. */
internal class WhyToonParser {
    fun parseStory(html: String, storyUrl: String): List<UpMangaChapter> {
        val base = MangaUrlPolicy.validateDocument(MangaSource.WHYTOON, storyUrl)
        val slug = storySlug(base) ?: throw ParseException("WhyToon story URL has no story slug")
        val stream = flightText(html)
        val owner = jsonObjects(stream).firstOrNull { it.optString("contentSlug") == slug }
            ?: throw ParseException("WhyToon complete episode list was not found")
        val episodes = owner.optJSONArray("episodes")
            ?: throw ParseException("WhyToon episode list is incomplete")
        val found = ArrayList<Pair<Int, UpMangaChapter>>(episodes.length())
        for (index in 0 until episodes.length()) {
            val episode = episodes.optJSONObject(index) ?: throw ParseException("WhyToon episode entry is malformed")
            val numberText = episode.opt("no")?.toString()?.trim().orEmpty()
            val number = numberText.toBigDecimalOrNull() ?: throw ParseException("WhyToon episode number is invalid")
            val numberPath = number.stripTrailingZeros().toPlainString()
            val url = MangaUrlPolicy.resolveDocument(MangaSource.WHYTOON, base, "/content/$slug/$numberPath").toString()
            val title = episode.optString("name").trim().ifEmpty { "Episode $numberPath" }
            found += index to UpMangaChapter(title, url, number, owner.optString("title").ifBlank { slug })
        }
        val result = found.distinctBy { it.second.url }.sortedWith { left, right ->
            left.second.number!!.compareTo(right.second.number!!).takeIf { it != 0 } ?: left.first.compareTo(right.first)
        }.map { it.second }
        if (result.isEmpty()) throw ParseException("WhyToon complete episode list is empty")
        return result
    }

    fun parseImages(html: String, chapterUrl: String): List<String> {
        val chapter = MangaUrlPolicy.validateDocument(MangaSource.WHYTOON, chapterUrl)
        val parts = chapter.path.trim('/').split('/')
        if (parts.size != 3 || parts[0] != "content") throw ParseException("WhyToon chapter URL is invalid")
        val slug = parts[1]
        val requestedNumber = parts[2].toBigDecimalOrNull() ?: throw ParseException("WhyToon chapter number is invalid")
        val owner = jsonObjects(flightText(html)).firstOrNull {
            it.optString("slug") == slug &&
                it.opt("no")?.toString()?.toBigDecimalOrNull()?.compareTo(requestedNumber) == 0 &&
                it.optJSONObject("data") != null
        } ?: throw ParseException("WhyToon reader data does not match requested episode")
        val data = owner.optJSONObject("data") ?: throw ParseException("WhyToon reader data is incomplete")
        val sourceImages = data.optJSONArray("images") ?: throw ParseException("WhyToon reader image list is missing")
        val cdn = URI("https://gd.whytoon.com/")
        val result = ArrayList<String>(sourceImages.length())
        for (index in 0 until sourceImages.length()) {
            val path = sourceImages.opt(index) as? String
                ?: throw ParseException("WhyToon reader image entry is malformed")
            val isAbsolute = try { URI(path).isAbsolute } catch (failure: Exception) {
                throw ParseException("WhyToon reader image path is malformed", failure)
            }
            if (path.isBlank() || path.startsWith("//") || isAbsolute) {
                throw ParseException("WhyToon reader image path is invalid")
            }
            result += MangaUrlPolicy.resolveImage(MangaSource.WHYTOON, cdn, path).toString()
        }
        if (result.isEmpty()) throw ParseException("WhyToon reader has no page images")
        return result
    }

    private fun flightText(html: String): String {
        val output = StringBuilder()
        var cursor = 0
        var found = false
        while (true) {
            val marker = html.indexOf("self.__next_f.push(", cursor)
            if (marker < 0) break
            val open = html.indexOf('(', marker) + 1
            val end = matchingCallEnd(html, open)
            val call = html.substring(open, end).trim()
            try {
                val array = JSONArray(call)
                for (index in 0 until array.length()) {
                    val value = array.opt(index)
                    if (value is String) output.append(value).append('\n')
                }
            } catch (failure: JSONException) {
                throw ParseException("WhyToon episode stream is malformed", failure)
            }
            found = true
            cursor = end + 1
        }
        if (!found) throw ParseException("WhyToon episode stream was not found")
        return output.toString()
    }

    private fun matchingCallEnd(value: String, start: Int): Int {
        var depth = 0
        var quoted = false
        var escaped = false
        for (index in start until value.length) {
            val char = value[index]
            if (quoted) {
                when { escaped -> escaped = false; char == '\\' -> escaped = true; char == '"' -> quoted = false }
            } else when (char) {
                '"' -> quoted = true
                '(' -> depth++
                ')' -> if (depth-- == 0) return index
            }
        }
        throw ParseException("WhyToon episode stream call is incomplete")
    }

    private fun jsonObjects(text: String): Sequence<JSONObject> = sequence {
        var start = -1
        var depth = 0
        var quoted = false
        var escaped = false
        for (index in text.indices) {
            val char = text[index]
            if (quoted) {
                when { escaped -> escaped = false; char == '\\' -> escaped = true; char == '"' -> quoted = false }
                continue
            }
            when (char) {
                '"' -> quoted = true
                '{' -> { if (depth == 0) start = index; depth++ }
                '}' -> if (depth > 0 && --depth == 0) {
                    val candidate = text.substring(start, index + 1)
                    val parsed = runCatching { JSONObject(candidate) }.getOrNull()
                    if (parsed != null) yieldAll(nestedObjects(parsed))
                }
            }
        }
    }

    private fun nestedObjects(root: JSONObject): Sequence<JSONObject> = sequence {
        yield(root)
        val keys = root.keys()
        while (keys.hasNext()) {
            when (val value = root.opt(keys.next())) {
                is JSONObject -> yieldAll(nestedObjects(value))
                is JSONArray -> for (index in 0 until value.length()) {
                    val child = value.optJSONObject(index)
                    if (child != null) yieldAll(nestedObjects(child))
                }
            }
        }
    }

    private fun storySlug(uri: URI): String? = uri.path.trim('/').split('/').takeIf {
        it.size == 2 && it[0] == "content"
    }?.get(1)
}
