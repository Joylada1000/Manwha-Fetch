package com.joylada.mahwafetch

/** Routes validated source URLs to complete source-specific parsers. */
internal class MangaParser(
    private val madara: UpMangaParser = UpMangaParser(),
    private val whyToon: WhyToonParser = WhyToonParser(),
) {
    fun parseStory(html: String, storyUrl: String): List<UpMangaChapter> = when (MangaUrlPolicy.sourceForStory(storyUrl)) {
        MangaSource.UP_MANGA, MangaSource.GO_MANGA, MangaSource.GOD_DOUJIN -> madara.parseStory(html, storyUrl)
        MangaSource.WHYTOON -> whyToon.parseStory(html, storyUrl)
        MangaSource.MANGADEX -> throw ParseException("MangaDex uses its public API instead of story-page HTML.")
        MangaSource.COMIX -> throw ParseException("Comix access or complete chapter data is unavailable; no partial list was loaded.")
    }

    fun parseImages(html: String, chapterUrl: String): List<String> = when (MangaUrlPolicy.sourceForStory(chapterUrl)) {
        MangaSource.UP_MANGA, MangaSource.GO_MANGA, MangaSource.GOD_DOUJIN -> madara.parseImages(html, chapterUrl)
        MangaSource.WHYTOON -> whyToon.parseImages(html, chapterUrl)
        MangaSource.MANGADEX -> throw ParseException("MangaDex chapter pages use MangaDex@Home image manifests.")
        MangaSource.COMIX -> throw ParseException("Comix reader access or complete page data is unavailable; no partial pages were loaded.")
    }
}
