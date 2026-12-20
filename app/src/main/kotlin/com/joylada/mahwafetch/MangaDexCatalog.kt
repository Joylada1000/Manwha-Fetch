package com.joylada.mahwafetch

import org.json.JSONException
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.math.BigDecimal
import java.net.HttpURLConnection
import java.net.URL
import java.nio.charset.StandardCharsets
import java.time.Instant
import java.util.UUID

internal data class MangaDexRelease(
    val id: String,
    val title: String,
    val chapter: BigDecimal?,
    val groups: List<String>,
    val readableAt: String?,
    val updatedAt: String?,
)

internal data class MangaDexCatalogResult(val title: String, val releases: List<MangaDexRelease>)

internal class MangaDexCatalogException(message: String, cause: Throwable? = null) : IOException(message, cause)

/** Public English-only catalog. Transport is pinned to api.mangadex.org and never follows redirects. */
internal class MangaDexCatalog(
    private val openConnection: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
    private val now: () -> Instant = Instant::now,
) {
    fun fetch(
        storyUrl: String,
        checkActive: () -> Unit = {},
        onConnection: (HttpURLConnection?) -> Unit = {},
    ): MangaDexCatalogResult {
        val mangaId = parseMangaId(storyUrl)
        val metadata = getJson("/manga/$mangaId", checkActive, onConnection)
        if (metadata.optString("result") != "ok" || metadata.optJSONObject("data") == null) {
            throw MangaDexCatalogException("MangaDex returned invalid manga metadata.")
        }
        val manga = metadata.optJSONObject("data") ?: throw MangaDexCatalogException("MangaDex manga was not found.")
        val attributes = manga.optJSONObject("attributes") ?: throw MangaDexCatalogException("MangaDex manga metadata is incomplete.")
        val titleMap = attributes.optJSONObject("title") ?: JSONObject()
        val title = titleMap.optString("en").takeIf(String::isNotBlank)
            ?: titleMap.keys().asSequence().mapNotNull { titleMap.optString(it).takeIf(String::isNotBlank) }.firstOrNull()
            ?: throw MangaDexCatalogException("MangaDex manga has no title.")

        val releases = mutableListOf<MangaDexRelease>()
        var offset = 0
        while (true) {
            checkActive()
            val page = getJson(feedPath(mangaId, offset), checkActive, onConnection)
            val data = page.optJSONArray("data") ?: throw MangaDexCatalogException("MangaDex chapter feed is malformed.")
            for (i in 0 until data.length()) parseRelease(data.optJSONObject(i))?.let(releases::add)
            val total = page.optInt("total", offset + data.length())
            offset += data.length()
            if (data.length() == 0 || offset >= total) break
        }
        return MangaDexCatalogResult(title, selectLatest(releases))
    }

    private fun getJson(path: String, checkActive: () -> Unit, onConnection: (HttpURLConnection?) -> Unit): JSONObject {
        MangaDexSharedRateLimits.awaitApi(checkActive)
        val connection = openConnection(URL("https://api.mangadex.org$path"))
        try {
            onConnection(connection)
            connection.instanceFollowRedirects = false
            connection.connectTimeout = TIMEOUT_MS
            connection.readTimeout = TIMEOUT_MS
            connection.requestMethod = "GET"
            connection.setRequestProperty("Accept", "application/json")
            connection.setRequestProperty("User-Agent", USER_AGENT)
            checkActive()
            val status = connection.responseCode
            if (status !in 200..299) throw MangaDexCatalogException("MangaDex API request failed (HTTP $status).")
            if (connection.contentLengthLong > MAX_RESPONSE_BYTES) throw MangaDexCatalogException("MangaDex response exceeded size limit.")
            val bytes = connection.inputStream.use { input ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(8192)
                while (true) {
                    checkActive()
                    val count = input.read(buffer)
                    if (count < 0) break
                    if (output.size() + count > MAX_RESPONSE_BYTES) throw MangaDexCatalogException("MangaDex response exceeded size limit.")
                    output.write(buffer, 0, count)
                }
                output.toByteArray()
            }
            return try { JSONObject(String(bytes, StandardCharsets.UTF_8)) }
            catch (failure: JSONException) { throw MangaDexCatalogException("MangaDex returned malformed JSON.", failure) }
        } finally {
            onConnection(null)
            connection.disconnect()
        }
    }

    private fun parseRelease(item: JSONObject?): MangaDexRelease? {
        if (item == null || item.optString("result") == "error") return null
        val id = item.optString("id").takeIf { runCatching { UUID.fromString(it) }.isSuccess } ?: return null
        val attributes = item.optJSONObject("attributes") ?: return null
        if (attributes.optInt("pages", 0) <= 0 || attributes.optBoolean("isUnavailable", false) ||
            (!attributes.isNull("externalUrl") && attributes.optString("externalUrl").isNotBlank())) return null
        if (attributes.isFuture("publishAt") || attributes.isFuture("readableAt")) return null
        val language = attributes.optString("translatedLanguage")
        if (language != "en") return null
        val rawChapter = attributes.optString("chapter").takeIf { it.isNotBlank() && it != "null" }
        val number = rawChapter?.let { runCatching { BigDecimal(it) }.getOrNull() }
        val relationships = item.optJSONArray("relationships")
        val groups = buildList {
            if (relationships != null) for (index in 0 until relationships.length()) {
                val relation = relationships.optJSONObject(index) ?: continue
                if (relation.optString("type") == "scanlation_group") {
                    val group = relation.optJSONObject("attributes")?.optString("name")
                        ?.takeIf(String::isNotBlank) ?: relation.optString("id").takeIf(String::isNotBlank)
                    if (group != null) add(group)
                }
            }
        }.distinct()
        val title = attributes.optString("title").takeIf(String::isNotBlank)
            ?: rawChapter?.let { "Chapter $it" } ?: "Special chapter"
        return MangaDexRelease(id, title, number, groups, attributes.optString("readableAt").takeIf(String::isNotBlank),
            attributes.optString("updatedAt").takeIf(String::isNotBlank))
    }

    private fun selectLatest(releases: List<MangaDexRelease>): List<MangaDexRelease> {
        val numeric = releases.filter { it.chapter != null }.groupBy { it.chapter!!.stripTrailingZeros() }
            .values.map { sameChapter -> sameChapter.maxWithOrNull(
                compareBy<MangaDexRelease>({ it.readableAt.toInstantOrMin() }, { it.updatedAt.toInstantOrMin() }, { it.id })
            )!! }
        val special = releases.filter { it.chapter == null }.distinctBy { it.id }
        return (numeric + special).sortedWith(compareBy<MangaDexRelease>({ it.chapter == null }, { it.chapter }, { it.id }))
    }

    private fun feedPath(id: String, offset: Int): String = buildString {
        append("/manga/").append(id).append("/feed?limit=").append(PAGE_LIMIT)
        append("&offset=").append(offset)
        append("&translatedLanguage%5B%5D=en")
        append("&includes%5B%5D=scanlation_group")
        append("&contentRating%5B%5D=safe&contentRating%5B%5D=suggestive&contentRating%5B%5D=erotica")
        append("&includeEmptyPages=0&includeExternalUrl=0&includeFutureUpdates=0")
        append("&includeFuturePublishAt=0&includeUnavailable=0")
        append("&order%5Bchapter%5D=desc")
    }

    private fun parseMangaId(value: String): String {
        val url = runCatching { java.net.URI(value) }.getOrNull()
            ?: throw MangaDexCatalogException("Enter a valid MangaDex title URL.")
        if (!url.scheme.equals("https", true) || url.host?.lowercase() !in setOf("mangadex.org", "www.mangadex.org") ||
            url.rawUserInfo != null || (url.port != -1 && url.port != 443)) {
            throw MangaDexCatalogException("Story must use a MangaDex HTTPS title URL.")
        }
        val match = Regex("^/title/([0-9a-fA-F-]{36})(?:/.*)?$").matchEntire(url.path)
            ?: throw MangaDexCatalogException("Story must use a MangaDex title URL.")
        return runCatching { UUID.fromString(match.groupValues[1]).toString() }
            .getOrElse { throw MangaDexCatalogException("MangaDex title ID is invalid.", it) }
    }

    private fun JSONObject.isFuture(field: String): Boolean {
        val value = optString(field).takeIf { it.isNotBlank() && it != "null" } ?: return false
        val instant = runCatching { Instant.parse(value) }.getOrNull() ?: return true
        return instant.isAfter(now())
    }

    private fun String?.toInstantOrMin(): Instant = this?.let { runCatching { Instant.parse(it) }.getOrNull() } ?: Instant.MIN

    private companion object {
        const val PAGE_LIMIT = 100
        const val MAX_RESPONSE_BYTES = 2 * 1024 * 1024
        const val TIMEOUT_MS = 15_000
        const val USER_AGENT = "CodexFetch/0.1.7 (Android)"
    }
}
