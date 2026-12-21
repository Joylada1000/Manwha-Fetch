import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/chapter_file_names.dart';
import 'package:panelist/src/chapter_number.dart';
import 'package:panelist/src/failures.dart';
import 'package:panelist/src/manga_dex_catalog.dart';
import 'package:panelist/src/manga_dex_node_scope.dart';
import 'package:panelist/src/manga_dex_rate_limits.dart';
import 'package:panelist/src/manga_parser.dart';
import 'package:panelist/src/manga_source.dart';
import 'package:panelist/src/story_page_fetcher.dart';
import 'package:panelist/src/why_toon_parser.dart';

import 'support/fakes.dart';

const parser = MangaParser();
final permanent = throwsA(isA<PermanentBatchFailure>());
final parseError = throwsA(isA<ParseException>());

void main() {
  group('file names', () {
    test('keeps Thai and removes path and control characters', () {
      expect(
        ChapterFileNames.candidate(1, 'บทที่ 1/ตอน:พิเศษ?\u0000', ChapterOutputFormat.cbz),
        '001, บทที่ 1 ตอน พิเศษ.cbz',
      );
    });
    test('uses next free case-insensitive suffix', () {
      final name = ChapterFileNames.candidate(12, 'Story Name', ChapterOutputFormat.pdf, chapterNumber: '12');
      expect(
        ChapterFileNames.withCollisionSuffix(name, ['12, story name.PDF', '12, Story Name (2).pdf']),
        '12, Story Name (3).pdf',
      );
    });
    test('bounds labels and credits', () {
      expect(ChapterFileNames.candidate(2, ' / ? ', ChapterOutputFormat.cbz), '002, chapter.cbz');
      expect(ChapterFileNames.candidate(3, 'a' * 120, ChapterOutputFormat.cbz), '003, ${'a' * 80}.cbz');
      final credited = ChapterFileNames.candidate(
        1,
        'a' * 120,
        ChapterOutputFormat.pdf,
        chapterNumber: '1',
        mangaDexCredits: ['North Group'],
      );
      expect(credited, startsWith('1, MangaDex - North Group - '));
      expect(credited.length, lessThan(130));
    });
  });

  group('chapter numbers', () {
    test('are exact beyond double precision', () {
      final small = ChapterNumber.tryParse('1000000000000000000000000000000000000001')!;
      final large = ChapterNumber.tryParse('1000000000000000000000000000000000000002')!;
      expect(small.compareTo(large), lessThan(0));
      expect(ChapterNumber.tryParse('1.10'), ChapterNumber.tryParse('1.1'));
      expect(ChapterNumber.tryParse('10.50')!.stripTrailingZeros().toPlainString(), '10.5');
      expect(ChapterNumber.tryParse('100')!.stripTrailingZeros().toPlainString(), '100');
      expect(ChapterNumber.tryParse('not-a-number'), isNull);
    });
  });

  group('url policy', () {
    test('accepts supported hosts per purpose', () {
      expect(MangaUrlPolicy.sourceForStory('https://www.up-manga.com/story'), MangaSource.upManga);
      expect(MangaUrlPolicy.sourceForStory('https://god-doujin.com/manga/x'), MangaSource.godDoujin);
      expect(() => MangaUrlPolicy.validateAnyImage('https://server1.webtoon168.com/img-api/page.jpeg'), permanent);
    });
    test('rejects unsafe urls', () {
      for (final value in [
        'http://www.go-manga.com/story',
        'https://user@go-manga.com/story',
        'https://go-manga.com:8443/x',
        'https://evilgo-manga.com/x',
        'https://comix.to.example.org/x',
        'https://go-manga.com/a b',
        r'https://go-manga.com\@evil.example/x',
      ]) {
        expect(() => MangaUrlPolicy.sourceForStory(value), permanent, reason: value);
      }
      expect(
        () => MangaUrlPolicy.resolveDocument(
          MangaSource.goManga,
          Uri.parse('https://go-manga.com/story'),
          'https://whytoon.com/story',
        ),
        permanent,
      );
    });
  });

  group('parsers', () {
    test('orders chapters numerically with stable ties and missing values', () {
      const html = '''
<h1 class="entry-title">Story Name | Up-Manga</h1>
<ul id="chapterlist">
  <li data-num="1.1"><a href="/c/tie-a">tie A</a></li>
  <li data-num="nope"><a href="/c/missing">missing</a></li>
  <li data-num="{{number}}"><a href="#/c-{{number}}">template</a></li>
  <li data-num="1.02"><a href="/c/early">early</a></li>
  <li data-num="1.10"><a href="/c/tie-b">tie B</a></li>
</ul>''';
      final chapters = parser.parseStory(html, 'https://www.up-manga.com/story/');
      expect(chapters.map((it) => it.title), ['early', 'tie A', 'tie B', 'missing']);
      expect(chapters.first.url, 'https://www.up-manga.com/c/early');
      expect(chapters.first.storyName, 'Story Name');
    });

    test('extracts ordered reader images', () {
      const html = r'''<script>ts_reader.run({"sources":[{"images":["/p/1.jpg","https://www.up-manga.com/p/2.jpg"]},
{"images":["../p/3.jpg"]}],"meta":{"text":"brace } and quote \"", "parens":"call(foo)"}});</script>''';
      expect(parser.parseImages(html, 'https://www.up-manga.com/chapter/page'), [
        'https://www.up-manga.com/p/1.jpg',
        'https://www.up-manga.com/p/2.jpg',
        'https://www.up-manga.com/p/3.jpg',
      ]);
    });

    test('rejects malformed reader payloads', () {
      for (final script in [
        'ts_reader.run({"sources":[);',
        'ts_reader.run({"sources":[',
        'other.run({"sources":[]});',
        'ts_reader.run();',
        'ts_reader.run("text");',
        'ts_reader.run({"sources":[]}, true);',
      ]) {
        expect(
          () => parser.parseImages('<script>$script</script>', 'https://www.up-manga.com/c'),
          parseError,
          reason: script,
        );
      }
      expect(() => parser.parseStory('<a href="/c">1</a>', 'https://comix.to/title/x'), parseError);
    });

    String flight(List<Object> values) =>
        values.map((it) => 'self.__next_f.push(${jsonEncode([1, jsonEncode(it)])})').join('\n');

    test('WhyToon reads the owned episode list and reader images', () {
      const whyToon = WhyToonParser();
      final story = {
        'contentSlug': 'mia',
        'title': 'Mia',
        'episodes': [
          for (var n = 44; n >= 1; n--) {'no': n, 'name': 'Episode $n'},
        ],
      };
      final foreign = {
        'contentSlug': 'other',
        'episodes': [
          {'no': 99},
        ],
      };
      final chapters = whyToon.parseStory(flight([story, foreign]), 'https://whytoon.com/content/mia');
      expect(chapters, hasLength(44));
      expect(chapters.first.url, 'https://whytoon.com/content/mia/1');
      expect(chapters.last.url, 'https://whytoon.com/content/mia/44');

      final reader = {
        'slug': 'mia',
        'no': 1,
        'data': {
          'images': ['content/mia/1/1.webp'],
        },
      };
      expect(whyToon.parseImages(flight([reader]), 'https://whytoon.com/content/mia/1'), [
        'https://gd.whytoon.com/content/mia/1/1.webp',
      ]);
      final evil = {
        ...reader,
        'data': {
          'images': ['https://evil.example/p.webp'],
        },
      };
      expect(() => whyToon.parseImages(flight([evil]), 'https://whytoon.com/content/mia/1'), parseError);
    });
  });

  group('story fetcher', () {
    final story = Uri.parse('https://go-manga.com/story');
    test('returns decoded html with the user agent', () async {
      final connection = FakeConnection(
        200,
        headers: {'content-type': 'text/html; charset=UTF-8'},
        body: utf8.encode('ok'),
      );
      final page = await StoryPageFetcher((_) => connection).fetch(story, checkActive: () {});
      expect(page.html, 'ok');
      expect(connection.sentHeaders['User-Agent'], 'Panelist/0.2.0 (Android)');
      expect(connection.disconnected, isTrue);
    });
    test('rejects oversize bodies and cross-source redirects', () async {
      final big = FakeConnection(200, headers: {'content-type': 'text/html'}, declaredLength: maxHtmlBytes + 1);
      await expectLater(
        StoryPageFetcher((_) => big).fetch(story, checkActive: () {}),
        throwsA(isA<FatalFetchException>()),
      );
      var opens = 0;
      await expectLater(
        StoryPageFetcher((_) {
          opens++;
          return FakeConnection(302, headers: {'location': 'https://whytoon.com/content/x'});
        }).fetch(story, checkActive: () {}),
        permanent,
      );
      expect(opens, 1);
    });
  });

  group('MangaDex', () {
    const hash = 'abc123';
    test('node scope pins origin and data path', () {
      final scope = MangaDexNodeScope.fromApi('https://node-4.mangadex.network:8443/custom/node/', hash);
      final page = scope.pageUrl('1-page.jpg');
      expect(page, 'https://node-4.mangadex.network:8443/custom/node/data/abc123/1-page.jpg');
      for (final base in [
        'http://node.mangadex.network/',
        'https://user@node.mangadex.network/',
        'https://node.mangadex.network/?x=1',
        'https://evil-mangadex.network/',
        'https://node.mangadex.network/a/../b',
        'https://node.mangadex.network/a%2fb',
      ]) {
        expect(() => MangaDexNodeScope.fromApi(base, hash), throwsArgumentError, reason: base);
      }
      final plain = MangaDexNodeScope.fromApi('https://node.mangadex.network/base', hash);
      for (final name in ['../escape.jpg', '%2e%2e', 'nested/page.jpg', '']) {
        expect(() => plain.pageUrl(name), throwsArgumentError, reason: name);
      }
      for (final url in [
        'https://other.mangadex.network/base/data/abc123/1.jpg',
        'https://node.mangadex.network/base/data/other/1.jpg',
        'https://node.mangadex.network/base/data/abc123/../escape.jpg',
        'https://node.mangadex.network/base/data/abc123/1.jpg?token=x',
      ]) {
        expect(() => plain.validatePageUrl(url), throwsArgumentError, reason: url);
      }
    });

    test('catalog paginates, filters and keeps the newest duplicate', () async {
      const mangaId = '58e7285c-c8ea-4161-97ca-3fad43bfdc1b';
      var id = 0;
      Map<String, Object?> chapter(String? number, String title, String? at, {String language = 'en', int pages = 1}) =>
          {
            'id': '00000000-0000-0000-0000-${(++id).toString().padLeft(12, '0')}',
            'attributes': {
              'chapter': ?number,
              'title': title,
              'translatedLanguage': language,
              'pages': pages,
              'readableAt': ?at,
              'updatedAt': ?at,
            },
            'relationships': [
              {
                'id': 'g',
                'type': 'scanlation_group',
                'attributes': {'name': 'Group $title'},
              },
            ],
          };
      final first = [
        chapter('1', 'old', '2024-01-01T00:00:00Z'),
        chapter('1.0', 'new', '2025-01-01T00:00:00Z'),
        chapter(null, 'special', null),
        chapter('90', 'spanish', '2025-01-01T00:00:00Z', language: 'es'),
        chapter('91', 'future', '2027-01-01T00:00:00Z'),
        chapter('92', 'empty', '2025-01-01T00:00:00Z', pages: 0),
      ];
      final requests = <String>[];
      final catalog = MangaDexCatalog(
        now: () => DateTime.utc(2026),
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        openConnection: (url) {
          requests.add(url.toString());
          final Object body;
          if (!url.path.endsWith('/feed')) {
            body = {
              'result': 'ok',
              'data': {
                'attributes': {
                  'title': {'en': 'Example'},
                },
              },
            };
          } else {
            final offset = url.queryParameters['offset'];
            body = {
              'total': 7,
              'data': offset == '0' ? first : [chapter('2', 'second', '2025-02-01T00:00:00Z')],
            };
          }
          return FakeConnection(200, body: utf8.encode(jsonEncode(body)));
        },
      );
      final result = await catalog.fetch('https://mangadex.org/title/$mangaId/slug');
      expect(result.title, 'Example');
      expect(result.releases.map((it) => it.title), ['new', 'second', 'special']);
      expect(result.releases.first.groups, ['Group new']);
      expect(requests.any((it) => it.contains('offset=6')), isTrue);
      await expectLater(catalog.fetch('https://evil.example/title/$mangaId'), throwsA(isA<MangaDexCatalogException>()));
    });
  });
}
