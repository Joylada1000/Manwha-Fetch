package com.joylada.mahwafetch

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ChapterFileNamesTest {
    @Test
    fun keepsThaiStoryNameAndRemovesPathAndControlCharacters() {
        assertEquals(
            "001, บทที่ 1 ตอน พิเศษ.cbz",
            ChapterFileNames.candidate(1, "บทที่ 1/ตอน:พิเศษ?\u0000", ChapterOutputFormat.CBZ),
        )
    }

    @Test
    fun addsSequenceAndUsesNextFreeCaseInsensitiveSuffix() {
        val name = ChapterFileNames.candidate(12, "Story Name", ChapterOutputFormat.PDF, "12")
        assertEquals("12, Story Name (3).pdf", ChapterFileNames.withCollisionSuffix(
            name,
            listOf("12, story name.PDF", "12, Story Name (2).pdf"),
        ))
    }

    @Test
    fun blankLabelsReceiveFallbackAndLongLabelsStayBounded() {
        assertEquals("002, chapter.cbz", ChapterFileNames.candidate(2, " / ? ", ChapterOutputFormat.CBZ))
        val label = ChapterFileNames.candidate(3, "a".repeat(120), ChapterOutputFormat.CBZ)
            .substringAfter(", ").substringBeforeLast('.')
        assertEquals(80, label.codePointCount(0, label.length))
    }

    @Test
    fun mangaDexGroupCreditGetsSeparateFilenameBudget() {
        val name = ChapterFileNames.candidate(
            1, "a".repeat(120), ChapterOutputFormat.PDF, "1", listOf("North Group"),
        )
        assertTrue(name.startsWith("1, MangaDex - North Group - "))
        assertTrue(name.endsWith(".pdf"))
        assertTrue(name.length < 130)
    }
}
