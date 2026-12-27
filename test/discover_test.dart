import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/app_controller.dart';
import 'package:panelist/src/async_mutex.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/download_queue.dart';
import 'package:panelist/src/failures.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/library/local_library.dart';
import 'package:panelist/src/manga_dex_language.dart';
import 'package:panelist/src/manga_site_catalog.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:panelist/src/ui/discover_screen.dart';
import 'package:panelist/src/ui/series_screen.dart';
import 'package:path/path.dart' as p;

class _FakeScheduler implements SchedulingBackend {
  @override
  int get sdkInt => 34;

  @override
  Future<void> cancel(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) async {}

  @override
  String newIdentity(SchedulerBranch branch, String batchId) => 'id';

  @override
  Future<SchedulerObservation> query(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) async => const Absent();

  @override
  Future<bool> submit(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) async => true;
}

class _FakeRunner extends BatchRunner {
  @override
  Future<BatchRunResult> run(
    BatchManifest manifest,
    BatchCancellation cancellation,
    BatchProgress progress,
  ) async => const BatchRunComplete();
}

typedef _SearchCall = ({
  DiscoverSource source,
  String query,
  MangaDexLanguage language,
  int offset,
});

class _FakeCatalog extends Catalog {
  _FakeCatalog(this.handler);

  final Future<DiscoverPage> Function(
    DiscoverSource source,
    String query,
    MangaDexLanguage language,
    int offset,
  )
  handler;
  final calls = <_SearchCall>[];
  final fetched = <String>[];

  @override
  Future<DiscoverPage> discover(
    DiscoverSource source,
    String query, {
    MangaDexLanguage language = MangaDexLanguage.english,
    int offset = 0,
  }) {
    calls.add((
      source: source,
      query: query,
      language: language,
      offset: offset,
    ));
    return handler(source, query, language, offset);
  }

  @override
  Future<Series> fetch(
    String url, {
    MangaDexLanguage language = MangaDexLanguage.english,
  }) async {
    fetched.add(url);
    return Series(url: url, title: 'Loaded', chapters: const []);
  }
}

AppController _controller(Directory temp, Library library, Catalog catalog) =>
    AppController(
      queue: DownloadQueue(
        Directory(p.join(temp.path, 'batches')),
        (slot, store, root) => SchedulingCoordinator(
          store,
          _FakeScheduler(),
          (_) async => true,
          _FakeRunner(),
        ),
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
        coverCache: Directory(p.join(temp.path, 'covers')),
      ),
      hasFolderAccess: (_) async => true,
      pickFolder: () async => null,
      pickImage: () async => null,
      coverDirectory: Directory(p.join(temp.path, 'covers')),
      saveCoverToDownloads: (_, _) async => 'Downloads/cover.jpg',
      imageBounds: (_) async => (width: 2, height: 2),
      requestNotifications: () async => true,
      renameDocument: (_, _) async => null,
      deleteDocument: (_) async {},
      pageSizes: (paths) async => [
        for (final _ in paths) (ratio: 0.5, sourceWidth: 0, sourceHeight: 0),
      ],
    );

DiscoverHit _hit(String url, String title) =>
    (url: url, title: title, coverUrl: null);

DiscoverPage _page({
  required List<DiscoverHit> results,
  required int nextOffset,
  required bool hasMore,
}) => (results: results, nextOffset: nextOffset, hasMore: hasMore);

void main() {
  testWidgets('Discover paginates, dedupes hits and resets for a new search', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(430, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final temp = Directory.systemTemp.createTempSync('panelist-discover');
    addTearDown(() => temp.deleteSync(recursive: true));
    final library = Library(File(p.join(temp.path, 'library.json')));
    final catalog = _FakeCatalog((source, query, language, offset) async {
      if (query == 'hero') {
        return _page(
          results: [_hit('https://mangadex.org/title/d', 'Hero D')],
          nextOffset: 1,
          hasMore: false,
        );
      }
      if (offset == 0) {
        return _page(
          results: [
            _hit('https://mangadex.org/title/a', 'Alpha'),
            _hit('https://mangadex.org/title/b', 'Beta'),
          ],
          nextOffset: 30,
          hasMore: true,
        );
      }
      return _page(
        results: [
          _hit('https://mangadex.org/title/b', 'Beta duplicate'),
          _hit('https://mangadex.org/title/c', 'Gamma'),
        ],
        nextOffset: 32,
        hasMore: false,
      );
    });
    final controller = _controller(temp, library, catalog);
    addTearDown(controller.dispose);

    await tester.pumpWidget(MaterialApp(home: DiscoverScreen(controller)));
    await tester.pumpAndSettle();

    expect(find.text('Popular on MangaDex'), findsOneWidget);
    expect(find.text('Alpha'), findsOneWidget);
    expect(find.text('Beta'), findsOneWidget);
    expect(find.text('Load more'), findsOneWidget);
    expect(find.textContaining('Links work for'), findsNothing);
    expect(
      find.byKey(const ValueKey('discover-source-mangaDex')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('discover-source-goManga')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('discover-source-upManga')),
      findsOneWidget,
    );
    expect(catalog.calls, [
      (
        source: DiscoverSource.mangaDex,
        query: '',
        language: MangaDexLanguage.english,
        offset: 0,
      ),
    ]);

    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    expect(catalog.calls, [
      (
        source: DiscoverSource.mangaDex,
        query: '',
        language: MangaDexLanguage.english,
        offset: 0,
      ),
      (
        source: DiscoverSource.mangaDex,
        query: '',
        language: MangaDexLanguage.english,
        offset: 30,
      ),
    ]);
    expect(find.text('Beta'), findsOneWidget);
    expect(find.text('Beta duplicate'), findsNothing);
    expect(find.text('Gamma'), findsOneWidget);
    expect(find.text('Load more'), findsNothing);

    await tester.enterText(find.byType(TextField), 'hero');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(catalog.calls.last, (
      source: DiscoverSource.mangaDex,
      query: 'hero',
      language: MangaDexLanguage.english,
      offset: 0,
    ));
    expect(find.text('Results for “hero”'), findsOneWidget);
    expect(find.text('Hero D'), findsOneWidget);
    expect(find.text('Alpha'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Discover retries failed load-more at the same offset and keeps language per search',
    (tester) async {
      tester.view.physicalSize = const Size(430, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final temp = Directory.systemTemp.createTempSync(
        'panelist-discover-retry',
      );
      addTearDown(() => temp.deleteSync(recursive: true));
      final library = Library(File(p.join(temp.path, 'library.json')))
        ..mangaDexLanguage = MangaDexLanguage.japanese;
      var failNextPage = true;
      final catalog = _FakeCatalog((source, query, language, offset) async {
        if (query == 'hero') {
          return _page(
            results: [_hit('https://mangadex.org/title/d', 'Hero D')],
            nextOffset: 1,
            hasMore: false,
          );
        }
        if (offset == 0) {
          return _page(
            results: [_hit('https://mangadex.org/title/a', 'Alpha')],
            nextOffset: 30,
            hasMore: true,
          );
        }
        if (failNextPage) {
          failNextPage = false;
          throw const IoFailure('offline');
        }
        return _page(
          results: [_hit('https://mangadex.org/title/b', 'Beta')],
          nextOffset: 31,
          hasMore: false,
        );
      });
      final controller = _controller(temp, library, catalog);
      addTearDown(controller.dispose);

      await tester.pumpWidget(MaterialApp(home: DiscoverScreen(controller)));
      await tester.pumpAndSettle();
      expect(catalog.calls, [
        (
          source: DiscoverSource.mangaDex,
          query: '',
          language: MangaDexLanguage.japanese,
          offset: 0,
        ),
      ]);
      expect(find.text('Alpha'), findsOneWidget);

      library.mangaDexLanguage = MangaDexLanguage.french;
      await tester.tap(find.text('Load more'));
      await tester.pumpAndSettle();
      expect(catalog.calls.last, (
        source: DiscoverSource.mangaDex,
        query: '',
        language: MangaDexLanguage.japanese,
        offset: 30,
      ));
      expect(find.text('offline'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Load more'), findsNothing);
      expect(find.text('Alpha'), findsOneWidget);

      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(catalog.calls.last, (
        source: DiscoverSource.mangaDex,
        query: '',
        language: MangaDexLanguage.japanese,
        offset: 30,
      ));
      expect(find.text('offline'), findsNothing);
      expect(find.text('Beta'), findsOneWidget);
      expect(find.text('Load more'), findsNothing);

      await tester.enterText(find.byType(TextField), 'hero');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(catalog.calls.last, (
        source: DiscoverSource.mangaDex,
        query: 'hero',
        language: MangaDexLanguage.french,
        offset: 0,
      ));
      expect(find.text('Hero D'), findsOneWidget);
      expect(find.text('Alpha'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Discover source slider switches between MangaDex, Go-Manga and Up-Manga',
    (tester) async {
      tester.view.physicalSize = const Size(430, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final temp = Directory.systemTemp.createTempSync(
        'panelist-discover-sources',
      );
      addTearDown(() => temp.deleteSync(recursive: true));
      final library = Library(File(p.join(temp.path, 'library.json')));
      final catalog = _FakeCatalog((source, query, language, offset) async {
        if (source == DiscoverSource.goManga && query.isEmpty) {
          return _page(
            results: [_hit('https://www.go-mangax.com/browse/', 'Go Browse')],
            nextOffset: 2,
            hasMore: false,
          );
        }
        if (source == DiscoverSource.goManga && query == 'hero') {
          return _page(
            results: [_hit('https://www.go-mangax.com/hero/', 'Go Hero')],
            nextOffset: 2,
            hasMore: false,
          );
        }
        if (source == DiscoverSource.upManga && query == 'hero') {
          return _page(
            results: [_hit('https://www.up-manga.com/hero/', 'Up Hero')],
            nextOffset: 2,
            hasMore: false,
          );
        }
        if (source == DiscoverSource.upManga && query == 'missing') {
          return _page(results: const [], nextOffset: 2, hasMore: false);
        }
        return _page(
          results: [_hit('https://mangadex.org/title/a', 'Dex Result')],
          nextOffset: 30,
          hasMore: false,
        );
      });
      final controller = _controller(temp, library, catalog);
      addTearDown(controller.dispose);

      await tester.pumpWidget(MaterialApp(home: DiscoverScreen(controller)));
      await tester.pumpAndSettle();
      expect(find.text('Popular on MangaDex'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).decoration?.hintText,
        'Search MangaDex or paste a link',
      );

      await tester.tap(find.byKey(const ValueKey('discover-source-goManga')));
      await tester.pumpAndSettle();
      expect(catalog.calls.last, (
        source: DiscoverSource.goManga,
        query: '',
        language: MangaDexLanguage.english,
        offset: 0,
      ));
      expect(find.text('Browse Go-Manga'), findsOneWidget);
      expect(find.text('Go Browse'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).decoration?.hintText,
        'Search Go-Manga or paste a link',
      );

      await tester.enterText(find.byType(TextField), 'hero');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(catalog.calls.last, (
        source: DiscoverSource.goManga,
        query: 'hero',
        language: MangaDexLanguage.english,
        offset: 0,
      ));
      expect(find.text('Results for “hero”'), findsOneWidget);
      expect(find.text('Go Hero'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('discover-source-upManga')));
      await tester.pumpAndSettle();
      expect(catalog.calls.last, (
        source: DiscoverSource.upManga,
        query: 'hero',
        language: MangaDexLanguage.english,
        offset: 0,
      ));
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller?.text,
        'hero',
      );
      expect(find.text('Up Hero'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'missing');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.text('Nothing found on Up-Manga.'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'hero');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Up Hero'));
      await tester.pumpAndSettle();
      expect(catalog.fetched, ['https://www.up-manga.com/hero/']);
      final opened = tester.widget<SeriesScreen>(find.byType(SeriesScreen));
      expect(opened.url, 'https://www.up-manga.com/hero/');
      expect(opened.fromLibrary, isFalse);
      expect(find.byTooltip('Rename story'), findsNothing);
      expect(find.text('Download story cover'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Discover ignores stale responses after switching source', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(430, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final temp = Directory.systemTemp.createTempSync('panelist-discover-stale');
    addTearDown(() => temp.deleteSync(recursive: true));
    final library = Library(File(p.join(temp.path, 'library.json')));
    final pending = Completer<DiscoverPage>();
    final catalog = _FakeCatalog((source, query, language, offset) {
      if (source == DiscoverSource.mangaDex && query == 'slow') {
        return pending.future;
      }
      if (source == DiscoverSource.goManga && query == 'slow') {
        return Future.value(
          _page(
            results: [_hit('https://www.go-mangax.com/slow/', 'Go Slow')],
            nextOffset: 2,
            hasMore: false,
          ),
        );
      }
      return Future.value(
        _page(results: const [], nextOffset: 1, hasMore: false),
      );
    });
    final controller = _controller(temp, library, catalog);
    addTearDown(controller.dispose);

    await tester.pumpWidget(MaterialApp(home: DiscoverScreen(controller)));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'slow');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('discover-source-goManga')));
    await tester.pumpAndSettle();
    expect(find.text('Go Slow'), findsOneWidget);

    pending.complete(
      _page(
        results: [_hit('https://mangadex.org/title/old', 'Old Dex')],
        nextOffset: 30,
        hasMore: false,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Old Dex'), findsNothing);
    expect(find.text('Go Slow'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
