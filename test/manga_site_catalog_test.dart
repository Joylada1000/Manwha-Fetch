import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/failures.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/manga_dex_catalog.dart';
import 'package:panelist/src/manga_dex_language.dart';
import 'package:panelist/src/manga_dex_rate_limits.dart';
import 'package:panelist/src/manga_site_catalog.dart';
import 'package:panelist/src/story_page_fetcher.dart';

import 'support/fakes.dart';

String _card({
  required String href,
  String? title,
  String? titleAttribute,
  String? cover,
  String coverAttribute = 'src',
}) {
  final label = title ?? titleAttribute ?? '';
  final image = cover == null
      ? ''
      : '<img $coverAttribute="$cover" alt="$label">';
  final titleElement = title == null ? '' : '<div class="tt">$title</div>';
  return '<div class="bs"><div class="bsx"><a href="$href" title="${titleAttribute ?? label}">'
      '<div class="limit">$image</div><div class="bigor">$titleElement</div></a></div></div>';
}

String _pageHtml(List<String> cards, {String? next}) =>
    '<html><body><div class="listupd">${cards.join()}</div>'
    '${next == null ? '' : '<div class="pagination"><a class="next page-numbers" href="$next">ถัดไป</a></div>'}'
    '</body></html>';

FakeConnection _html(String body) => FakeConnection(
  200,
  headers: {'content-type': 'text/html; charset=UTF-8'},
  body: utf8.encode(body),
);

void main() {
  test('Go-Manga search parses cards, skips invalid hosts, dedupes and follows pagination', () async {
    final requests = <Uri>[];
    final catalog = MangaSiteCatalog(
      stories: StoryPageFetcher((uri) {
        requests.add(uri);
        final body = uri.path == '/search/hero/page/2/'
            ? _pageHtml([
                _card(
                  href: '/second/',
                  title: 'Second',
                  titleAttribute: 'Second title attribute',
                  cover: '/wp-content/uploads/second.jpg',
                ),
              ])
            : _pageHtml([
                _card(
                  href: 'https://www.go-mangax.com/first/',
                  title: 'First',
                  cover: '/wp-content/uploads/first.jpg',
                ),
                _card(
                  href: 'https://www.go-mangax.com/first/',
                  title: 'First duplicate',
                  cover: '/wp-content/uploads/duplicate.jpg',
                ),
                _card(href: 'https://evil.example/nope/', title: 'External'),
                _card(
                  href: 'http://www.go-mangax.com/insecure/',
                  title: 'Insecure',
                ),
                _card(
                  href: 'https://www.go-mangax.com/fallback/',
                  titleAttribute: 'Fallback Title',
                  cover: 'https://www.go-mangax.com/fallback.jpg',
                ),
              ], next: 'https://www.go-mangax.com/search/hero/page/2/');
        return _html(body);
      }),
    );

    final first = await catalog.browse(DiscoverSource.goManga, '  hero  ');
    expect(
      requests.single.toString(),
      'https://www.go-mangax.com/search/hero/',
    );
    expect(first.results, [
      (
        url: 'https://www.go-mangax.com/first/',
        title: 'First',
        coverUrl: 'https://www.go-mangax.com/wp-content/uploads/first.jpg',
      ),
      (
        url: 'https://www.go-mangax.com/fallback/',
        title: 'Fallback Title',
        coverUrl: 'https://www.go-mangax.com/fallback.jpg',
      ),
    ]);
    expect(first.nextOffset, 2);
    expect(first.hasMore, isTrue);

    final second = await catalog.browse(
      DiscoverSource.goManga,
      'hero',
      offset: first.nextOffset,
    );
    expect(
      requests.last.toString(),
      'https://www.go-mangax.com/search/hero/page/2/',
    );
    expect(second.results, [
      (
        url: 'https://www.go-mangax.com/second/',
        title: 'Second',
        coverUrl: 'https://www.go-mangax.com/wp-content/uploads/second.jpg',
      ),
    ]);
    expect(second.nextOffset, 3);
    expect(second.hasMore, isFalse);
  });

  test('Up-Manga search encodes Thai and spaced queries and resolves relative cards', () async {
    final requests = <Uri>[];
    final catalog = MangaSiteCatalog(
      stories: StoryPageFetcher((uri) {
        requests.add(uri);
        return _html(
          _pageHtml([
            _card(
              href: '/up-story/',
              title: 'Up Story',
              cover: '/wp-content/uploads/up.jpg',
              coverAttribute: 'data-src',
            ),
          ]),
        );
      }),
    );

    final thai = await catalog.browse(DiscoverSource.upManga, '  กระบี่  ');
    expect(
      requests.last.toString(),
      'https://www.up-manga.com/search/${Uri.encodeComponent('กระบี่')}/',
    );
    expect(thai.results, [
      (
        url: 'https://www.up-manga.com/up-story/',
        title: 'Up Story',
        coverUrl: 'https://www.up-manga.com/wp-content/uploads/up.jpg',
      ),
    ]);

    await catalog.browse(DiscoverSource.upManga, '  solo   leveling  ');
    expect(
      requests.last.toString(),
      'https://www.up-manga.com/search/solo%20leveling/',
    );
  });

  test(
    'empty query browses /manga/ listing pages with page query pagination',
    () async {
      final requests = <Uri>[];
      final catalog = MangaSiteCatalog(
        stories: StoryPageFetcher((uri) {
          requests.add(uri);
          final page = uri.queryParameters['page'] ?? '1';
          final next = int.parse(page) < 3
              ? (uri.host.contains('go-mangax')
                    ? '/manga/?page=${int.parse(page) + 1}'
                    : '?page=${int.parse(page) + 1}')
              : null;
          final label = uri.host.contains('go-mangax')
              ? 'Go page $page'
              : 'Up page $page';
          return _html(
            _pageHtml([
              _card(
                href: 'https://${uri.host}/story-$page/',
                title: label,
                cover: 'https://${uri.host}/cover-$page.jpg',
              ),
            ], next: next),
          );
        }),
      );

      final goFirst = await catalog.browse(DiscoverSource.goManga, '');
      expect(requests.last.toString(), 'https://www.go-mangax.com/manga/');
      expect(goFirst.results.single.title, 'Go page 1');
      expect(goFirst.nextOffset, 2);
      expect(goFirst.hasMore, isTrue);

      final goSecond = await catalog.browse(
        DiscoverSource.goManga,
        '',
        offset: goFirst.nextOffset,
      );
      expect(
        requests.last.toString(),
        'https://www.go-mangax.com/manga/?page=2',
      );
      expect(goSecond.results.single.title, 'Go page 2');
      expect(goSecond.hasMore, isTrue);

      final upFirst = await catalog.browse(DiscoverSource.upManga, '');
      expect(requests.last.toString(), 'https://www.up-manga.com/manga/');
      expect(upFirst.results.single.title, 'Up page 1');
      expect(upFirst.hasMore, isTrue);

      final upSecond = await catalog.browse(
        DiscoverSource.upManga,
        '',
        offset: upFirst.nextOffset,
      );
      expect(
        requests.last.toString(),
        'https://www.up-manga.com/manga/?page=2',
      );
      expect(upSecond.results.single.title, 'Up page 2');
      expect(upSecond.hasMore, isTrue);
    },
  );

  test('catalog transport reports catalog failures clearly', () async {
    final catalog = MangaSiteCatalog(
      stories: StoryPageFetcher(
        (_) => FakeConnection(
          403,
          headers: {'content-type': 'text/html'},
          body: utf8.encode('blocked'),
        ),
      ),
    );
    await expectLater(
      catalog.browse(DiscoverSource.upManga, 'one'),
      throwsA(
        isA<FatalFetchException>().having(
          (failure) => failure.message,
          'message',
          contains('catalog unavailable'),
        ),
      ),
    );
  });

  test(
    'Catalog.discover routes MangaDex and HTML sources to their catalogs',
    () async {
      const id = '11111111-1111-4111-8111-111111111111';
      final dexRequests = <Uri>[];
      final siteRequests = <Uri>[];
      final catalog = Catalog(
        mangaDex: MangaDexCatalog(
          rateLimits: MangaDexRateLimits(sleep: (_) async {}),
          openConnection: (url) {
            dexRequests.add(url);
            return FakeConnection(
              200,
              body: utf8.encode(
                jsonEncode({
                  'result': 'ok',
                  'total': 1,
                  'data': [
                    {
                      'id': id,
                      'attributes': {
                        'title': {'en': 'Hero'},
                      },
                    },
                  ],
                }),
              ),
            );
          },
        ),
        sites: MangaSiteCatalog(
          stories: StoryPageFetcher((uri) {
            siteRequests.add(uri);
            return _html(
              _pageHtml([
                _card(
                  href: 'https://www.go-mangax.com/site-story/',
                  title: 'Site Story',
                  cover: 'https://www.go-mangax.com/site-cover.jpg',
                ),
              ]),
            );
          }),
        ),
      );

      final dex = await catalog.discover(
        DiscoverSource.mangaDex,
        'hero',
        language: MangaDexLanguage.japanese,
        offset: 0,
      );
      expect(
        dexRequests.single.queryParameters['availableTranslatedLanguage[]'],
        'ja',
      );
      expect(dexRequests.single.queryParameters['title'], 'hero');
      expect(dex.results, [
        (url: 'https://mangadex.org/title/$id', title: 'Hero', coverUrl: null),
      ]);
      expect(dex.nextOffset, 1);
      expect(dex.hasMore, isFalse);

      final go = await catalog.discover(DiscoverSource.goManga, 'hero');
      expect(
        siteRequests.single.toString(),
        'https://www.go-mangax.com/search/hero/',
      );
      expect(dexRequests, hasLength(1));
      expect(go.results, [
        (
          url: 'https://www.go-mangax.com/site-story/',
          title: 'Site Story',
          coverUrl: 'https://www.go-mangax.com/site-cover.jpg',
        ),
      ]);
    },
  );
}
