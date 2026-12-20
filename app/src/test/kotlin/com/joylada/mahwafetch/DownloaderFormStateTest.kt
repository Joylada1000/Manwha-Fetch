package com.joylada.mahwafetch

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DownloaderFormStateTest {
    @Test
    fun editingUrlDoesNotRequestUntilExplicitLoadAction() {
        val requests = mutableListOf<String>()
        val pasted = DownloaderFormState().updateStoryUrl("  https://www.up-manga.com/story/  ")

        assertTrue(requests.isEmpty())
        pasted.requestChapterLoad(requests::add)

        assertEquals(listOf("https://www.up-manga.com/story/"), requests)
    }

    @Test
    fun startRequiresChaptersSelectionFormatAndDestinationWithoutChapterCap() {
        val chapters = (0..104).map { index ->
            UpMangaChapter("Chapter $index", "https://www.up-manga.com/chapter-$index", null)
        }
        val loaded = DownloaderFormState(chapters = chapters)

        assertFalse(loaded.canStart(hasDestination = true))
        val selected = loaded.toggleAll()
        assertEquals(105, selected.selectedChapterIndexes.size)
        assertFalse(selected.canStart(hasDestination = true))
        val formatted = selected.copy(format = ChapterOutputFormat.CBZ)
        assertFalse(formatted.canStart(hasDestination = false))
        assertTrue(formatted.canStart(hasDestination = true))
    }

    @Test
    fun editingStoryUrlClearsStaleChaptersAndSelection() {
        val loaded = DownloaderFormState(
            storyUrl = "https://www.up-manga.com/old/",
            chapters = listOf(UpMangaChapter("Chapter 1", "https://www.up-manga.com/chapter-1", null)),
            selectedChapterIndexes = setOf(0),
            format = ChapterOutputFormat.PDF,
        )

        val edited = loaded.updateStoryUrl("https://www.up-manga.com/new/")

        assertEquals("https://www.up-manga.com/new/", edited.storyUrl)
        assertTrue(edited.chapters.isEmpty())
        assertTrue(edited.selectedChapterIndexes.isEmpty())
        assertFalse(edited.canStart(hasDestination = true))
    }

    @Test
    fun startStaysDisabledDuringLoading() {
        val state = DownloaderFormState(
            chapters = listOf(UpMangaChapter("Chapter 1", "https://www.up-manga.com/chapter-1", null)),
            selectedChapterIndexes = setOf(0),
            format = ChapterOutputFormat.PDF,
            isLoading = true,
        )

        assertFalse(state.canStart(hasDestination = true))
    }

    @Test
    fun chapterConcurrencyAcceptsOnlyOneThroughFour() {
        assertEquals(2, DownloaderFormState().chapterConcurrency)
        listOf("1", "2", "4").forEach { value ->
            val state = DownloaderFormState(chapterConcurrencyText = value)
            assertTrue(state.chapterConcurrencyError == null)
            assertEquals(value.toInt(), state.chapterConcurrency)
        }
        listOf("", "abc", "0", "-1", "5").forEach { value ->
            val state = DownloaderFormState(chapterConcurrencyText = value)
            assertTrue(state.chapterConcurrencyError != null)
            assertEquals(null, state.chapterConcurrency)
        }
        val ready = DownloaderFormState(
            chapters = listOf(UpMangaChapter("Chapter 1", "https://example.com/chapter-1", null)),
            selectedChapterIndexes = setOf(0),
            format = ChapterOutputFormat.CBZ,
        )
        assertFalse(ready.copy(chapterConcurrencyText = "5").canStart(hasDestination = true))
    }
}
