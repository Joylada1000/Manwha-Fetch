package com.joylada.mahwafetch

import java.io.IOException
import kotlinx.coroutines.CancellationException

/** Owns the one manifest refresh and guarantees each transfer generation is complete and isolated. */
internal class MangaDexChapterResolver(
    private val pageTransfer: PageTransfer = PageTransfer(),
    private val atHome: MangaDexAtHomeClient = MangaDexAtHomeClient(),
    private val reporter: MangaDexImageReporter = MangaDexImageReporter(),
) {
    suspend fun download(
        chapterId: String,
        parentDirectory: java.io.File,
        cancellation: BatchCancellation,
        retryAfterGate: PageTransfer.RetryAfterGate,
        onPageComplete: suspend (completedPages: Int, totalPages: Int) -> Unit,
    ): TransferredChapterPages {
        val first = atHome.fetch(chapterId, cancellation)
        return try {
            transfer(first, parentDirectory, cancellation, retryAfterGate, onPageComplete, refreshAllowed = true)
        } catch (refresh: MangaDexManifestRefreshRequired) {
            checkActive(cancellation)
            val refreshed = atHome.fetch(chapterId, cancellation)
            onPageComplete(0, refreshed.filenames.size)
            try {
                transfer(refreshed, parentDirectory, cancellation, retryAfterGate, onPageComplete, refreshAllowed = false)
            } catch (secondRefresh: MangaDexManifestRefreshRequired) {
                if (cancellation.cancelled) throw CancellationException("MangaDex chapter download cancelled", secondRefresh)
                throw PermanentBatchFailure("MangaDex node refused chapter after manifest refresh.").also { it.initCause(secondRefresh) }
            }
        }
    }

    private suspend fun transfer(
        manifest: MangaDexImageManifest,
        parentDirectory: java.io.File,
        cancellation: BatchCancellation,
        retryAfterGate: PageTransfer.RetryAfterGate,
        onPageComplete: suspend (completedPages: Int, totalPages: Int) -> Unit,
        refreshAllowed: Boolean,
    ): TransferredChapterPages {
        if (manifest.isExpired()) throw MangaDexManifestRefreshRequired("MangaDex image manifest expired before transfer.")
        return pageTransfer.downloadChapter(
            imageUrls = manifest.imageUrls,
            parentDirectory = parentDirectory,
            cancellation = cancellation,
            retryAfterGate = retryAfterGate,
            onPageComplete = onPageComplete,
            sourceUrl = "https://mangadex.org/chapter/${manifest.chapterId}",
            urlValidator = manifest.scope::validatePageUrl,
            onAttempt = { attempt -> reporter.report(manifest.baseUrl, attempt, cancellation) },
            refreshNodeOnFailure = refreshAllowed,
        )
    }

    private fun checkActive(cancellation: BatchCancellation) {
        if (cancellation.cancelled || Thread.currentThread().isInterrupted) throw CancellationException("MangaDex chapter download cancelled")
    }
}
