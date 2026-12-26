import 'package:html/parser.dart' as html_parser;

import '../chapter.dart';
import '../chapter_file_names.dart';
import '../failures.dart';
import '../manga_dex_catalog.dart';
import '../manga_dex_language.dart';
import '../manga_parser.dart';
import '../manga_source.dart';
import '../story_page_fetcher.dart';
import 'library.dart';

/// Looks up series: MangaDex by search, every source by story link.
class Catalog {
  Catalog({MangaDexCatalog? mangaDex, this._stories = const StoryPageFetcher()})
    : _mangaDex = mangaDex ?? MangaDexCatalog();

  final MangaDexCatalog _mangaDex;
  final StoryPageFetcher _stories;

  Future<MangaDexSearchPage> search(
    String query, {
    MangaDexLanguage language = MangaDexLanguage.english,
    int offset = 0,
  }) => _mangaDex.search(query, language: language.code, offset: offset);

  static String mangaDexUrl(String id) => 'https://mangadex.org/title/$id';

  /// The series at [url] with its full chapter list.
  Future<Series> fetch(String url, {MangaDexLanguage language = MangaDexLanguage.english}) async {
    final trimmed = url.trim();
    final source = MangaUrlPolicy.sourceForStory(trimmed);
    if (source == MangaSource.mangaDex) {
      final found = await _mangaDex.fetch(trimmed, language: language.code);
      return Series(
        url: trimmed,
        title: found.title,
        coverUrl: found.coverUrl,
        description: found.description,
        chapters: [
          for (final release in found.releases)
            MangaChapter(
              title: release.title,
              url: 'https://mangadex.org/chapter/${release.id}',
              number: release.chapter,
              storyName: found.title,
              mangaDexChapterId: release.id,
              language: release.language,
              scanlationGroupCredits: release.groups,
            ),
        ],
      );
    }
    final start = MangaUrlPolicy.validateDocument(source, trimmed);
    final page = await _stories.fetch(start, checkActive: () {});
    final chapters = const MangaParser().parseStory(page.html, page.finalUrl);
    final document = html_parser.parse(page.html);
    String? meta(String property) => document.querySelector('meta[property="og:$property"]')?.attributes['content'];
    return Series(
      url: trimmed,
      title: chapters.firstOrNull?.storyName ?? ChapterFileNames.storyNameFromUrl(trimmed),
      coverUrl: allowedCover(source, Uri.parse(page.finalUrl), meta('image')),
      description: meta('description')?.trim() ?? '',
      chapters: chapters,
    );
  }

  /// A cover only from the source's own hosts, like its pages.
  static String? allowedCover(MangaSource source, Uri base, String? reference) {
    if (reference == null || reference.trim().isEmpty) return null;
    for (final resolve in [MangaUrlPolicy.resolveDocument, MangaUrlPolicy.resolveImage]) {
      try {
        return resolve(source, base, reference.trim()).toString();
      } on PermanentBatchFailure {
        continue;
      }
    }
    return null;
  }
}
