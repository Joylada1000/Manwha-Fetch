import 'chapter.dart';
import 'failures.dart';
import 'manga_source.dart';
import 'up_manga_parser.dart';
import 'why_toon_parser.dart';

/// Routes validated source URLs to complete source-specific parsers.
class MangaParser {
  const MangaParser({this._madara = const UpMangaParser(), this._whyToon = const WhyToonParser()});

  final UpMangaParser _madara;
  final WhyToonParser _whyToon;

  List<MangaChapter> parseStory(String html, String storyUrl) => switch (MangaUrlPolicy.sourceForStory(storyUrl)) {
    MangaSource.upManga || MangaSource.goManga || MangaSource.godDoujin => _madara.parseStory(html, storyUrl),
    MangaSource.whyToon => _whyToon.parseStory(html, storyUrl),
    MangaSource.mangaDex => throw const ParseException('MangaDex uses its public API instead of story-page HTML.'),
    MangaSource.comix => throw const ParseException(
      'Comix access or complete chapter data is unavailable; no partial list was loaded.',
    ),
  };

  List<String> parseImages(String html, String chapterUrl) => switch (MangaUrlPolicy.sourceForStory(chapterUrl)) {
    MangaSource.upManga || MangaSource.goManga || MangaSource.godDoujin => _madara.parseImages(html, chapterUrl),
    MangaSource.whyToon => _whyToon.parseImages(html, chapterUrl),
    MangaSource.mangaDex => throw const ParseException('MangaDex chapter pages use MangaDex@Home image manifests.'),
    MangaSource.comix => throw const ParseException(
      'Comix reader access or complete page data is unavailable; no partial pages were loaded.',
    ),
  };
}
