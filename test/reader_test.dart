import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/app_controller.dart';
import 'package:panelist/src/async_mutex.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/download_queue.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/library/local_library.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:panelist/src/ui/ram_pages.dart';
import 'package:panelist/src/ui/reader_images.dart';
import 'package:panelist/src/ui/reader_screen.dart';
import 'package:path/path.dart' as p;

import 'support/test_png.dart';

class _FakePages extends ChapterPages {
  _FakePages(this.pages, this.opens)
    : super(
        Directory(''),
        copyDocument: (_, _) async {},
        renderPdf: (_, _) async => [],
      );

  final List<String> pages;
  final List<String> opens;

  @override
  Future<List<String>> open(String uri, String name) async {
    opens.add('$uri|$name');
    return pages;
  }

  @override
  Future<void> clear() async {}
}

class _FakeBackend implements SchedulingBackend {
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

({
  AppController controller,
  Series series,
  String chapterUrl,
  _FakePages pages,
  List<int> sizeCalls,
})
_makeReader(
  Directory temp, {
  int pageCount = 3,
  int chapterCount = 1,
  int initialPage = 0,
  Future<List<PageMetadata>> Function(List<String>)? pageSizes,
}) {
  final pages = <String>[];
  for (var i = 0; i < pageCount; i++) {
    final file = File(p.join(temp.path, '$i.png'))
      ..writeAsBytesSync(makeTestPng(8, 8));
    pages.add(file.path);
  }
  const chapterUrl = 'https://example.test/chapter/1';
  final chapters = [
    for (var i = 0; i < chapterCount; i++)
      MangaChapter(
        title: 'Chapter ${i + 1}',
        url: 'https://example.test/chapter/${i + 1}',
      ),
  ];
  final series = Series(
    url: 'https://example.test/story',
    title: 'Story',
    chapters: chapters,
    downloads: {
      for (var i = 0; i < chapterCount; i++)
        'https://example.test/chapter/${i + 1}': (
          uri: 'content://example/${i + 1}',
          name: '${i + 1}.cbz',
        ),
    },
    pages: {chapterUrl: initialPage},
  );
  final library = Library(File(p.join(temp.path, 'library.json')));
  library.series[series.url] = series;
  final opens = <String>[];
  final fakePages = _FakePages(pages, opens);
  final sizeCalls = <int>[];
  final controller = AppController(
    queue: DownloadQueue(
      Directory(p.join(temp.path, 'batches')),
      (slot, store, root) => SchedulingCoordinator(
        store,
        _FakeBackend(),
        (_) async => true,
        _FakeRunner(),
      ),
    ),
    gate: Gate(() => 2),
    folderLock: AsyncMutex(),
    library: library,
    catalog: Catalog(),
    pages: fakePages,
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
    pageSizes:
        pageSizes ??
        (paths) async {
          sizeCalls.add(paths.length);
          return [
            for (final _ in paths)
              (ratio: 0.5, sourceWidth: 8, sourceHeight: 8),
          ];
        },
  );
  return (
    controller: controller,
    series: series,
    chapterUrl: chapterUrl,
    pages: fakePages,
    sizeCalls: sizeCalls,
  );
}

/// Waits until the reader layout is built.
Future<void> settleReader(WidgetTester tester) async {
  for (var i = 0; i < 120; i++) {
    await tester.pump();
    if (find.byType(ListView).evaluate().isNotEmpty ||
        find.byType(PageView).evaluate().isNotEmpty)
      return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  fail('Reader content did not become ready.');
}

Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  String? reason,
}) async {
  for (var i = 0; i < 150; i++) {
    await tester.pump();
    if (condition()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  fail(reason ?? 'Condition was not met.');
}

void main() {
  group('pageDecodeSize', () {
    test('continuous pages decode to screen width at their ratio', () {
      final size = pageDecodeSize(
        ratio: 0.5,
        viewport: const Size(400, 800),
        density: 2,
        paged: false,
      );
      expect(size, (width: 800, height: 1600));
    });

    test('paged pages fit inside the viewport preserving their ratio', () {
      final landscape = pageDecodeSize(
        ratio: 2,
        viewport: const Size(400, 800),
        density: 2,
        paged: true,
      );
      expect(landscape, (width: 800, height: 400));
      final tall = pageDecodeSize(
        ratio: 0.25,
        viewport: const Size(400, 800),
        density: 2,
        paged: true,
      );
      expect(tall, (width: 400, height: 1600));
    });

    test('invalid ratios and dimensions fall back safely', () {
      final size = pageDecodeSize(
        ratio: double.nan,
        viewport: const Size(400, 800),
        density: double.nan,
        paged: false,
      );
      expect(size, (width: 400, height: 571));
      final empty = pageDecodeSize(
        ratio: 0,
        viewport: Size.zero,
        density: 0,
        paged: true,
      );
      expect(empty, (width: 1, height: 1));
    });

    test('decode size is clamped to the source dimensions', () {
      expect(
        clampPageDecodeSize(
          (width: 800, height: 1600),
          sourceWidth: 400,
          sourceHeight: 800,
        ),
        (width: 400, height: 800),
      );
      expect(
        clampPageDecodeSize(
          (width: 800, height: 1600),
          sourceWidth: 100,
          sourceHeight: 100,
        ),
        (width: 100, height: 100),
      );
      expect(
        clampPageDecodeSize(
          (width: 400, height: 400),
          sourceWidth: 0,
          sourceHeight: 0,
        ),
        (width: 400, height: 400),
      );
    });
  });

  group('ReaderPageImageCache', () {
    test('creates fit-preserving resized providers and drops old pages on layout change', () {
      final cache = ReaderPageImageCache(imageCache: ImageCache());
      cache.setPages(const [
        PageImageRequest(path: '/chapter/0.jpg', width: 800, height: 1600),
        PageImageRequest(path: '/chapter/1.jpg', width: 800, height: 1200),
      ]);
      final first = cache.providerFor(0) as ResizeImage;
      expect(first.width, 800);
      expect(first.height, 1600);
      expect(first.policy, ResizeImagePolicy.fit);
      expect(first.imageProvider, isA<FileImage>());
      expect(cache.providerFor(0), same(first));
      expect(cache.providerCount, 1);

      cache.setPages(const [
        PageImageRequest(path: '/chapter/2.jpg', width: 400, height: 800),
      ]);
      expect(cache.providerCount, 0);
      final resized = cache.providerFor(0) as ResizeImage;
      expect(resized.width, 400);
      expect(resized.height, 800);
      expect(resized, isNot(same(first)));

      cache.clear();
      expect(cache.providerCount, 0);
    });
  });

  testWidgets(
    'reader saves progress, debounces scroll updates and toggles page mode',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final temp = Directory.systemTemp.createTempSync('panelist-reader');
      addTearDown(() => temp.deleteSync(recursive: true));
      final (:controller, :series, :chapterUrl, pages: _, sizeCalls: _) =
          _makeReader(temp);
      final pageImages = ReaderPageImageCache(imageCache: ImageCache());

      await tester.pumpWidget(
        MaterialApp(
          home: ReaderScreen(
            controller,
            series,
            chapterUrl,
            pageImages: pageImages,
          ),
        ),
      );
      await settleReader(tester);
      await pumpUntil(
        tester,
        () => find.byType(RawImage).evaluate().isNotEmpty,
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(ListView), findsOneWidget);
      // Pages were decoded into the RAM window, so they paint from memory and
      // never create disk image providers.
      expect(find.byType(RawImage), findsWidgets);
      expect(pageImages.providerCount, 0);

      await tester.drag(find.byType(ListView), const Offset(0, -750));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(series.pages[chapterUrl], 1);
      expect(series.lastChapterUrl, chapterUrl);
      expect(pageImages.providerCount, 0);

      await tester.tap(find.byTooltip('One page at a time'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byType(PageView), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('reader status UI toggles only on three taps within 500ms', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final temp = Directory.systemTemp.createTempSync('panelist-reader-taps');
    addTearDown(() => temp.deleteSync(recursive: true));
    final (:controller, :series, :chapterUrl, pages: _, sizeCalls: _) =
        _makeReader(temp);
    const tooltip = 'One page at a time';
    const tap = Offset(200, 400);

    await tester.pumpWidget(
      MaterialApp(home: ReaderScreen(controller, series, chapterUrl)),
    );
    await settleReader(tester);
    expect(find.byTooltip(tooltip), findsOneWidget);

    // One tap does nothing, even when the UI is visible.
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip(tooltip), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));

    // Two taps do nothing.
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip(tooltip), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));

    // Three taps inside the window toggle the UI off.
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(tap);
    await tester.pump();
    expect(find.byTooltip(tooltip), findsNothing);

    // The counter reset after the gesture: one or two taps do not reveal it.
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip(tooltip), findsNothing);
    await tester.pump(const Duration(milliseconds: 500));

    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip(tooltip), findsNothing);
    await tester.pump(const Duration(milliseconds: 500));

    // Three taps inside the window toggle the UI back on.
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(tap);
    await tester.pump();
    expect(find.byTooltip(tooltip), findsOneWidget);

    // A third tap outside the first tap's window starts a new gesture.
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tapAt(tap);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tapAt(tap);
    await tester.pump();
    expect(find.byTooltip(tooltip), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'reader bars auto-hide after three seconds and return only on triple tap',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final temp = Directory.systemTemp.createTempSync(
        'panelist-reader-autohide',
      );
      addTearDown(() => temp.deleteSync(recursive: true));
      final (:controller, :series, :chapterUrl, pages: _, sizeCalls: _) =
          _makeReader(temp);
      const tooltip = 'One page at a time';
      const tap = Offset(200, 400);

      await tester.pumpWidget(
        MaterialApp(home: ReaderScreen(controller, series, chapterUrl)),
      );
      await settleReader(tester);
      expect(find.byTooltip(tooltip), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 2900));
      expect(find.byTooltip(tooltip), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 101));
      expect(find.byTooltip(tooltip), findsNothing);

      // Hidden bars ignore one and two taps.
      await tester.tapAt(tap);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byTooltip(tooltip), findsNothing);
      await tester.pump(const Duration(milliseconds: 500));

      await tester.tapAt(tap);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(tap);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byTooltip(tooltip), findsNothing);
      await tester.pump(const Duration(milliseconds: 500));

      // Three taps inside 500 ms bring them back.
      await tester.tapAt(tap);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(tap);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(tap);
      await tester.pump();
      expect(find.byTooltip(tooltip), findsOneWidget);

      // The timer restarts after revealing, then hides them again.
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(find.byTooltip(tooltip), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('reading activity postpones auto-hide', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final temp = Directory.systemTemp.createTempSync(
      'panelist-reader-activity',
    );
    addTearDown(() => temp.deleteSync(recursive: true));
    final (:controller, :series, :chapterUrl, pages: _, sizeCalls: _) =
        _makeReader(temp);
    const tooltip = 'One page at a time';

    await tester.pumpWidget(
      MaterialApp(home: ReaderScreen(controller, series, chapterUrl)),
    );
    await settleReader(tester);
    expect(find.byTooltip(tooltip), findsOneWidget);

    await tester.pump(const Duration(seconds: 2));
    await tester.tapAt(const Offset(200, 400));
    await tester.pump(const Duration(seconds: 2));
    expect(find.byTooltip(tooltip), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1100));
    expect(find.byTooltip(tooltip), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'reader shows content before the first decode finishes and decodes it into RAM',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final temp = Directory.systemTemp.createTempSync(
        'panelist-reader-window',
      );
      addTearDown(() => temp.deleteSync(recursive: true));
      final (
        :controller,
        :series,
        :chapterUrl,
        pages: fakePages,
        sizeCalls: _,
      ) = _makeReader(
        temp,
      );
      final gate = Completer<void>();
      var gated = false;
      final calls = <({String path, int width, int height})>[];
      final pageImages = ReaderPageImageCache(imageCache: ImageCache());

      await tester.pumpWidget(
        MaterialApp(
          home: ReaderScreen(
            controller,
            series,
            chapterUrl,
            pageImages: pageImages,
            decodeWorkers: 1,
            pageDecode: (path, width, height) async {
              calls.add((path: path, width: width, height: height));
              if (!gated) {
                gated = true;
                await gate.future;
              }
              return decodePageAtSize(path, width, height);
            },
          ),
        ),
      );
      await settleReader(tester);
      // Content is built while the first page is still decoding: placeholder
      // only, no disk fallback provider for pending pages.
      expect(find.byType(ListView), findsOneWidget);
      expect(find.byType(RawImage), findsNothing);
      expect(calls, isNotEmpty);
      expect(calls.first.path, fakePages.pages.first);
      expect(calls.first.width, 8);
      expect(calls.first.height, 8);
      expect(pageImages.providerCount, 0);

      gate.complete();
      await pumpUntil(
        tester,
        () => find.byType(RawImage).evaluate().isNotEmpty,
      );
      expect(find.byType(RawImage), findsWidgets);
      expect(pageImages.providerCount, 0);

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('reader clamps decode size to persisted source dimensions', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final temp = Directory.systemTemp.createTempSync('panelist-reader-clamp');
    addTearDown(() => temp.deleteSync(recursive: true));
    final (
      :controller,
      :series,
      :chapterUrl,
      pages: _,
      sizeCalls: _,
    ) = _makeReader(
      temp,
      pageCount: 1,
      pageSizes: (paths) async => [
        for (final _ in paths)
          (ratio: 0.5, sourceWidth: 100, sourceHeight: 200),
      ],
    );
    final calls = <({String path, int width, int height})>[];
    await tester.pumpWidget(
      MaterialApp(
        home: ReaderScreen(
          controller,
          series,
          chapterUrl,
          decodeWorkers: 1,
          pageDecode: (path, width, height) async {
            calls.add((path: path, width: width, height: height));
            return decodePageAtSize(path, width, height);
          },
        ),
      ),
    );
    await settleReader(tester);
    await pumpUntil(tester, () => calls.isNotEmpty);
    expect(calls.first.width, 100);
    expect(calls.first.height, 200);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'reader falls back to files only for failed pages and prefetches ahead',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final temp = Directory.systemTemp.createTempSync(
        'panelist-reader-fallback',
      );
      addTearDown(() => temp.deleteSync(recursive: true));
      final (
        :controller,
        :series,
        :chapterUrl,
        pages: fakePages,
        sizeCalls: _,
      ) = _makeReader(
        temp,
        pageCount: 5,
      );
      final pageImages = ReaderPageImageCache(imageCache: ImageCache());

      await tester.pumpWidget(
        MaterialApp(
          home: ReaderScreen(
            controller,
            series,
            chapterUrl,
            pageImages: pageImages,
            decodeWorkers: 1,
            pageDecode: (path, width, height) async {
              if (path != fakePages.pages.first)
                throw const FormatException('corrupt page');
              return decodePageAtSize(path, width, height);
            },
          ),
        ),
      );
      await settleReader(tester);
      await pumpUntil(tester, () => pageImages.providerAt(3) != null);

      // Page 0 stays in RAM; failed pages 1..3 are preloaded from files ahead of
      // the reader, and page 4 beyond the fallback radius stays out of the cache.
      expect(pageImages.providerAt(0), isNull);
      expect(pageImages.providerAt(1), isNotNull);
      expect(pageImages.providerAt(2), isNotNull);
      expect(pageImages.providerAt(3), isNotNull);
      expect(pageImages.providerAt(4), isNull);
      expect(pageImages.providerCount, 3);
      expect(find.byType(RawImage), findsWidgets);

      // A memory-pressure notification trims fallback pages outside radius 1.
      tester.binding.handleMemoryPressure();
      await tester.pump();
      expect(pageImages.providerAt(1), isNotNull);
      expect(pageImages.providerAt(2), isNull);
      expect(pageImages.providerAt(3), isNull);

      // Moving to the failed page paints the file-backed fallback image.
      await tester.drag(find.byType(ListView), const Offset(0, -750));
      await tester.pump();
      await tester.pump();
      expect(find.byType(Image), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'paged reader advances on stepped swipes and keeps pinch zoom usable',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final temp = Directory.systemTemp.createTempSync(
        'panelist-reader-paged-swipe',
      );
      addTearDown(() => temp.deleteSync(recursive: true));
      final (:controller, :series, :chapterUrl, pages: _, sizeCalls: _) =
          _makeReader(temp, pageCount: 6);
      controller.library.pagedReader = true;

      await tester.pumpWidget(
        MaterialApp(
          home: ReaderScreen(controller, series, chapterUrl, decodeWorkers: 1),
        ),
      );
      await settleReader(tester);
      await pumpUntil(
        tester,
        () => find.byType(RawImage).evaluate().isNotEmpty,
      );

      Future<void> swipe(Offset offset) async {
        final gesture = await tester.startGesture(const Offset(300, 400));
        await tester.pump();
        for (var step = 0; step < 6; step++) {
          await gesture.moveBy(offset / 6);
          await tester.pump(const Duration(milliseconds: 20));
        }
        await gesture.up();
        await tester.pumpAndSettle();
      }

      await swipe(const Offset(-260, 0));
      expect(series.pages[chapterUrl], 1);
      await swipe(const Offset(-260, 80));
      expect(series.pages[chapterUrl], 2);
      await swipe(const Offset(-260, -120));
      expect(series.pages[chapterUrl], 3);

      // Pinch out: the page zooms and PageView stops taking page-turn swipes.
      final first = await tester.startGesture(
        const Offset(150, 400),
        pointer: 1,
      );
      final second = await tester.startGesture(
        const Offset(250, 400),
        pointer: 2,
      );
      await tester.pump();
      await first.moveBy(const Offset(-50, 0));
      await second.moveBy(const Offset(50, 0));
      await tester.pump();
      await first.up();
      await second.up();
      await tester.pump();

      await swipe(const Offset(-260, 0));
      expect(series.pages[chapterUrl], 3);

      // Pinch back to fit: page turns work again.
      final third = await tester.startGesture(
        const Offset(100, 400),
        pointer: 3,
      );
      final fourth = await tester.startGesture(
        const Offset(300, 400),
        pointer: 4,
      );
      await tester.pump();
      await third.moveBy(const Offset(50, 0));
      await fourth.moveBy(const Offset(-50, 0));
      await tester.pump();
      await third.up();
      await fourth.up();
      await tester.pump();

      await swipe(const Offset(-260, 0));
      expect(series.pages[chapterUrl], 4);

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('reader warms the next downloaded chapter near the chapter end', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final temp = Directory.systemTemp.createTempSync('panelist-reader-warm');
    addTearDown(() => temp.deleteSync(recursive: true));
    final (:controller, :series, :chapterUrl, pages: fakePages, :sizeCalls) =
        _makeReader(temp, pageCount: 3, chapterCount: 2, initialPage: 2);

    await tester.pumpWidget(
      MaterialApp(home: ReaderScreen(controller, series, chapterUrl)),
    );
    await settleReader(tester);
    await pumpUntil(
      tester,
      () => fakePages.opens.length >= 2,
      reason: 'Adjacent chapter was not warmed.',
    );
    expect(
      fakePages.opens.where((it) => it == 'content://example/2|2.cbz').length,
      1,
    );
    expect(sizeCalls.length, greaterThanOrEqualTo(2));

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    expect(tester.takeException(), isNull);
  });
}
