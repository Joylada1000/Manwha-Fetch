package com.joylada.mahwafetch

enum class ChapterOutputFormat(val label: String) {
    CBZ("CBZ"),
    PDF("PDF"),
}

internal data class DownloaderFormState(
    val storyUrl: String = "",
    val chapters: List<UpMangaChapter> = emptyList(),
    val selectedChapterIndexes: Set<Int> = emptySet(),
    val format: ChapterOutputFormat? = null,
    val chapterConcurrencyText: String = "2",
    val isLoading: Boolean = false,
    val chaptersLoaded: Boolean = false,
    val emptyChaptersMessage: String? = null,
    val status: String? = null,
    val error: String? = null,
) {
    val chapterConcurrency: Int? get() = chapterConcurrencyText.toIntOrNull()?.takeIf { it in 1..4 }
    val chapterConcurrencyError: String? get() = when {
        chapterConcurrencyText.isBlank() -> "Enter a number from 1 to 4."
        chapterConcurrency == null -> "Enter a number from 1 to 4."
        else -> null
    }

    fun canStart(hasDestination: Boolean): Boolean =
        !isLoading && chapters.isNotEmpty() && selectedChapterIndexes.isNotEmpty() && format != null &&
            chapterConcurrency != null && hasDestination

    fun requestChapterLoad(onLoad: (String) -> Unit) {
        if (storyUrl.isNotBlank()) onLoad(storyUrl.trim())
    }

    fun updateStoryUrl(value: String): DownloaderFormState = if (value == storyUrl) this else copy(
        storyUrl = value,
        chapters = emptyList(),
        selectedChapterIndexes = emptySet(),
        isLoading = false,
        chaptersLoaded = false,
        emptyChaptersMessage = null,
        status = null,
        error = null,
    )

    fun toggleChapter(index: Int): DownloaderFormState {
        if (index !in chapters.indices) return this
        val updated = selectedChapterIndexes.toMutableSet()
        if (!updated.add(index)) updated.remove(index)
        return copy(selectedChapterIndexes = updated, status = null)
    }

    fun toggleAll(): DownloaderFormState = copy(
        selectedChapterIndexes = if (selectedChapterIndexes.size == chapters.size) {
            emptySet()
        } else {
            chapters.indices.toSet()
        },
        status = null,
    )
}
