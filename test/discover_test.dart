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
import 'package:panelist/src/manga_dex_catalog.dart';
import 'package:panelist/src/manga_dex_language.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:panelist/src/ui/discover_screen.dart';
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

typedef _SearchCall = ({String query, MangaDexLanguage language, int offset});

class _FakeCatalog extends Catalog {
  _FakeCatalog(this.handler);

  final Future<MangaDexSearchPage> Function(String query, MangaDexLanguage language, int offset) handler;
  final calls = <_SearchCall>[];

  @override
  Future<MangaDexSearchPage> search(String query, {MangaDexLanguage language = MangaDexLanguage.english, int offset = 0}) {
    calls.add((query: query, language: language, offset: offset));
    return handler(query, language, offset);
  }
}

AppController _controller(Directory temp, Library library, Catalog catalog) => AppController(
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
    coverCache: Directory(p.join(temp.path, 'covers')),
  ),
  hasFolderAccess: (_) async => true,
  pickFolder: () async => null,
  pickImage: () async => null,
  coverDirectory: Directory(p.join(temp.path, 'covers')),
  imageBounds: (_) async => (width: 2, height: 2),
  requestNotifications: () async => true,
  renameDocument: (_, _) async => null,
  deleteDocument: (_) async {},
  pageSizes: (paths) async => [for (final _ in paths) (ratio: 0.5, sourceWidth: 0, sourceHeight: 0)],
);

MangaDexSummary _summary(String id, String title) =>
    (id: id, title: title, coverUrl: null, description: '');

MangaDexSearchPage _page({
  required List<MangaDexSummary> results,
  required int nextOffset,
  required bool hasMore,
  int offset = 0,
  int? total,
}) => (results: results, offset: offset, limit: 30, total: total, nextOffset: nextOffset, hasMore: hasMore);

void main() {
  testWidgets('Discover paginates, dedupes hits and resets for a new search', (tester) async {
    tester.view.physicalSize = const Size(430, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final temp = Directory.systemTemp.createTempSync('panelist-discover');
    addTearDown(() => temp.deleteSync(recursive: true));
    final library = Library(File(p.join(temp.path, 'library.json')));
    final catalog = _FakeCatalog((query, language, offset) async {
      if (query == 'hero') {
        return _page(results: [_summary('d', 'Hero D')], nextOffset: 1, hasMore: false, total: 1);
      }
      if (offset == 0) {
        return _page(
          results: [_summary('a', 'Alpha'), _summary('b', 'Beta')],
          nextOffset: 30,
          hasMore: true,
          total: 33,
        );
      }
      return _page(
        results: [_summary('b', 'Beta duplicate'), _summary('c', 'Gamma')],
        offset: 30,
        nextOffset: 32,
        hasMore: false,
        total: 33,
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
    expect(catalog.calls, [(query: '', language: MangaDexLanguage.english, offset: 0)]);

    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    expect(catalog.calls, [
      (query: '', language: MangaDexLanguage.english, offset: 0),
      (query: '', language: MangaDexLanguage.english, offset: 30),
    ]);
    expect(find.text('Beta'), findsOneWidget);
    expect(find.text('Beta duplicate'), findsNothing);
    expect(find.text('Gamma'), findsOneWidget);
    expect(find.text('Load more'), findsNothing);

    await tester.enterText(find.byType(TextField), 'hero');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(catalog.calls.last, (query: 'hero', language: MangaDexLanguage.english, offset: 0));
    expect(find.text('Results for “hero”'), findsOneWidget);
    expect(find.text('Hero D'), findsOneWidget);
    expect(find.text('Alpha'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Discover retries failed load-more at the same offset and keeps language per search', (tester) async {
    tester.view.physicalSize = const Size(430, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final temp = Directory.systemTemp.createTempSync('panelist-discover-retry');
    addTearDown(() => temp.deleteSync(recursive: true));
    final library = Library(File(p.join(temp.path, 'library.json')))
      ..mangaDexLanguage = MangaDexLanguage.japanese;
    var failNextPage = true;
    final catalog = _FakeCatalog((query, language, offset) async {
      if (query == 'hero') {
        return _page(results: [_summary('d', 'Hero D')], nextOffset: 1, hasMore: false, total: 1);
      }
      if (offset == 0) {
        return _page(results: [_summary('a', 'Alpha')], nextOffset: 30, hasMore: true, total: 31);
      }
      if (failNextPage) {
        failNextPage = false;
        throw const IoFailure('offline');
      }
      return _page(results: [_summary('b', 'Beta')], offset: 30, nextOffset: 31, hasMore: false, total: 31);
    });
    final controller = _controller(temp, library, catalog);
    addTearDown(controller.dispose);

    await tester.pumpWidget(MaterialApp(home: DiscoverScreen(controller)));
    await tester.pumpAndSettle();
    expect(catalog.calls, [(query: '', language: MangaDexLanguage.japanese, offset: 0)]);
    expect(find.text('Alpha'), findsOneWidget);

    library.mangaDexLanguage = MangaDexLanguage.french;
    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    expect(catalog.calls.last, (query: '', language: MangaDexLanguage.japanese, offset: 30));
    expect(find.text('offline'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Load more'), findsNothing);
    expect(find.text('Alpha'), findsOneWidget);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(catalog.calls.last, (query: '', language: MangaDexLanguage.japanese, offset: 30));
    expect(find.text('offline'), findsNothing);
    expect(find.text('Beta'), findsOneWidget);
    expect(find.text('Load more'), findsNothing);

    await tester.enterText(find.byType(TextField), 'hero');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(catalog.calls.last, (query: 'hero', language: MangaDexLanguage.french, offset: 0));
    expect(find.text('Hero D'), findsOneWidget);
    expect(find.text('Alpha'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
