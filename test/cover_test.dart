import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/app_controller.dart';
import 'package:panelist/src/async_mutex.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/cover_fetcher.dart';
import 'package:panelist/src/download_queue.dart';
import 'package:panelist/src/failures.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/library/local_library.dart';
import 'package:panelist/src/manga_dex_language.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:panelist/src/ui/series_screen.dart';
import 'package:path/path.dart' as p;

import 'support/fakes.dart';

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

typedef _Picked = ({String uri, String name, String? mime});

AppController _controller(
  Directory temp,
  Library library, {
  required Future<_Picked?> Function() pickImage,
  required Future<void> Function(String uri, String path) copyDocument,
  Future<({int width, int height})> Function(File file)? imageBounds,
  Catalog? catalog,
  CoverFetcher coverFetcher = const CoverFetcher(),
  Future<String> Function(String sourcePath, String fileName)?
  saveCoverToDownloads,
}) => AppController(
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
  catalog: catalog ?? Catalog(),
  pages: ChapterPages(
    Directory(p.join(temp.path, 'reader')),
    copyDocument: copyDocument,
    renderPdf: (_, _) async => [],
  ),
  localLibrary: LocalLibrary(
    list: (_, _) async => const [],
    copyDocument: copyDocument,
    coverCache: Directory(p.join(temp.path, 'local-covers')),
  ),
  hasFolderAccess: (_) async => true,
  pickFolder: () async => null,
  pickImage: pickImage,
  coverDirectory: Directory(p.join(temp.path, 'files', 'covers')),
  coverFetcher: coverFetcher,
  saveCoverToDownloads:
      saveCoverToDownloads ?? (_, _) async => 'Downloads/cover.jpg',
  imageBounds: imageBounds ?? (_) async => (width: 2, height: 2),
  requestNotifications: () async => true,
  renameDocument: (_, _) async => null,
  deleteDocument: (_) async {},
  pageSizes: (paths) async => [
    for (final _ in paths) (ratio: 0.5, sourceWidth: 0, sourceHeight: 0),
  ],
);

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist-cover'));
  tearDown(() => temp.deleteSync(recursive: true));

  test(
    'chooses, validates, persists and replaces a custom cover cleanly',
    () async {
      final file = File(p.join(temp.path, 'library.json'));
      final library = Library(file);
      const url = 'https://go-manga.com/story';
      final series = Series(
        url: url,
        title: 'Story',
        coverUrl: 'https://go-manga.com/source.jpg',
      );
      library.series[url] = series;
      final picks = <_Picked?>[
        (uri: 'content://picker/1', name: 'my cover.png', mime: 'image/png'),
        (uri: 'content://picker/2', name: 'new-cover', mime: 'image/jpeg'),
      ];
      final copied = <String>[];
      final controller = _controller(
        temp,
        library,
        pickImage: () async => picks.removeAt(0),
        copyDocument: (uri, path) async {
          copied.add(path);
          File(path).writeAsBytesSync(pngBytes);
        },
      );
      addTearDown(controller.dispose);

      expect(await controller.chooseCover(series), isTrue);
      expect(controller.problem, isNull);
      final first = series.customCoverPath!;
      expect(series.hasCustomCover, isTrue);
      expect(first, endsWith('.png'));
      expect(first, isNot(contains('.part')));
      expect(p.isWithin(controller.coverDirectory.path, first), isTrue);
      expect(File(first).readAsBytesSync(), pngBytes);
      expect(series.displayCoverUrl, Uri.file(first).toString());
      expect(
        copied.single,
        startsWith(p.join(controller.coverDirectory.path, '.cover-')),
      );
      expect(
        controller.coverDirectory.listSync().where(
          (it) => it.path.endsWith('.part'),
        ),
        isEmpty,
      );
      final reopened = Library(file);
      expect(reopened.series[url]!.customCoverPath, first);
      expect(reopened.series[url]!.displayCoverUrl, Uri.file(first).toString());

      expect(await controller.chooseCover(series), isTrue);
      final second = series.customCoverPath!;
      expect(second, isNot(first));
      expect(second, endsWith('.jpg'));
      expect(File(first).existsSync(), isFalse);
      expect(File(second).existsSync(), isTrue);
      expect(Library(file).series[url]!.customCoverPath, second);

      final merged = library.merge(
        Series(
          url: url,
          title: 'Renamed',
          coverUrl: 'https://go-manga.com/other.jpg',
        ),
      );
      expect(merged.title, 'Renamed');
      expect(merged.customCoverPath, second);
      expect(merged.displayCoverUrl, Uri.file(second).toString());
    },
  );

  test('cancelled picker and invalid cover keep the previous cover', () async {
    final file = File(p.join(temp.path, 'library.json'));
    final library = Library(file);
    const url = 'https://go-manga.com/story';
    final old = File(p.join(temp.path, 'files', 'covers', 'old.png'));
    old.parent.createSync(recursive: true);
    old.writeAsBytesSync(pngBytes);
    final series = Series(
      url: url,
      title: 'Story',
      coverUrl: 'https://go-manga.com/source.jpg',
      customCoverPath: old.path,
    );
    library.series[url] = series;
    await library.save();
    await library.flush();
    final picks = <_Picked?>[
      null,
      (uri: 'content://picker/bad', name: 'bad.png', mime: 'image/png'),
      (uri: 'content://picker/fail', name: 'fail.png', mime: 'image/png'),
    ];
    final controller = _controller(
      temp,
      library,
      pickImage: () async => picks.removeAt(0),
      copyDocument: (uri, path) async {
        if (uri.endsWith('/fail')) throw const IoFailure('copy failed');
        File(path).writeAsBytesSync(pngBytes);
      },
      imageBounds: (_) async => (width: 0, height: 0),
    );
    addTearDown(controller.dispose);

    expect(await controller.chooseCover(series), isFalse);
    expect(controller.problem, isNull);
    expect(series.customCoverPath, old.path);

    expect(await controller.chooseCover(series), isFalse);
    expect(controller.problem, contains('not a readable image'));
    expect(series.customCoverPath, old.path);

    expect(await controller.chooseCover(series), isFalse);
    expect(controller.problem, contains('copy failed'));
    expect(series.customCoverPath, old.path);
    expect(old.existsSync(), isTrue);
    expect(
      controller.coverDirectory.listSync().map((it) => p.basename(it.path)),
      ['old.png'],
    );
    expect(Library(file).series[url]!.customCoverPath, old.path);
  });

  test('local rescans preserve a chosen cover', () async {
    final file = File(p.join(temp.path, 'library.json'));
    final library = Library(file);
    final url = localSeriesUrl('m1');
    library.series[url] = Series(
      url: url,
      title: 'Local Story',
      customCoverPath: '/private/files/covers/local.png',
      chapters: const [
        MangaChapter(title: 'Chapter 1', url: 'local://chapter/c1'),
      ],
      downloads: {
        'local://chapter/c1': (uri: 'content://tree/c1', name: 'Chapter 1.cbz'),
      },
    );
    await library.save();
    await library.flush();

    final reopened = Library(file);
    await reopened.replaceLocalSeries([
      Series(
        url: url,
        title: 'Renamed Local Story',
        coverUrl: 'file:///cache/cover.jpg',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'local://chapter/c1'),
        ],
        downloads: {
          'local://chapter/c1': (
            uri: 'content://tree/c1',
            name: 'Chapter 1.cbz',
          ),
        },
      ),
    ]);
    final kept = reopened.series[url]!;
    expect(kept.customCoverPath, '/private/files/covers/local.png');
    expect(
      kept.displayCoverUrl,
      Uri.file('/private/files/covers/local.png').toString(),
    );
    expect(
      Library(file).series[url]!.customCoverPath,
      '/private/files/covers/local.png',
    );
  });

  testWidgets(
    'series page shows the chapter list with an Add/Change cover button',
    (tester) async {
      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final library = Library(File(p.join(temp.path, 'library.json')));
      final url = localSeriesUrl('m1');
      const chapterUrl = 'local://chapter/c1';
      final series = Series(
        url: url,
        title: 'Local Story',
        chapters: const [MangaChapter(title: 'Chapter 1', url: chapterUrl)],
        downloads: {
          chapterUrl: (uri: 'content://tree/c1', name: 'Chapter 1.cbz'),
        },
      );
      library.series[url] = series;
      final controller = _controller(
        temp,
        library,
        pickImage: () async => null,
        copyDocument: (uri, path) async {},
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(home: SeriesScreen(controller, url, fromLibrary: true)),
      );
      await tester.pump();
      expect(find.text('Chapter 1'), findsOneWidget);
      expect(find.byTooltip('Rename story'), findsOneWidget);
      expect(find.text('Add cover'), findsOneWidget);
      expect(find.text('Download story cover'), findsNothing);
      expect(find.text('Change cover'), findsNothing);

      final cover = File(p.join(temp.path, 'custom.png'))
        ..writeAsBytesSync(pngBytes);
      series.customCoverPath = cover.path;
      controller.settingsChanged((_) {});
      await tester.pumpAndSettle();
      expect(find.text('Change cover'), findsOneWidget);
      expect(find.text('Add cover'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'discovery series page hides library actions and downloads the story cover',
    (tester) async {
      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final library = Library(File(p.join(temp.path, 'library.json')));
      const url = 'https://www.go-mangax.com/story/';
      final series = Series(
        url: url,
        title: 'Hero / Story',
        coverUrl: 'https://www.go-mangax.com/cover.png',
        chapters: const [
          MangaChapter(
            title: 'Chapter 1',
            url: 'https://www.go-mangax.com/story/1/',
          ),
        ],
      );
      final requests = <Uri>[];
      String? savedName;
      List<int>? savedBytes;
      final controller = _controller(
        temp,
        library,
        catalog: _FakeCatalog(series),
        pickImage: () async => null,
        copyDocument: (_, _) async {},
        coverFetcher: CoverFetcher((uri) {
          requests.add(uri);
          return FakeConnection(
            200,
            headers: {'content-type': 'image/png'},
            body: pngBytes,
          );
        }),
        saveCoverToDownloads: (sourcePath, fileName) async {
          savedName = fileName;
          savedBytes = File(sourcePath).readAsBytesSync();
          return 'Downloads/$fileName';
        },
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(MaterialApp(home: SeriesScreen(controller, url)));
      await tester.pumpAndSettle();
      expect(find.text('Chapter 1'), findsOneWidget);
      expect(find.byTooltip('Rename story'), findsNothing);
      expect(find.text('Add cover'), findsNothing);
      expect(find.text('Change cover'), findsNothing);
      expect(find.text('Download story cover'), findsOneWidget);

      await tester.tap(find.text('Download story cover'));
      for (var i = 0; i < 100 && controller.busy; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(requests.single.toString(), 'https://www.go-mangax.com/cover.png');
      expect(savedName, 'Hero Story cover.png');
      expect(savedBytes, pngBytes);
      expect(
        find.text('Cover saved to Downloads/Hero Story cover.png.'),
        findsOneWidget,
      );
      expect(controller.coverDirectory.listSync(), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  test('cover download rejects hosts outside the story source', () async {
    final library = Library(File(p.join(temp.path, 'library.json')));
    const url = 'https://www.go-mangax.com/story/';
    final series = Series(
      url: url,
      title: 'Story',
      coverUrl: 'https://evil.example/cover.png',
    );
    library.series[url] = series;
    var saved = false;
    final controller = _controller(
      temp,
      library,
      pickImage: () async => null,
      copyDocument: (_, _) async {},
      saveCoverToDownloads: (_, name) async {
        saved = true;
        return 'Downloads/$name';
      },
    );
    addTearDown(controller.dispose);

    expect(await controller.downloadCover(series), isNull);
    expect(saved, isFalse);
    expect(controller.problem, contains('Image host is not allowed'));
    expect(controller.busy, isFalse);
  });
}

class _FakeCatalog extends Catalog {
  _FakeCatalog(this.series);

  final Series series;

  @override
  Future<Series> fetch(
    String url, {
    MangaDexLanguage language = MangaDexLanguage.english,
  }) async => series;
}
