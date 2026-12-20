package com.joylada.mahwafetch

import java.net.URI
import java.util.Locale

internal object ChapterFileNames {
    fun candidate(
        sequence: Int,
        storyName: String,
        format: ChapterOutputFormat,
        chapterNumber: String? = null,
        mangaDexCredits: List<String> = emptyList(),
    ): String {
        require(sequence > 0) { "Chapter sequence must be positive." }
        val cleaned = storyName
            .map { if (it.isISOControl() || it in INVALID_FILENAME_CHARS) ' ' else it }
            .joinToString("")
            .replace(WHITESPACE, " ")
            .trim(' ', '.')
            .ifEmpty { "chapter" }
        val credits = mangaDexCredits.asSequence()
            .map(::sanitize)
            .filter(String::isNotBlank)
            .distinct()
            .joinToString(" + ")
        val label = if (credits.isEmpty()) {
            truncate(cleaned, MAX_LABEL_CODE_POINTS)
        } else {
            val credit = truncate(credits, MAX_CREDIT_CODE_POINTS)
            val prefix = "MangaDex - $credit - "
            prefix + truncate(cleaned, (MAX_LABEL_CODE_POINTS - prefix.codePointCount(0, prefix.length)).coerceAtLeast(8))
        }
        val number = chapterNumber?.toBigDecimalOrNull()
            ?.takeIf { it.signum() >= 0 }
            ?.stripTrailingZeros()
            ?.toPlainString()
            ?: sequence.toString().padStart(3, '0')
        return "$number, $label.${format.name.lowercase(Locale.ROOT)}"
    }

    fun storyNameFromUrl(url: String): String = runCatching {
        URI(url).path.trimEnd('/').substringAfterLast('/').replace(STORY_SLUG_SEPARATOR, " ")
    }.getOrNull()?.takeIf(String::isNotBlank) ?: "story"

    private fun sanitize(value: String): String = value
        .map { if (it.isISOControl() || it in INVALID_FILENAME_CHARS) ' ' else it }
        .joinToString("")
        .replace(WHITESPACE, " ")
        .trim(' ', '.')

    private fun truncate(value: String, maxCodePoints: Int): String {
        val points = value.codePoints().limit(maxCodePoints.toLong()).toArray()
        return String(points, 0, points.size).ifEmpty { "chapter" }
    }

    fun withCollisionSuffix(name: String, existingNames: Iterable<String>): String {
        val existing = existingNames.mapTo(hashSetOf()) { it.lowercase(Locale.ROOT) }
        if (name.lowercase(Locale.ROOT) !in existing) return name
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val extension = if (dot > 0) name.substring(dot) else ""
        var suffix = 2
        while ("$stem ($suffix)$extension".lowercase(Locale.ROOT) in existing) suffix++
        return "$stem ($suffix)$extension"
    }

    private const val MAX_LABEL_CODE_POINTS = 80
    private const val MAX_CREDIT_CODE_POINTS = 36
    private const val INVALID_FILENAME_CHARS = "/\\:*?\"<>|"
    private val WHITESPACE = Regex("\\s+")
    private val STORY_SLUG_SEPARATOR = Regex("[-_]+")
}
