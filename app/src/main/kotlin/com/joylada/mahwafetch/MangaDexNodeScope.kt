package com.joylada.mahwafetch

import java.io.IOException
import java.net.URI
import java.net.URISyntaxException
import java.util.Locale

/** Restricts one MangaDex chapter to its API-provided node and `data/{hash}` path. */
internal class MangaDexNodeScope private constructor(
    private val base: URI,
    private val chapterHash: String,
) {
    private val origin = Origin(base.scheme.lowercase(Locale.ROOT), base.host.lowercase(Locale.ROOT), base.port)
    private val pagePrefix = base.rawPath.trimEnd('/') + "/data/$chapterHash/"

    fun pageUrl(filename: String): String {
        requireSafeSegment(filename, "page filename")
        return validatePageUrl("${base.toString().trimEnd('/')}/data/$chapterHash/$filename").toString()
    }

    fun validatePageUrl(value: String): URI {
        val uri = parse(value)
        require(uri.isAbsolute && uri.scheme.equals("https", true) && uri.rawUserInfo == null) {
            "MangaDex node URL must use HTTPS without credentials."
        }
        require(uri.rawQuery == null && uri.rawFragment == null) { "MangaDex node URL cannot have query or fragment." }
        require(uri.host != null && origin == Origin(uri.scheme.lowercase(Locale.ROOT), uri.host.lowercase(Locale.ROOT), uri.port)) {
            "MangaDex page URL changed node origin."
        }
        require(uri.rawPath.startsWith(pagePrefix)) { "MangaDex page URL escaped chapter data scope." }
        val filename = uri.rawPath.removePrefix(pagePrefix)
        requireSafeSegment(filename, "page filename")
        return uri
    }

    companion object {
        fun fromApi(baseUrl: String, hash: String): MangaDexNodeScope {
            requireSafeSegment(hash, "chapter hash")
            val uri = parse(baseUrl)
            val host = uri.host?.lowercase(Locale.ROOT).orEmpty()
            require(uri.isAbsolute && uri.scheme.equals("https", true) && uri.rawUserInfo == null) {
                "MangaDex node must use HTTPS without credentials."
            }
            require(uri.rawQuery == null && uri.rawFragment == null) { "MangaDex node URL cannot have query or fragment." }
            require(host == "mangadex.network" || host.endsWith(".mangadex.network") ||
                host == "mangadex.org" || host.endsWith(".mangadex.org")) { "MangaDex node host is not allowed." }
            require(uri.port == -1 || uri.port in 1..65535) { "MangaDex node port is invalid." }
            require(uri.rawPath.split('/').none { it == "." || it == ".." }) {
                "MangaDex node path contains traversal."
            }
            requireNoEncodedSeparators(uri.rawPath)
            require(!Regex("%2e", RegexOption.IGNORE_CASE).containsMatchIn(uri.rawPath)) {
                "MangaDex node path contains encoded traversal."
            }
            val normalized = uri.normalize()
            return MangaDexNodeScope(normalized, hash)
        }

        internal fun redirect(current: URI, location: String, validate: (String) -> URI): URI =
            validate(current.resolve(location).toString())

        private fun parse(value: String): URI = try {
            URI(value)
        } catch (failure: URISyntaxException) {
            throw IllegalArgumentException("Invalid MangaDex node URL.", failure)
        }

        private fun requireSafeSegment(value: String, name: String) {
            require(value.isNotEmpty() && value != "." && value != ".." &&
                value.matches(Regex("[A-Za-z0-9._-]+"))) { "Unsafe MangaDex $name." }
        }

        private fun requireNoEncodedSeparators(path: String) {
            require(!Regex("%(2f|5c)", RegexOption.IGNORE_CASE).containsMatchIn(path)) {
                "MangaDex node path contains encoded separator."
            }
        }
    }

    private data class Origin(val scheme: String, val host: String, val port: Int)
}

internal class MangaDexManifestRefreshRequired(message: String, cause: Throwable? = null) : IOException(message, cause)
