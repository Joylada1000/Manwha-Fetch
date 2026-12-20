package com.joylada.mahwafetch

import java.net.URI
import java.net.URISyntaxException
import java.util.Locale

internal enum class MangaSource(val displayName: String, private val hosts: Set<String>) {
    UP_MANGA("Up-Manga", setOf("up-manga.com")),
    GO_MANGA("Go-Manga", setOf("go-manga.com")),
    GOD_DOUJIN("God-Doujin", setOf("god-doujin.com")),
    WHYTOON("WhyToon", setOf("whytoon.com")),
    MANGADEX("MangaDex", setOf("mangadex.org")),
    COMIX("Comix", setOf("comix.to"));

    fun acceptsDocumentHost(host: String): Boolean = hosts.any { host == it || host.endsWith(".$it") }
}

/** URL allowlist scoped by source and purpose; extracted URLs and redirects never widen source trust. */
internal object MangaUrlPolicy {
    fun sourceForStory(value: String): MangaSource = sourceForDocument(validateCommon(value))

    fun sourceForDocument(uri: URI): MangaSource {
        val host = uri.host.orEmpty().lowercase(Locale.ROOT)
        return MangaSource.entries.firstOrNull { it.acceptsDocumentHost(host) }
            ?: throw PermanentBatchFailure("Story host is not a supported manga source.")
    }

    fun sourceForDocumentOrNull(value: String): MangaSource? = try {
        sourceForDocument(validateCommon(value))
    } catch (_: PermanentBatchFailure) {
        null
    }

    fun validateDocument(source: MangaSource, value: String): URI {
        val uri = validateCommon(value)
        ensure(source.acceptsDocumentHost(uri.host.lowercase(Locale.ROOT)), "${source.displayName} redirected outside its allowed document hosts.")
        return uri
    }

    fun validateAnyDocument(value: String): URI {
        val uri = validateCommon(value)
        ensure(MangaSource.entries.any { it.acceptsDocumentHost(uri.host.lowercase(Locale.ROOT)) }, "Story host is not a supported manga source.")
        return uri
    }

    fun validateImage(source: MangaSource, value: String): URI {
        val uri = validateCommon(value)
        val host = uri.host.lowercase(Locale.ROOT)
        val accepted = when (source) {
            MangaSource.UP_MANGA -> source.acceptsDocumentHost(host)
            MangaSource.GO_MANGA -> source.acceptsDocumentHost(host)
            MangaSource.GOD_DOUJIN -> host == "server1.webtoon168.com"
            MangaSource.WHYTOON -> host == "gd.whytoon.com"
            MangaSource.MANGADEX -> false
            MangaSource.COMIX -> false
        }
        ensure(accepted, "Image host is not allowed for ${source.displayName}.")
        return uri
    }

    fun validateAnyImage(value: String): URI {
        val uri = validateCommon(value)
        val host = uri.host.lowercase(Locale.ROOT)
        ensure(MangaSource.UP_MANGA.acceptsDocumentHost(host) ||
            MangaSource.GO_MANGA.acceptsDocumentHost(host) || host == "gd.whytoon.com",
            "Image host is not allowed for a supported source.")
        return uri
    }

    fun resolveDocument(source: MangaSource, base: URI, reference: String): URI =
        validateDocument(source, base.resolve(parse(reference)).toString())

    fun resolveImage(source: MangaSource, base: URI, reference: String): URI =
        validateImage(source, base.resolve(parse(reference)).toString())

    fun redirectDocument(source: MangaSource, current: URI, location: String): URI =
        resolveDocument(source, current, location)

    fun redirectImage(source: MangaSource, current: URI, location: String): URI =
        resolveImage(source, current, location)

    private fun validateCommon(value: String): URI = validateCommon(parse(value))

    private fun validateCommon(uri: URI): URI {
        val host = uri.host?.lowercase(Locale.ROOT)
            ?: throw PermanentBatchFailure("URL must have a valid host.")
        ensure(uri.isAbsolute && !uri.isOpaque, "URL must be absolute.")
        ensure(uri.scheme.equals("https", ignoreCase = true), "Only HTTPS URLs are allowed.")
        ensure(uri.rawUserInfo == null, "URL credentials are not allowed.")
        ensure(uri.port == -1 || uri.port == 443, "Only the default HTTPS port is allowed.")
        return uri.normalize().also { ensure(host.isNotBlank(), "URL must have a valid host.") }
    }

    private fun ensure(condition: Boolean, message: String) {
        if (!condition) throw PermanentBatchFailure(message)
    }

    private fun parse(value: String): URI = try {
        URI(value)
    } catch (failure: URISyntaxException) {
        throw PermanentBatchFailure("Invalid manga URL.")
    }
}
