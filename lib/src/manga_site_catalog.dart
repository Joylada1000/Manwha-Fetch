import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;

import 'chapter_file_names.dart';
import 'failures.dart';
import 'manga_source.dart';
import 'story_page_fetcher.dart';
import 'up_manga_parser.dart' show visibleText;

/// One Discover search or browse hit.
typedef DiscoverHit = ({String url, String title, String? coverUrl});

/// One page of Discover results.
typedef DiscoverPage = ({List<DiscoverHit> results, int nextOffset, bool hasMore});

/// Catalog sources offered by Discover.
enum DiscoverSource {
  mangaDex('MangaDex'),
  goManga('Go-Manga', MangaSource.goManga, 'https://www.go-mangax.com'),
  upManga('Up-Manga', MangaSource.upManga, 'https://www.up-manga.com');

  const DiscoverSource(this.label, [this.mangaSource, this.siteBase]);

  final String label;
  final MangaSource? mangaSource;
  final String? siteBase;
}

/// Search and listing pages for the HTML sites. Uses the bounded source transport.
class MangaSiteCatalog {
  const MangaSiteCatalog({this.stories = const StoryPageFetcher()});

  final StoryPageFetcher stories;

  Future<DiscoverPage> browse(DiscoverSource source, String query, {int offset = 0}) async {
    final mangaSource = source.mangaSource;
    final siteBase = source.siteBase;
    if (mangaSource == null || siteBase == null) {
      throw ArgumentError.value(source, 'source', 'Not an HTML catalog source.');
    }
    final search = query.trim().replaceAll(RegExp(r'\s+'), ' ');
    final pageNumber = offset < 1 ? 1 : offset;
    final uri = _pageUri(source, search, pageNumber);
    final fetched = await stories.fetch(uri, checkActive: () {}, context: 'catalog');
    final document = html_parser.parse(fetched.html);
    final base = Uri.parse(fetched.finalUrl);
    final results = <DiscoverHit>[];
    final seen = <String>{};
    for (final card in document.querySelectorAll('div.bs')) {
      final anchor = card.querySelector('a[href]');
      final href = anchor?.attributes['href']?.trim() ?? '';
      if (anchor == null || href.isEmpty || href.contains('{{') || href.contains('}}')) {
        continue;
      }
      final String url;
      try {
        url = MangaUrlPolicy.resolveDocument(mangaSource, base, href).toString();
      } on PermanentBatchFailure {
        continue;
      }
      if (!seen.add(url)) {
        continue;
      }
      final title = _cardTitle(card, anchor, url);
      if (title.isEmpty) {
        continue;
      }
      results.add((url: url, title: title, coverUrl: _cardCover(mangaSource, base, card.querySelector('img'))));
    }
    final nextPage = pageNumber + 1;
    final hasMore = results.isNotEmpty && _hasLinkTo(document, base, _pageUri(source, search, nextPage));
    return (results: results, nextOffset: nextPage, hasMore: hasMore);
  }

  static Uri _pageUri(DiscoverSource source, String query, int page) {
    final base = source.siteBase!;
    final String url;
    if (query.isEmpty) {
      url = page <= 1 ? '$base/manga/' : '$base/manga/?page=$page';
    } else {
      final encoded = Uri.encodeComponent(query);
      url = page <= 1 ? '$base/search/$encoded/' : '$base/search/$encoded/page/$page/';
    }
    return MangaUrlPolicy.validateDocument(source.mangaSource!, url);
  }

  static String _cardTitle(Element card, Element anchor, String url) {
    final titleElement = card.querySelector('.tt');
    final title = titleElement == null ? '' : visibleText(titleElement);
    if (title.isNotEmpty) {
      return title;
    }
    final attribute = (anchor.attributes['title'] ?? '').trim();
    if (attribute.isNotEmpty) {
      return attribute;
    }
    final alt = (card.querySelector('img')?.attributes['alt'] ?? '').trim();
    if (alt.isNotEmpty) {
      return alt;
    }
    return ChapterFileNames.storyNameFromUrl(url);
  }

  static String? _cardCover(MangaSource source, Uri base, Element? image) {
    if (image == null) return null;
    final reference = [image.attributes['src'], image.attributes['data-src'], image.attributes['data-lazy-src']]
        .map((value) => value?.trim() ?? '')
        .firstWhere((value) => value.isNotEmpty && !value.startsWith('data:'), orElse: () => '');
    if (reference.isEmpty) {
      return null;
    }
    for (final resolve in [MangaUrlPolicy.resolveDocument, MangaUrlPolicy.resolveImage]) {
      try {
        return resolve(source, base, reference).toString();
      } on PermanentBatchFailure {
        continue;
      }
    }
    return null;
  }

  static bool _hasLinkTo(Document document, Uri base, Uri target) {
    final wanted = _canonical(target);
    for (final anchor in document.querySelectorAll('a[href]')) {
      final href = anchor.attributes['href']?.trim() ?? '';
      if (href.isEmpty) {
        continue;
      }
      try {
        if (_canonical(base.resolve(href)) == wanted) {
          return true;
        }
      } on FormatException {
        continue;
      }
    }
    return false;
  }

  static String _canonical(Uri uri) {
    var path = uri.path;
    if (path.length > 1 && path.endsWith('/')) path = path.substring(0, path.length - 1);
    return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$path${uri.hasQuery ? '?${uri.query}' : ''}';
  }
}
