package com.joylada.mahwafetch

import java.math.BigDecimal
import org.json.JSONException
import org.json.JSONObject
import org.jsoup.Jsoup
import java.net.URI

data class UpMangaChapter(
    val title: String,
    val url: String,
    val number: BigDecimal?,
    val storyName: String? = null,
    val mangaDexChapterId: String? = null,
    val scanlationGroupCredits: List<String> = emptyList(),
)

/** Parses only the site's chapter list and reader payload. URLs pass through the shared policy. */
class UpMangaParser {
    fun parseStory(html: String, storyUrl: String): List<UpMangaChapter> {
        val source = MangaUrlPolicy.sourceForStory(storyUrl)
        require(source == MangaSource.UP_MANGA || source == MangaSource.GO_MANGA || source == MangaSource.GOD_DOUJIN) { "Madara story parser does not support this source." }
        val base = MangaUrlPolicy.validateDocument(source, storyUrl)
        val doc = Jsoup.parse(html, base.toString())
        val storyName = storyName(doc, base)
        val chapters = doc.select("#chapterlist li").mapIndexedNotNull { index, row ->
            val anchor = row.selectFirst("a[href]") ?: return@mapIndexedNotNull null
            val href = anchor.attr("href").trim()
            if (href.isEmpty()) return@mapIndexedNotNull null
            if (href.contains("{{") || href.contains("}}")) return@mapIndexedNotNull null
            val resolved = MangaUrlPolicy.resolveDocument(source, base, href).toString()
            val title = anchor.text().trim().ifEmpty { row.text().trim() }
            val number = row.attr("data-num").trim().toBigDecimalOrNull()
            IndexedChapter(index, UpMangaChapter(title, resolved, number, storyName))
        }
        if (chapters.isEmpty()) throw ParseException("No chapters found in #chapterlist")
        return chapters.sortedWith { left, right ->
            when {
                left.chapter.number != null && right.chapter.number != null ->
                    left.chapter.number.compareTo(right.chapter.number).takeIf { it != 0 }
                        ?: left.index.compareTo(right.index)
                left.chapter.number != null -> -1
                right.chapter.number != null -> 1
                else -> left.index.compareTo(right.index)
            }
        }.map { it.chapter }
    }

    fun parseImages(html: String, chapterUrl: String): List<String> {
        val source = MangaUrlPolicy.sourceForStory(chapterUrl)
        require(source == MangaSource.UP_MANGA || source == MangaSource.GO_MANGA || source == MangaSource.GOD_DOUJIN) { "Madara reader parser does not support this source." }
        val base = MangaUrlPolicy.validateDocument(source, chapterUrl)
        val doc = Jsoup.parse(html)
        val scriptHtml = doc.select("script").joinToString("\n") { it.data() }
        val payload = findReaderObject(scriptHtml)
        val readerPayload = payload ?: throw ParseException("Reader payload ts_reader.run was not found")
        val reader = try {
            JSONObject(readerPayload)
        } catch (e: JSONException) {
            throw ParseException("Reader payload is malformed JSON", e)
        }
        val sources = reader.optJSONArray("sources")
            ?: throw ParseException("Reader payload has no sources")
        val images = buildList {
            for (sourceIndex in 0 until sources.length()) {
                val readerSource = sources.optJSONObject(sourceIndex)
                    ?: throw ParseException("Reader source entry is malformed")
                val sourceImages = readerSource.optJSONArray("images")
                    ?: throw ParseException("Reader source image list is malformed")
                for (imageIndex in 0 until sourceImages.length()) {
                    val image = (sourceImages.opt(imageIndex) as? String)?.trim()
                        ?: throw ParseException("Reader image entry is malformed")
                    if (image.isEmpty()) throw ParseException("Reader image URL is blank")
                    add(MangaUrlPolicy.resolveImage(source, base, image).toString())
                }
            }
        }
        if (images.isEmpty()) throw ParseException("Reader payload has no image URLs")
        return images
    }

    private fun findReaderObject(html: String): String? {
        val marker = "ts_reader.run"
        val markerAt = html.indexOf(marker)
        if (markerAt < 0) return null
        var open = markerAt + marker.length
        while (open < html.length && html[open].isWhitespace()) open++
        if (open == html.length || html[open++] != '(') {
            throw ParseException("Reader payload call is malformed")
        }
        while (open < html.length && html[open].isWhitespace()) open++
        if (open == html.length || html[open] != '{') {
            throw ParseException("Reader payload object is missing")
        }
        val objectStart = open
        var depth = 0
        var quoted = false
        var escaped = false
        for (i in open until html.length) {
            val char = html[i]
            if (quoted) {
                when {
                    escaped -> escaped = false
                    char == '\\' -> escaped = true
                    char == '"' -> quoted = false
                }
                continue
            }
            when (char) {
                '"' -> quoted = true
                '{' -> depth++
                '}' -> if (--depth == 0) {
                    var close = i + 1
                    while (close < html.length && html[close].isWhitespace()) close++
                    if (close == html.length || html[close] != ')') {
                        throw ParseException("Reader payload call is missing its closing parenthesis")
                    }
                    return html.substring(objectStart, i + 1)
                }
            }
        }
        throw ParseException("Reader payload has unbalanced braces")
    }

    private fun storyName(doc: org.jsoup.nodes.Document, storyUrl: java.net.URI): String {
        val title = sequenceOf(
            doc.selectFirst("h1.entry-title")?.text(),
            doc.selectFirst("meta[property=og:title]")?.attr("content"),
            doc.selectFirst("h1")?.text(),
            doc.title(),
        ).firstNotNullOfOrNull { it?.trim()?.takeIf(String::isNotEmpty) }
            ?.replace(SITE_TITLE_SUFFIX, "")
            ?.trim()
        return title?.takeIf(String::isNotEmpty) ?: ChapterFileNames.storyNameFromUrl(storyUrl.toString())
    }

    private data class IndexedChapter(val index: Int, val chapter: UpMangaChapter)

    private companion object {
        val SITE_TITLE_SUFFIX = Regex("\\s*(?:\\||[-–—])\\s*(?:up[- ]?manga|go[- ]?manga|god[- ]?doujin)(?:\\.com)?\\s*$", RegexOption.IGNORE_CASE)
    }
}

class ParseException(message: String, cause: Throwable? = null) : Exception(message, cause)
