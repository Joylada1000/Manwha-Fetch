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

Map<String, Object?> _mdMetadata() => {
  'result': 'ok',
  'data': {
    'attributes': {
      'title': {'en': 'Example'},
    },
  },
};

Map<String, Object?> _mdChapter(
  String id,
  String title, {
  String language = 'en',
  int pages = 1,
  String? externalUrl,
  String at = '2025-01-01T00:00:00Z',
  List<String> groups = const ['Group A'],
}) => {
  'id': '00000000-0000-0000-0000-${id.padLeft(12, '0')}',
  'attributes': {
    'chapter': '1',
    'title': title,
    'translatedLanguage': language,
    'pages': pages,
    'externalUrl': ?externalUrl,
    'readableAt': at,
    'updatedAt': at,
  },
  'relationships': [
    for (final group in groups)
      {
        'type': 'scanlation_group',
        'id': group.hashCode,
        'attributes': {'name': group},
      },
  ],
};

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
      expect(MangaUrlPolicy.sourceForStory('https://go-manga.com/story'), MangaSource.goManga);
      expect(MangaUrlPolicy.sourceForStory('https://www.go-mangax.com/99-wooden-stick/'), MangaSource.goManga);
      expect(MangaUrlPolicy.sourceForStory('https://god-doujin.com/manga/x'), MangaSource.godDoujin);
      expect(
        MangaUrlPolicy.validateAnyImage('https://www.go-mangax.com/wp-content/uploads/2026/08/208001.webp').host,
        'www.go-mangax.com',
      );
      expect(() => MangaUrlPolicy.validateAnyImage('https://server1.webtoon168.com/img-api/page.jpeg'), permanent);
    });
    test('accepts God-Doujin image subdomains and rejects lookalikes', () {
      for (final host in ['webtoon168.com', 'server1.webtoon168.com', 'bbb.webtoon168.com', 'ccc.webtoon168.com']) {
        expect(MangaUrlPolicy.validateImage(MangaSource.godDoujin, 'https://$host/page.jpg').host, host);
      }
      for (final host in ['evilwebtoon168.com', 'webtoon168.com.evil.example', 'webtoon168.com.evil']) {
        expect(
          () => MangaUrlPolicy.validateImage(MangaSource.godDoujin, 'https://$host/page.jpg'),
          permanent,
          reason: host,
        );
      }
    });
    test('accepts old host redirects to the new Go-Manga host', () {
      expect(
        MangaUrlPolicy.resolveDocument(
          MangaSource.goManga,
          Uri.parse('https://www.go-manga.com/99-wooden-stick/'),
          'https://www.go-mangax.com/99-wooden-stick/',
        ).toString(),
        'https://www.go-mangax.com/99-wooden-stick/',
      );
      expect(
        MangaUrlPolicy.resolveImage(
          MangaSource.goManga,
          Uri.parse('https://www.go-mangax.com/99-wooden-stick-208/'),
          '/wp-content/uploads/2026/08/208001.webp',
        ).toString(),
        'https://www.go-mangax.com/wp-content/uploads/2026/08/208001.webp',
      );
    });
    test('rejects unsafe urls', () {
      for (final value in [
        'http://www.go-manga.com/story',
        'https://user@go-manga.com/story',
        'https://go-manga.com:8443/x',
        'https://evilgo-manga.com/x',
        'https://evilgo-mangax.com/x',
        'https://go-mangax.com.evil.example/x',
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

    test('parses Go-MangaX story chapters and webp reader images', () {
      const storyHtml = '''
<h1 class="entry-title">อ่านมังงะ +99 Wooden Stick แปลไทย | Go-MangaX.com</h1>
<ul id="chapterlist">
  <li data-num="208"><a href="/99-wooden-stick-%e0%b8%95%e0%b8%ad%e0%b8%99%e0%b8%97%e0%b8%b5%e0%b9%88-208/">ตอนที่ 208</a></li>
  <li data-num="174"><a href="/99-wooden-stick-%e0%b8%95%e0%b8%ad%e0%b8%99%e0%b8%97%e0%b8%b5%e0%b9%88-174/">ตอนที่ 174</a></li>
</ul>''';
      final chapters = parser.parseStory(storyHtml, 'https://www.go-mangax.com/99-wooden-stick/');
      expect(chapters.map((it) => it.title), ['ตอนที่ 174', 'ตอนที่ 208']);
      expect(
        chapters.last.url,
        'https://www.go-mangax.com/99-wooden-stick-%E0%B8%95%E0%B8%AD%E0%B8%99%E0%B8%97%E0%B8%B5%E0%B9%88-208/',
      );
      expect(chapters.first.storyName, 'อ่านมังงะ +99 Wooden Stick แปลไทย');

      const readerHtml =
          r'''<script>ts_reader.run({"sources":[{"source":"Server 1","images":["https:\/\/www.go-mangax.com\/wp-content\/uploads\/2026\/08\/208001.webp","https:\/\/www.go-mangax.com\/wp-content\/uploads\/2026\/08\/208002.webp"]}],"lazyload":true,"defaultSource":"Server 1"});</script>''';
      expect(
        parser.parseImages(
          readerHtml,
          'https://www.go-mangax.com/99-wooden-stick-%e0%b8%95%e0%b8%ad%e0%b8%99%e0%b8%97%e0%b8%b5%e0%b9%88-208/',
        ),
        [
          'https://www.go-mangax.com/wp-content/uploads/2026/08/208001.webp',
          'https://www.go-mangax.com/wp-content/uploads/2026/08/208002.webp',
        ],
      );
    });

    test('parses God-Doujin reader images across webtoon168 subdomains', () {
      const readerHtml =
          r'''<script>ts_reader.run({"sources":[{"source":"Server 1","images":["https:\/\/bbb.webtoon168.com\/file\/one\/1.jpg","https:\/\/server1.webtoon168.com\/img-api\/2.webp"]}]});</script>''';
      expect(parser.parseImages(readerHtml, 'https://god-doujin.com/wireless-onahole-1/'), [
        'https://bbb.webtoon168.com/file/one/1.jpg',
        'https://server1.webtoon168.com/img-api/2.webp',
      ]);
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
        values.map((it) => 'self.__next_f.push(${jsonEncode([1, it is String ? it : jsonEncode(it)])})').join('\n');

    test('WhyToon reads the owned episode list and reader images', () {
      const whyToon = WhyToonParser();
      final story = {
        'contentSlug': 'mia',
        'episodes': [
          for (var n = 44; n >= 1; n--) {'no': n, 'name': 'Episode $n'},
        ],
        'children': [
          [
            r'$',
            'div',
            null,
            {'wrapped': true},
          ],
        ],
      };
      final title = {'contentSlug': 'mia', 'contentTitle': 'Mia Title'};
      final foreign = {
        'contentSlug': 'other',
        'episodes': [
          {'no': 99},
        ],
      };
      final wrappedStory =
          '0:{"tree":\$undefined,"children":[${jsonEncode({
            'items': [
              [story],
            ],
          })}]}';
      final chapters = whyToon.parseStory(flight([wrappedStory, title, foreign]), 'https://whytoon.com/content/mia');
      expect(chapters, hasLength(44));
      expect(chapters.first.storyName, 'Mia Title');
      expect(chapters.first.url, 'https://whytoon.com/content/mia/1');
      expect(chapters.last.url, 'https://whytoon.com/content/mia/44');

      final reader = {
        'slug': 'mia',
        'no': 1,
        'data': {
          'images': ['content/mia/1/1.webp'],
        },
      };
      final wrappedReader = '46:{"tree":\$undefined,"children":[${jsonEncode([reader])}]}';
      expect(whyToon.parseImages(flight([wrappedReader]), 'https://whytoon.com/content/mia/1'), [
        'https://storage.whytoon.com/content/mia/1/1.webp',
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
      expect(connection.sentHeaders['User-Agent'], 'Panelist/0.2.2 (Android)');
      expect(connection.disconnected, isTrue);
    });
    test('accepts old Go-Manga redirect to new host', () async {
      var opens = 0;
      final page = await StoryPageFetcher((uri) {
        opens++;
        if (uri.host == 'www.go-manga.com') {
          return FakeConnection(301, headers: {'location': 'https://www.go-mangax.com/99-wooden-stick/'});
        }
        return FakeConnection(200, headers: {'content-type': 'text/html'}, body: utf8.encode('ok'));
      }).fetch(Uri.parse('https://www.go-manga.com/99-wooden-stick/'), checkActive: () {});
      expect(page.finalUrl, 'https://www.go-mangax.com/99-wooden-stick/');
      expect(page.html, 'ok');
      expect(opens, 2);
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
              'result': 'ok',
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
      expect(result.releases.first.language, 'en');
      expect(requests.any((it) => it.contains('offset=6')), isTrue);
      for (final request in requests.where((it) => it.contains('/feed?'))) {
        expect(request, isNot(contains('includeEmptyPages')));
        expect(request, isNot(contains('includeExternalUrl')));
        expect(request, contains('translatedLanguage%5B%5D=en'));
      }
      final spanish = await catalog.fetch('https://mangadex.org/title/$mangaId/slug', language: 'es');
      expect(spanish.releases.map((it) => it.title), ['spanish']);
      expect(spanish.releases.single.language, 'es');
      expect(requests.last, contains('translatedLanguage%5B%5D=es'));
      await expectLater(catalog.fetch('https://evil.example/title/$mangaId'), throwsA(isA<MangaDexCatalogException>()));
    });

    test('search supports English, Japanese and alternative titles and dedupes hits', () async {
      const heroId = '11111111-1111-4111-8111-111111111111';
      const soloId = '22222222-2222-4222-8222-222222222222';
      const jpId = '33333333-3333-4333-8333-333333333333';
      final requests = <Uri>[];
      final catalog = MangaDexCatalog(
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        openConnection: (url) {
          requests.add(url);
          final body = {
            'result': 'ok',
            'data': [
              {
                'id': heroId,
                'attributes': {
                  'title': {'ja-ro': 'Boku no Hero Academia'},
                  'altTitles': [
                    {'ja': '僕のヒーローアカデミア'},
                    {'en': 'My Hero Academia'},
                  ],
                  'description': {'en': 'Hero description'},
                },
                'relationships': [
                  {
                    'type': 'cover_art',
                    'attributes': {'fileName': 'hero.jpg'},
                  },
                ],
              },
              {
                'id': heroId,
                'attributes': {
                  'title': {'en': 'Duplicate hero'},
                },
              },
              {
                'id': soloId,
                'attributes': {
                  'title': {'ko-ro': 'Na Honjaman Level-Up'},
                  'altTitles': [
                    {'en': 'Solo Leveling'},
                  ],
                },
              },
              {
                'id': jpId,
                'attributes': {
                  'title': {'ja': 'ワンピース'},
                },
              },
              {
                'id': 'not-a-uuid',
                'attributes': {
                  'title': {'en': 'Ignored'},
                },
              },
              {
                'id': '44444444-4444-4444-8444-444444444444',
                'attributes': 'broken',
              },
            ],
          };
          return FakeConnection(200, body: utf8.encode(jsonEncode(body)));
        },
      );

      final english = await catalog.search('  My Hero Academia  ');
      expect(english.results.map((it) => it.id), [heroId, soloId, jpId]);
      expect(english.results.map((it) => it.title), ['My Hero Academia', 'Solo Leveling', 'ワンピース']);
      expect(english.results.first.coverUrl, 'https://uploads.mangadex.org/covers/$heroId/hero.jpg.512.jpg');
      expect(english.results.first.description, 'Hero description');
      expect(english.offset, 0);
      expect(english.limit, 30);
      expect(english.nextOffset, 6);
      expect(english.total, isNull);
      expect(english.hasMore, isFalse);
      final query = requests.last.queryParameters;
      expect(query['title'], 'My Hero Academia');
      expect(query['availableTranslatedLanguage[]'], 'en');
      expect(query['hasAvailableChapters'], 'true');
      expect(query['order[followedCount]'], 'desc');

      await catalog.search('僕のヒーローアカデミア');
      expect(requests.last.queryParameters['title'], '僕のヒーローアカデミア');
      expect(requests.last.queryParameters['order[followedCount]'], 'desc');

      await catalog.search('   ');
      expect(requests.last.queryParameters.containsKey('title'), isFalse);
      expect(requests.last.queryParameters['order[followedCount]'], 'desc');
    });

    test('chapter feed handles many pages, duplicate pages, groups and incomplete responses', () async {
      const mangaId = '58e7285c-c8ea-4161-97ca-3fad43bfdc1b';
      var id = 0;
      Map<String, Object?> chapter(
        String? number,
        String title, {
        String language = 'en',
        int pages = 1,
        String? externalUrl,
        String at = '2025-01-01T00:00:00Z',
        List<String> groups = const ['Group A'],
      }) => {
        'id': '00000000-0000-0000-0000-${(++id).toString().padLeft(12, '0')}',
        'attributes': {
          'chapter': ?number,
          'title': title,
          'translatedLanguage': language,
          'pages': pages,
          'externalUrl': ?externalUrl,
          'readableAt': at,
          'updatedAt': at,
        },
        'relationships': [
          for (final group in groups)
            {
              'type': 'scanlation_group',
              'id': group.hashCode,
              'attributes': {'name': group},
            },
        ],
      };
      Map<String, Object?> metadata() => {
        'result': 'ok',
        'data': {
          'attributes': {
            'title': {'en': 'Example'},
          },
        },
      };

      final pagesByOffset = <String, List<Map<String, Object?>>>{
        '0': [
          chapter('1', 'one', groups: ['Group A', 'Group B']),
          chapter('2', 'external', externalUrl: 'https://example.test/chapter/2'),
        ],
        '2': [
          chapter('3', 'three', language: 'es'),
          chapter('4', 'four', pages: 0),
        ],
        '4': [
          chapter('5', 'five'),
        ],
      };
      final requests = <Uri>[];
      final catalog = MangaDexCatalog(
        now: () => DateTime.utc(2026),
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        openConnection: (url) {
          requests.add(url);
          if (!url.path.endsWith('/feed')) {
            return FakeConnection(200, body: utf8.encode(jsonEncode(metadata())));
          }
          final offset = url.queryParameters['offset'] ?? '0';
          final page = pagesByOffset[offset] ?? const [];
          return FakeConnection(
            200,
            body: utf8.encode(jsonEncode({'result': 'ok', 'total': 5, 'data': page})),
          );
        },
      );
      final result = await catalog.fetch('https://mangadex.org/title/$mangaId');
      expect(result.releases.map((it) => it.title), ['one', 'five']);
      expect(result.releases.map((it) => it.chapter?.toPlainString()), ['1', '5']);
      expect(result.releases.first.groups, ['Group A', 'Group B']);
      expect(
        requests.where((it) => it.path.endsWith('/feed')).map((it) => it.queryParameters['offset']),
        ['0', '2', '4'],
      );

      // Missing total: keep paging until the API returns an empty page.
      final noTotalRequests = <Uri>[];
      final noTotal = MangaDexCatalog(
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        openConnection: (url) {
          noTotalRequests.add(url);
          if (!url.path.endsWith('/feed')) {
            return FakeConnection(200, body: utf8.encode(jsonEncode(metadata())));
          }
          final offset = url.queryParameters['offset'] ?? '0';
          final page = offset == '0'
              ? [chapter('10', 'ten')]
              : offset == '1'
              ? [chapter('11', 'eleven')]
              : const <Object>[];
          return FakeConnection(200, body: utf8.encode(jsonEncode({'result': 'ok', 'data': page})));
        },
      );
      final noTotalResult = await noTotal.fetch('https://mangadex.org/title/$mangaId');
      expect(noTotalResult.releases.map((it) => it.title), ['ten', 'eleven']);
      expect(
        noTotalRequests.where((it) => it.path.endsWith('/feed')).map((it) => it.queryParameters['offset']),
        ['0', '1', '2'],
      );

      // A server that repeats the same page cannot loop forever.
      final repeatedChapter = chapter('12', 'twelve');
      final repeatedRequests = <Uri>[];
      final repeated = MangaDexCatalog(
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        retryDelay: (_) async {},
        openConnection: (url) {
          repeatedRequests.add(url);
          if (!url.path.endsWith('/feed')) {
            return FakeConnection(200, body: utf8.encode(jsonEncode(metadata())));
          }
          return FakeConnection(200, body: utf8.encode(jsonEncode({'result': 'ok', 'data': [repeatedChapter]})));
        },
      );
      await expectLater(
        repeated.fetch('https://mangadex.org/title/$mangaId'),
        throwsA(isA<MangaDexCatalogException>().having((it) => it.message, 'message', contains('repeated'))),
      );
      expect(repeatedRequests.where((it) => it.path.endsWith('/feed')).length, 4);

      // Incomplete response: total claims more but the next page is missing.
      final incompleteRequests = <Uri>[];
      final incomplete = MangaDexCatalog(
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        retryDelay: (_) async {},
        openConnection: (url) {
          incompleteRequests.add(url);
          if (!url.path.endsWith('/feed')) {
            return FakeConnection(200, body: utf8.encode(jsonEncode(metadata())));
          }
          final offset = url.queryParameters['offset'] ?? '0';
          return FakeConnection(
            200,
            body: utf8.encode(jsonEncode({
              'result': 'ok',
              'total': 10,
              'data': offset == '0' ? [chapter('13', 'thirteen')] : const [],
            })),
          );
        },
      );
      await expectLater(
        incomplete.fetch('https://mangadex.org/title/$mangaId'),
        throwsA(isA<MangaDexCatalogException>().having((it) => it.message, 'message', contains('incomplete'))),
      );
      expect(incompleteRequests.where((it) => it.path.endsWith('/feed')).length, 4);
    });

    test('search paginates with offset, total and the selected language', () async {
      const firstId = '11111111-1111-4111-8111-111111111111';
      const secondId = '22222222-2222-4222-8222-222222222222';
      const thirdId = '33333333-3333-4333-8333-333333333333';
      final requests = <Uri>[];
      final catalog = MangaDexCatalog(
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        openConnection: (url) {
          requests.add(url);
          final offset = url.queryParameters['offset'];
          final body = offset == '30'
              ? {
                  'result': 'ok',
                  'total': 33,
                  'limit': 30,
                  'offset': 30,
                  'data': [
                    {
                      'id': firstId,
                      'attributes': {'title': {'en': 'First'}},
                    },
                    {
                      'id': secondId,
                      'attributes': {'title': {'en': 'Second'}},
                    },
                  ],
                }
              : {
                  'result': 'ok',
                  'total': 33,
                  'limit': 30,
                  'offset': 32,
                  'data': [
                    {
                      'id': thirdId,
                      'attributes': {'title': {'en': 'Third'}},
                    },
                  ],
                };
          return FakeConnection(200, body: utf8.encode(jsonEncode(body)));
        },
      );

      final page = await catalog.search('hero', language: 'ja', offset: 30);
      expect(page.results.map((it) => it.title), ['First', 'Second']);
      expect(page.offset, 30);
      expect(page.limit, 30);
      expect(page.total, 33);
      expect(page.nextOffset, 32);
      expect(page.hasMore, isTrue);
      final query = requests.last.queryParameters;
      expect(query['availableTranslatedLanguage[]'], 'ja');
      expect(query['offset'], '30');
      expect(query['limit'], '30');
      expect(query['title'], 'hero');
      expect(query['order[followedCount]'], 'desc');

      final last = await catalog.search('hero', language: 'ja', offset: 32);
      expect(last.results.map((it) => it.title), ['Third']);
      expect(last.nextOffset, 33);
      expect(last.hasMore, isFalse);
      expect(requests.last.queryParameters['availableTranslatedLanguage[]'], 'ja');
    });

    test('chapter feed retries transient failures and fails after exhausting attempts', () async {
      const mangaId = '58e7285c-c8ea-4161-97ca-3fad43bfdc1b';
      final delays = <Duration>[];
      var feedCalls = 0;
      final recovering = MangaDexCatalog(
        now: () => DateTime.utc(2026),
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        retryDelay: (delay) async => delays.add(delay),
        openConnection: (url) {
          if (!url.path.endsWith('/feed')) {
            return FakeConnection(200, body: utf8.encode(jsonEncode(_mdMetadata())));
          }
          feedCalls++;
          if (feedCalls == 1) return FakeConnection(503);
          return FakeConnection(
            200,
            body: utf8.encode(jsonEncode({
              'result': 'ok',
              'total': 1,
              'data': [_mdChapter('1', 'one')],
            })),
          );
        },
      );
      final recovered = await recovering.fetch('https://mangadex.org/title/$mangaId');
      expect(recovered.releases.map((it) => it.title), ['one']);
      expect(feedCalls, 2);
      expect(delays, [const Duration(milliseconds: 300)]);

      var exhaustedCalls = 0;
      final broken = MangaDexCatalog(
        now: () => DateTime.utc(2026),
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        retryDelay: (_) async {},
        openConnection: (url) {
          if (!url.path.endsWith('/feed')) {
            return FakeConnection(200, body: utf8.encode(jsonEncode(_mdMetadata())));
          }
          exhaustedCalls++;
          return FakeConnection(503);
        },
      );
      await expectLater(
        broken.fetch('https://mangadex.org/title/$mangaId'),
        throwsA(isA<MangaDexCatalogException>().having((it) => it.message, 'message', contains('HTTP 503'))),
      );
      expect(exhaustedCalls, 3);

      // result != ok is retried too, then fails clearly.
      var errorPageCalls = 0;
      final errorPage = MangaDexCatalog(
        now: () => DateTime.utc(2026),
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        retryDelay: (_) async {},
        openConnection: (url) {
          if (!url.path.endsWith('/feed')) {
            return FakeConnection(200, body: utf8.encode(jsonEncode(_mdMetadata())));
          }
          errorPageCalls++;
          return FakeConnection(
            200,
            body: utf8.encode(jsonEncode({'result': 'error', 'data': const []})),
          );
        },
      );
      await expectLater(
        errorPage.fetch('https://mangadex.org/title/$mangaId'),
        throwsA(isA<MangaDexCatalogException>()),
      );
      expect(errorPageCalls, 3);
    });

    test('chapter feed preserves rate-limit cooldown without retrying 429', () async {
      const mangaId = '58e7285c-c8ea-4161-97ca-3fad43bfdc1b';
      var feedCalls = 0;
      var now = 0;
      final slept = <int>[];
      final rateLimits = MangaDexRateLimits(
        nowMillis: () => now,
        sleep: (millis) async {
          slept.add(millis);
          now += millis;
        },
      );
      final catalog = MangaDexCatalog(
        now: () => DateTime.utc(2026),
        rateLimits: rateLimits,
        retryDelay: (_) async {},
        openConnection: (url) {
          if (!url.path.endsWith('/feed')) {
            return FakeConnection(200, body: utf8.encode(jsonEncode(_mdMetadata())));
          }
          feedCalls++;
          return FakeConnection(429, headers: const {'x-ratelimit-retry-after': '4900'});
        },
      );
      await expectLater(
        catalog.fetch('https://mangadex.org/title/$mangaId'),
        throwsA(isA<MangaDexCatalogException>().having((it) => it.message, 'message', contains('rate limited'))),
      );
      expect(feedCalls, 1);
      expect(slept, isNotEmpty);
      // The cooldown from the 429 stays in force for the next API request.
      slept.clear();
      final next = MangaDexCatalog(
        rateLimits: rateLimits,
        openConnection: (url) {
          expect(now, greaterThanOrEqualTo(4900 * 1000));
          return FakeConnection(200, body: utf8.encode(jsonEncode({'result': 'ok', 'data': const []})));
        },
      );
      await next.search('after cooldown');
      expect(slept, isNotEmpty);
      expect(now, greaterThanOrEqualTo(4900 * 1000));
    });

    test('catalog reports rate limits and malformed feeds clearly', () async {
      final limited = MangaDexCatalog(
        rateLimits: MangaDexRateLimits(nowMillis: () => 0, sleep: (_) async {}),
        openConnection: (_) => FakeConnection(
          429,
          headers: const {'x-ratelimit-retry-after': '900'},
        ),
      );
      await expectLater(
        limited.search('one piece'),
        throwsA(isA<MangaDexCatalogException>().having((it) => it.message, 'message', contains('rate limited'))),
      );

      const mangaId = '58e7285c-c8ea-4161-97ca-3fad43bfdc1b';
      final malformed = MangaDexCatalog(
        now: () => DateTime.utc(2026),
        rateLimits: MangaDexRateLimits(sleep: (_) async {}),
        retryDelay: (_) async {},
        openConnection: (url) {
          final body = url.path.endsWith('/feed')
              ? {'result': 'ok', 'data': 'not-a-list'}
              : _mdMetadata();
          return FakeConnection(200, body: utf8.encode(jsonEncode(body)));
        },
      );
      await expectLater(
        malformed.fetch('https://mangadex.org/title/$mangaId'),
        throwsA(isA<MangaDexCatalogException>()),
      );
    });
  });
}
