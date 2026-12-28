import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/app_controller.dart';
import 'package:panelist/src/async_mutex.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/chapter_number.dart';
import 'package:panelist/src/download_queue.dart';
import 'package:panelist/src/failures.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_availability.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/library/local_library.dart';
import 'package:panelist/src/library/website_links.dart';
import 'package:panelist/src/manga_dex_language.dart';
import 'package:panelist/src/manga_site_catalog.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:panelist/src/ui/library_screen.dart';
import 'package:panelist/src/ui/series_screen.dart';
import 'package:panelist/src/ui/theme.dart';
import 'package:panelist/src/ui/website_link_screen.dart';
import 'package:path/path.dart' as p;

class _FakeScheduler implements SchedulingBackend {
  @override
  int get sdkInt => 34;

  @override
  Future<void> cancel(SchedulerBranch branch, String identity, String batchId) async {}

  @override
  String newIdentity(SchedulerBranch branch, String batchId) => 'id';

  @override
  Future<SchedulerObservation> query(SchedulerBranch branch, String identity, String batchId) async => const Absent();

  @override
  Future<bool> submit(SchedulerBranch branch, String identity, String batchId) async => true;
}

class _FakeRunner extends BatchRunner {
  @override
  Future<BatchRunResult> run(BatchManifest manifest, BatchCancellation cancellation, BatchProgress progress) async =>
      const BatchRunComplete();
}

class _FakeCatalog extends Catalog {
  _FakeCatalog({this.fetchHandler});

  Future<Series> Function(String url)? fetchHandler;
  final fetched = <String>[];
  final discovered = <String>[];

  @override
  Future<DiscoverPage> discover(
    DiscoverSource source,
    String query, {
    MangaDexLanguage language = MangaDexLanguage.english,
    int offset = 0,
  }) async {
    discovered.add(query);
    return (
      results: <DiscoverHit>[(url: _mdTitle, title: 'One Piece Official', coverUrl: null)],
      nextOffset: 1,
      hasMore: false,
    );
  }

  @override
  Future<Series> fetch(String url, {MangaDexLanguage language = MangaDexLanguage.english}) async {
    fetched.add(url);
    final handler = fetchHandler;
    if (handler == null) throw const IoFailure('No fake website response.');
    return handler(url);
  }
}

const _mdTitle = 'https://mangadex.org/title/11111111-1111-4111-8111-111111111111';
const _mdTitleB = 'https://mangadex.org/title/22222222-2222-4222-8222-222222222222';
const _localUrl = 'local://manga/local-story';

MangaChapter _mdChapter(String id, num number, {String? title}) => MangaChapter(
  title: title ?? 'Chapter $number',
  url: 'https://mangadex.org/chapter/$id',
  number: ChapterNumber.tryParse('$number'),
  mangaDexChapterId: id,
);

MangaChapter _localChapter(num number, {String? title, String? url}) => MangaChapter(
  title: title ?? 'Chapter $number',
  url: url ?? 'local://chapter/$number',
  number: ChapterNumber.tryParse('$number'),
);

Series _remoteFetched(String url, {required String title, required List<MangaChapter> chapters}) =>
    Series(url: url, title: title, chapters: chapters);

Series _localSeries({
  String url = _localUrl,
  String title = 'One Piece',
  List<MangaChapter>? chapters,
  Map<String, Download>? downloads,
}) => Series(
  url: url,
  title: title,
  chapters: chapters ?? [_localChapter(1), _localChapter(2), _localChapter(3)],
  downloads: downloads ?? {'local://chapter/1': (uri: 'content://tree/doc/1', name: 'Chapter 1.cbz')},
  saved: true,
);

AppController _controller(
  Directory temp,
  Library library,
  _FakeCatalog catalog, {
  Future<({String uri, String name, String? mime})?> Function()? pickImage,
}) => AppController(
  queue: DownloadQueue(
    Directory(p.join(temp.path, 'batches')),
    (slot, store, root) => SchedulingCoordinator(store, _FakeScheduler(), (_) async => true, _FakeRunner()),
  ),
  gate: Gate(() => 2),
  folderLock: AsyncMutex(),
  library: library,
  catalog: catalog,
  pages: ChapterPages(
    Directory(p.join(temp.path, 'reader')),
    copyDocument: (_, _) async {},
    renderPdf: (_, _) async => [],
  ),
  localLibrary: LocalLibrary(
    list: (_, _) async => const [],
    copyDocument: (_, _) async {},
    coverCache: Directory(p.join(temp.path, 'local-covers')),
  ),
  hasFolderAccess: (_) async => true,
  pickFolder: () async => null,
  pickImage: pickImage ?? () async => null,
  coverDirectory: Directory(p.join(temp.path, 'files', 'covers')),
  saveCoverToDownloads: (_, _) async => 'Downloads/cover.jpg',
  imageBounds: (_) async => (width: 2, height: 2),
  requestNotifications: () async => true,
  renameDocument: (_, _) async => null,
  deleteDocument: (_) async {},
  pageSizes: (paths) async => [for (final _ in paths) (ratio: 0.5, sourceWidth: 0, sourceHeight: 0)],
);

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist-links'));
  tearDown(() => temp.deleteSync(recursive: true));

  Library newLibrary() => Library(File(p.join(temp.path, 'library.json')));

  group('stable identity and persistence', () {
    test('migrates a missing library ID, persists it, and survives reload', () async {
      final file = File(p.join(temp.path, 'legacy.json'));
      file.writeAsStringSync(
        jsonEncode({
          'series': [
            {
              'url': 'https://go-manga.com/story',
              'title': 'Legacy',
              'chapters': <Object>[],
              'folders': <Object>[],
              'downloads': <String, Object>{},
              'pages': <String, Object>{},
              'read': <String>[],
            },
          ],
        }),
      );
      final migrated = Library(file);
      final id = migrated.series['https://go-manga.com/story']!.libraryId;
      expect(id, isNotEmpty);
      await migrated.flush();
      final reopened = Library(file);
      expect(reopened.series['https://go-manga.com/story']!.libraryId, id);
    });

    test('local rescan keeps the library ID, link, and manual marks', () async {
      final library = newLibrary();
      final old = _localSeries();
      old.websiteLink = WebsiteLink(
        source: 'mangaDex',
        storyId: '11111111-1111-4111-8111-111111111111',
        url: _mdTitle,
        title: 'One Piece Official',
        language: 'en',
        linkedAt: 1,
        updatedAt: 2,
        lastCheckedAt: 3,
        chapters: const [
          WebsiteChapter(
            chapterId: '11111111-1111-4111-8111-111111111111',
            url: 'https://mangadex.org/chapter/a',
            title: 'Chapter 1',
          ),
        ],
      );
      final mark = ManualChapterMark(
        libraryId: old.libraryId,
        source: 'mangaDex',
        storyId: old.websiteLink!.storyId,
        chapterId: old.websiteLink!.chapters.single.chapterId,
        url: old.websiteLink!.chapters.single.url,
        title: 'Chapter 1',
        markedAt: 4,
      );
      old.manualChapters[mark.key] = mark;
      library.series[_localUrl] = old;
      const movedUrl = 'local://manga/renamed-folder';
      final fresh = _localSeries(
        url: movedUrl,
        chapters: [
          _localChapter(1, url: 'local://chapter/new-1'),
          _localChapter(2, url: 'local://chapter/new-2'),
          _localChapter(3, url: 'local://chapter/new-3'),
        ],
        downloads: {'local://chapter/new-1': (uri: 'content://tree/doc/new-1', name: 'Chapter 1.cbz')},
      );
      await library.replaceLocalSeries([fresh]);
      final kept = library.series[movedUrl]!;
      expect(kept.libraryId, old.libraryId);
      expect(kept.websiteLink?.storyId, old.websiteLink!.storyId);
      expect(kept.manualChapters.keys, contains(mark.key));
      expect(currentLinkMarks(kept).map((it) => it.chapterId), [mark.chapterId]);
      expect(
        chapterAvailability(kept).singleWhere((it) => it.websiteChapter?.chapterId == mark.chapterId).manuallyMarked,
        isTrue,
      );
    });

    test('marks are scoped to the immutable library ID, not a mutable story URL', () {
      final sharedLink = WebsiteLink(
        source: 'mangaDex',
        storyId: '11111111-1111-4111-8111-111111111111',
        url: _mdTitle,
        title: 'One Piece Official',
        language: 'en',
        linkedAt: 1,
        updatedAt: 2,
        lastCheckedAt: 3,
        chapters: const [
          WebsiteChapter(
            chapterId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
            url: 'https://mangadex.org/chapter/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
            title: 'Chapter 1',
          ),
        ],
      );
      final marked = _localSeries()..websiteLink = sharedLink;
      final mark = ManualChapterMark(
        libraryId: marked.libraryId,
        source: 'mangaDex',
        storyId: sharedLink.storyId,
        chapterId: sharedLink.chapters.single.chapterId,
        url: sharedLink.chapters.single.url,
        title: sharedLink.chapters.single.title,
        markedAt: 4,
      );
      marked.manualChapters[mark.key] = mark;
      // Same chapter and story URL on a different library story must not inherit the mark.
      final other = _localSeries(url: 'local://manga/other')..websiteLink = sharedLink;
      expect(chapterAvailability(marked).where((it) => it.manuallyMarked), hasLength(1));
      expect(chapterAvailability(other).where((it) => it.manuallyMarked), isEmpty);
      expect(currentLinkMarks(other), isEmpty);
    });
  });

  group('website linking and manual marks', () {
    test('linking is not marking; marks save, unmark, persist, and keep files', () async {
      final library = newLibrary();
      final local = _localSeries();
      library.series[_localUrl] = local;
      final catalog = _FakeCatalog(
        fetchHandler: (_) async => _remoteFetched(
          _mdTitle,
          title: 'One Piece Official',
          chapters: [
            _mdChapter('11111111-1111-4111-8111-111111111111', 1),
            _mdChapter('22222222-2222-4222-8222-222222222222', 2),
            _mdChapter('33333333-3333-4333-8333-333333333333', 3),
          ],
        ),
      );
      final controller = _controller(temp, library, catalog);

      expect(await controller.linkWebsite(_localUrl, _mdTitle), isTrue);
      expect(library.series[_localUrl]!.websiteLink!.chapters, hasLength(3));
      expect(library.series[_localUrl]!.manualChapters, isEmpty);
      var rows = chapterAvailability(library.series[_localUrl]!);
      expect(rows, hasLength(3));
      expect(rows.where((it) => it.downloaded), hasLength(1));
      expect(rows.where((it) => it.manuallyMarked), isEmpty);

      expect(
        await controller.saveManualChapterMarks(_localUrl, {
          '22222222-2222-4222-8222-222222222222',
          '33333333-3333-4333-8333-333333333333',
        }),
        isTrue,
      );
      rows = chapterAvailability(library.series[_localUrl]!);
      expect(rows.where((it) => it.manuallyMarked), hasLength(2));
      expect(rows.where((it) => it.downloaded), hasLength(3));
      expect(rows[1].fileAvailable, isFalse);
      expect(rows[1].manuallyMarked, isTrue);
      expect(library.series[_localUrl]!.downloads, hasLength(1));

      expect(await controller.saveManualChapterMarks(_localUrl, {'22222222-2222-4222-8222-222222222222'}), isTrue);
      rows = chapterAvailability(library.series[_localUrl]!);
      expect(rows.where((it) => it.downloaded), hasLength(2));
      expect(rows[2].manuallyMarked, isFalse);
      expect(library.series[_localUrl]!.downloads, hasLength(1));

      await library.flush();
      // Cache is disposable; marks live in the library file.
      for (final name in ['reader', 'files', 'local-covers']) {
        final cache = Directory(p.join(temp.path, name));
        if (cache.existsSync()) cache.deleteSync(recursive: true);
      }
      final reopened = Library(File(p.join(temp.path, 'library.json')));
      final saved = reopened.series[_localUrl]!;
      expect(saved.websiteLink?.chapters, hasLength(3));
      expect(saved.manualChapters, hasLength(1));
      expect(saved.downloads, hasLength(1));
      rows = chapterAvailability(saved);
      expect(rows.where((it) => it.downloaded), hasLength(2));
    });

    test('stable chapter IDs merge even when titles and numbers differ', () async {
      final library = newLibrary();
      final remote = Series(
        url: _mdTitle,
        title: 'One Piece',
        chapters: [_mdChapter('11111111-1111-4111-8111-111111111111', 99, title: 'Different title')],
      );
      library.series[_mdTitle] = remote;
      final catalog = _FakeCatalog(
        fetchHandler: (_) async => _remoteFetched(
          _mdTitle,
          title: 'One Piece Official',
          chapters: [_mdChapter('11111111-1111-4111-8111-111111111111', 1)],
        ),
      );
      final controller = _controller(temp, library, catalog);
      expect(await controller.linkWebsite(_mdTitle, _mdTitle), isTrue);
      var rows = chapterAvailability(remote);
      expect(rows, hasLength(1));
      expect(rows.single.websiteChapter?.chapterId, contains('11111111'));
      expect(await controller.saveManualChapterMarks(_mdTitle, {'11111111-1111-4111-8111-111111111111'}), isTrue);
      rows = chapterAvailability(remote);
      expect(rows, hasLength(1));
      expect(rows.single.manuallyMarked, isTrue);
    });

    test('canonical chapter URLs merge HTML source chapters', () async {
      final library = newLibrary();
      const storyUrl = 'https://go-manga.com/story';
      final remote = Series(
        url: storyUrl,
        title: 'One Piece',
        chapters: [
          MangaChapter(
            title: 'Different chapter title',
            url: 'https://GO-MANGA.com/chapter/1/#top',
            number: ChapterNumber.tryParse('99'),
          ),
        ],
      );
      library.series[storyUrl] = remote;
      final catalog = _FakeCatalog(
        fetchHandler: (_) async => _remoteFetched(
          'https://go-manga.com/story/',
          title: 'One Piece Official',
          chapters: [
            MangaChapter(
              title: 'Chapter 1',
              url: 'https://go-manga.com/chapter/1',
              number: ChapterNumber.tryParse('1'),
            ),
          ],
        ),
      );
      final controller = _controller(temp, library, catalog);
      expect(await controller.linkWebsite(storyUrl, 'https://go-manga.com/story/'), isTrue);
      final link = remote.websiteLink!;
      expect(link.storyId, storyUrl);
      expect(link.url, storyUrl);
      expect(link.chapters.single.chapterId, 'https://go-manga.com/chapter/1');
      final rows = chapterAvailability(remote);
      expect(rows, hasLength(1));
      expect(rows.single.chapter.url, 'https://GO-MANGA.com/chapter/1/#top');
      expect(rows.single.websiteChapter?.chapterId, 'https://go-manga.com/chapter/1');
    });

    test('number matching refuses ambiguity, volumes, and specials', () async {
      final library = newLibrary();
      final local = _localSeries(
        chapters: [
          _localChapter(5),
          _localChapter(5, title: 'Chapter 5 second release'),
          _localChapter(6, title: 'Vol 1 Chapter 6'),
          _localChapter(7.5),
          _localChapter(8, title: 'Special 8'),
        ],
        downloads: {},
      );
      library.series[_localUrl] = local;
      final catalog = _FakeCatalog(
        fetchHandler: (_) async => _remoteFetched(
          _mdTitle,
          title: 'One Piece Official',
          chapters: [
            _mdChapter('11111111-1111-4111-8111-111111111111', 5),
            _mdChapter('22222222-2222-4222-8222-222222222222', 6),
            _mdChapter('33333333-3333-4333-8333-333333333333', 7.5),
            _mdChapter('44444444-4444-4444-8444-444444444444', 8),
          ],
        ),
      );
      final controller = _controller(temp, library, catalog);
      await controller.linkWebsite(_localUrl, _mdTitle);
      final rows = chapterAvailability(local);
      // Only unambiguous decimal 7.5 merges. Duplicate 5, volume 6, and
      // special 8 remain separate website rows.
      expect(rows, hasLength(5 + 3));
      expect(rows.where((it) => it.websiteChapter?.chapterId.startsWith('33333333') ?? false), hasLength(1));
      expect(rows.where((it) => it.websiteChapter?.chapterId.startsWith('11111111') ?? false), hasLength(1));
      final duplicateBaseRows = rows.where(
        (it) => it.chapter.url.startsWith('local://') && it.chapter.title.startsWith('Chapter 5'),
      );
      expect(duplicateBaseRows, hasLength(2));
      expect(duplicateBaseRows.every((it) => !it.downloaded), isTrue);
    });

    test('refresh records only new chapters and keeps orphan marks', () async {
      final library = newLibrary();
      final local = _localSeries(chapters: [_localChapter(1)], downloads: {});
      library.series[_localUrl] = local;
      var chapters = [_mdChapter('11111111-1111-4111-8111-111111111111', 1)];
      final catalog = _FakeCatalog(
        fetchHandler: (_) async => _remoteFetched(_mdTitle, title: 'One Piece Official', chapters: chapters),
      );
      final controller = _controller(temp, library, catalog);
      expect(await controller.linkWebsite(_localUrl, _mdTitle), isTrue);
      expect(local.websiteLink!.newChapterIds, isEmpty);

      chapters = [...chapters, _mdChapter('22222222-2222-4222-8222-222222222222', 2)];
      expect(await controller.refreshWebsiteLink(_localUrl), isTrue);
      expect(local.websiteLink!.newChapterIds, ['22222222-2222-4222-8222-222222222222']);
      expect(local.manualChapters, isEmpty);

      chapters = [...chapters, _mdChapter('33333333-3333-4333-8333-333333333333', 3)];
      await controller.refreshWebsiteLink(_localUrl);
      expect(local.websiteLink!.newChapterIds, hasLength(2));
      expect(await controller.saveManualChapterMarks(_localUrl, {'22222222-2222-4222-8222-222222222222'}), isTrue);
      chapters = [chapters.first, chapters.last];
      await controller.refreshWebsiteLink(_localUrl);
      final rows = chapterAvailability(local);
      final orphan = rows.singleWhere((it) => it.websiteChapter?.chapterId == '22222222-2222-4222-8222-222222222222');
      expect(orphan.manuallyMarked, isTrue);
      expect(orphan.orphanMark, isTrue);
      expect(local.manualChapters, hasLength(1));

      await controller.acknowledgeWebsiteUpdates(_localUrl);
      expect(local.websiteLink!.newChapterIds, isEmpty);
    });

    test('manually marked base chapters are not queued for download', () async {
      final library = newLibrary();
      const storyUrl = 'https://go-manga.com/story';
      final remote = Series(
        url: storyUrl,
        title: 'One Piece',
        chapters: [
          MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/chapter/1', number: ChapterNumber.tryParse('1')),
          MangaChapter(title: 'Chapter 2', url: 'https://go-manga.com/chapter/2', number: ChapterNumber.tryParse('2')),
        ],
      );
      library.series[storyUrl] = remote;
      final catalog = _FakeCatalog(
        fetchHandler: (_) async => _remoteFetched(
          storyUrl,
          title: 'One Piece Official',
          chapters: [
            MangaChapter(
              title: 'Chapter 1',
              url: 'https://go-manga.com/chapter/1',
              number: ChapterNumber.tryParse('1'),
            ),
            MangaChapter(
              title: 'Chapter 2',
              url: 'https://go-manga.com/chapter/2',
              number: ChapterNumber.tryParse('2'),
            ),
          ],
        ),
      );
      final controller = _controller(temp, library, catalog);
      addTearDown(controller.dispose);
      expect(await controller.linkWebsite(storyUrl, storyUrl), isTrue);
      expect(await controller.saveManualChapterMarks(storyUrl, {'https://go-manga.com/chapter/1'}), isTrue);
      expect(manuallyMarkedChapterUrls(remote), {'https://go-manga.com/chapter/1'});

      expect(
        await controller.download(
          remote,
          remote.chapters,
          destination: (uri: 'content://tree/override', name: 'Override Folder'),
        ),
        isTrue,
      );
      final manifest = controller.queue.readAll().single;
      expect(manifest.chapters.map((it) => it.url), ['https://go-manga.com/chapter/2']);
    });

    test('failed link keeps the previous relationship; unlink/re-link keeps marks', () async {
      final library = newLibrary();
      final local = _localSeries(chapters: [_localChapter(1)], downloads: {});
      library.series[_localUrl] = local;
      var fail = false;
      final catalog = _FakeCatalog(
        fetchHandler: (url) async {
          if (fail) throw const IoFailure('offline');
          final chapters = [
            _mdChapter(
              url == _mdTitle ? '11111111-1111-4111-8111-111111111111' : '22222222-2222-4222-8222-222222222222',
              1,
            ),
          ];
          return _remoteFetched(url, title: url == _mdTitle ? 'One Piece A' : 'One Piece B', chapters: chapters);
        },
      );
      final controller = _controller(temp, library, catalog);
      await controller.linkWebsite(_localUrl, _mdTitle);
      final originalId = local.websiteLink!.storyId;
      await controller.saveManualChapterMarks(_localUrl, {'11111111-1111-4111-8111-111111111111'});
      final markKey = local.manualChapters.keys.single;

      fail = true;
      expect(await controller.linkWebsite(_localUrl, _mdTitleB), isFalse);
      expect(local.websiteLink!.storyId, originalId);
      expect(local.manualChapters, contains(markKey));
      expect(chapterAvailability(local).single.manuallyMarked, isTrue);

      fail = false;
      expect(await controller.unlinkWebsite(_localUrl), isTrue);
      expect(local.websiteLink, isNull);
      expect(local.manualChapters, contains(markKey));
      expect(local.downloads, isEmpty);

      expect(await controller.linkWebsite(_localUrl, _mdTitle), isTrue);
      expect(chapterAvailability(local).single.manuallyMarked, isTrue);

      expect(await controller.linkWebsite(_localUrl, _mdTitleB), isTrue);
      expect(local.websiteLink!.storyId, isNot(originalId));
      await controller.saveManualChapterMarks(_localUrl, {});
      expect(local.manualChapters, contains(markKey));

      await controller.linkWebsite(_localUrl, _mdTitle);
      expect(chapterAvailability(local).single.manuallyMarked, isTrue);
    });
  });

  group('Library context menu', () {
    testWidgets('long press shows exactly three actions, outside/back dismiss, tap opens', (tester) async {
      final catalog = _FakeCatalog();
      final library = newLibrary();
      library.series[_localUrl] = _localSeries();
      final controller = _controller(temp, library, catalog);
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme,
          home: LibraryScreen(controller, onDiscover: () {}),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.text('One Piece'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-story-menu')), findsOneWidget);
      expect(find.text('Link Website'), findsOneWidget);
      expect(find.text('Rename'), findsOneWidget);
      expect(find.text('Change Cover'), findsOneWidget);
      expect(find.byType(SeriesScreen), findsNothing);

      await tester.tapAt(const Offset(400, 40));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-story-menu')), findsNothing);

      await tester.longPress(find.text('One Piece'));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-story-menu')), findsNothing);

      await tester.tap(find.text('One Piece'));
      await tester.pumpAndSettle();
      expect(find.text('One Piece'), findsWidgets);
      expect(find.textContaining('chapters'), findsWidgets);
    });

    testWidgets('Rename uses the existing dialog and Change Cover uses the existing picker', (tester) async {
      var picks = 0;
      final catalog = _FakeCatalog();
      final library = newLibrary();
      library.series[_localUrl] = _localSeries();
      final controller = _controller(
        temp,
        library,
        catalog,
        pickImage: () async {
          picks++;
          return null;
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme,
          home: LibraryScreen(controller, onDiscover: () {}),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.text('One Piece'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rename'));
      await tester.pumpAndSettle();
      expect(find.text('Rename story'), findsOneWidget);
      expect(find.text('One Piece'), findsWidgets);
      await tester.enterText(find.byType(TextField), 'New Title');
      await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
      await tester.pumpAndSettle();
      expect(controller.library.series[_localUrl]!.title, 'New Title');
      expect(find.text('New Title'), findsOneWidget);

      await tester.longPress(find.text('New Title'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Change Cover'));
      await tester.pumpAndSettle();
      expect(picks, 1);
      expect(find.byKey(const ValueKey('library-story-menu')), findsNothing);
    });

    testWidgets('Link Website reuses Discover, confirms, marks multiple chapters, and persists', (tester) async {
      final library = newLibrary();
      library.series[_localUrl] = _localSeries();
      final catalog = _FakeCatalog(
        fetchHandler: (_) async => _remoteFetched(
          _mdTitle,
          title: 'One Piece Official',
          chapters: [
            _mdChapter('11111111-1111-4111-8111-111111111111', 1),
            _mdChapter('22222222-2222-4222-8222-222222222222', 2),
            _mdChapter('33333333-3333-4333-8333-333333333333', 3),
          ],
        ),
      );
      final controller = _controller(temp, library, catalog);
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme,
          home: LibraryScreen(controller, onDiscover: () {}),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.text('One Piece'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Link Website'));
      await tester.pumpAndSettle();
      expect(catalog.discovered, ['One Piece']);
      expect(find.text('For One Piece'), findsOneWidget);
      expect(find.text('One Piece Official'), findsOneWidget);

      await tester.tap(find.text('One Piece Official'));
      await tester.pumpAndSettle();
      expect(find.text('Link this website?'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('confirm-link-website')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pumpAndSettle();
      expect(catalog.fetched, [_mdTitle]);
      expect(find.text('Linked Website'), findsOneWidget);
      expect(controller.library.series[_localUrl]!.manualChapters, isEmpty);

      final second = find.byKey(const ValueKey('linked-chapter-22222222-2222-4222-8222-222222222222'));
      final third = find.byKey(const ValueKey('linked-chapter-33333333-3333-4333-8333-333333333333'));
      await tester.tap(find.descendant(of: second, matching: find.byType(Checkbox)));
      await tester.pump();
      await tester.tap(find.descendant(of: third, matching: find.byType(Checkbox)));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('save-manual-chapters')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pumpAndSettle();
      final series = controller.library.series[_localUrl]!;
      expect(series.manualChapters, hasLength(2));
      expect(series.downloads, hasLength(1));
      expect(series.websiteLink!.chapters, hasLength(3));

      await tester.tap(find.descendant(of: third, matching: find.byType(Checkbox)));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('save-manual-chapters')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pumpAndSettle();
      expect(series.manualChapters, hasLength(1));
      await tester.runAsync(library.flush);
      final reopened = Library(File(p.join(temp.path, 'library.json')));
      expect(reopened.series[_localUrl]!.manualChapters, hasLength(1));

      // Back to Library, then the normal story row shows the combined status.
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('One Piece'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Marked manually'), findsOneWidget);
    });
  });

  group('Linked website manager', () {
    testWidgets('refreshes, marks new chapters seen, changes website, and unlinks', (tester) async {
      final library = newLibrary();
      final local = _localSeries(chapters: [_localChapter(1)], downloads: {});
      const initialChapterId = '11111111-1111-4111-8111-111111111111';
      WebsiteLink initialLink() => WebsiteLink(
        source: 'mangaDex',
        storyId: initialChapterId,
        url: _mdTitle,
        title: 'One Piece Official',
        language: 'en',
        linkedAt: 1,
        updatedAt: 1,
        lastCheckedAt: 1,
        chapters: [
          WebsiteChapter(
            chapterId: initialChapterId,
            url: 'https://mangadex.org/chapter/$initialChapterId',
            title: 'Chapter 1',
          ),
        ],
      );
      local.websiteLink = initialLink();
      library.series[_localUrl] = local;
      var mdChapters = [_mdChapter(initialChapterId, 1)];
      const otherStory = 'https://go-manga.com/other-story';
      final catalog = _FakeCatalog(
        fetchHandler: (url) async {
          if (url == _mdTitle) {
            return _remoteFetched(_mdTitle, title: 'One Piece Official', chapters: mdChapters);
          }
          if (url == otherStory) {
            return _remoteFetched(
              otherStory,
              title: 'One Piece Other',
              chapters: [MangaChapter(title: 'Other Chapter 1', url: 'https://go-manga.com/other-1')],
            );
          }
          throw const IoFailure('offline');
        },
      );
      final controller = _controller(temp, library, catalog);
      addTearDown(controller.dispose);

      Future<void> settle() async {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
        await tester.pumpAndSettle();
      }

      Future<void> pumpRoute() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 400));
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => openLinkedWebsite(context, controller, _localUrl),
                child: const Text('Open linked website'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open linked website'));
      await tester.pumpAndSettle();
      expect(find.text('Linked Website'), findsOneWidget);
      expect(find.text('Chapter 1'), findsOneWidget);

      mdChapters = [...mdChapters, _mdChapter('22222222-2222-4222-8222-222222222222', 2)];
      await tester.tap(find.byKey(const ValueKey('refresh-linked-website')));
      await settle();
      expect(controller.library.series[_localUrl]!.websiteLink!.newChapterIds, [
        '22222222-2222-4222-8222-222222222222',
      ]);
      expect(find.text('Chapter 2'), findsOneWidget);
      expect(find.text('Mark 1 update seen'), findsOneWidget);
      expect(find.textContaining('New on website'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('seen-linked-updates')));
      await settle();
      expect(controller.library.series[_localUrl]!.websiteLink!.newChapterIds, isEmpty);
      expect(find.byKey(const ValueKey('seen-linked-updates')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('change-linked-website')));
      await pumpRoute();
      expect(find.text('Link Website'), findsOneWidget);
      await tester.enterText(find.byType(TextField), otherStory);
      await tester.tap(find.byTooltip('Go'));
      await pumpRoute();
      expect(find.text('Link this website?'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('confirm-link-website')));
      await settle();
      final changed = controller.library.series[_localUrl]!.websiteLink!;
      expect(changed.storyId, otherStory);
      expect(changed.source, 'goManga');
      expect(find.text('One Piece Other'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('unlink-website')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('confirm-unlink-website')));
      await settle();
      expect(controller.library.series[_localUrl]!.websiteLink, isNull);
      expect(find.text('Open linked website'), findsOneWidget);

      // A failed refresh reports the error and keeps the manager open.
      local.websiteLink = initialLink();
      await tester.tap(find.text('Open linked website'));
      await tester.pumpAndSettle();
      catalog.fetchHandler = (_) async => throw const IoFailure('offline');
      await tester.tap(find.byKey(const ValueKey('refresh-linked-website')));
      await settle();
      expect(find.text('Linked Website'), findsOneWidget);
      expect(controller.problem, contains('offline'));
    });
  });
}
