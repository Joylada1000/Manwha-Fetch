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

typedef _Renamed = ({String uri, String name});

AppController _controller(
  Directory temp,
  Library library, {
  required Future<_Renamed?> Function(String uri, String newName)
  renameDocument,
  required Future<bool> Function(String uri) hasFolderAccess,
  Future<({String uri, String name})?> Function()? pickFolder,
}) => AppController(
  queue: DownloadQueue(
    Directory(p.join(temp.path, 'batches')),
    (slot, store, root) => SchedulingCoordinator(
      store,
      _FakeScheduler(),
      hasFolderAccess,
      _FakeRunner(),
    ),
  ),
  gate: Gate(() => 2),
  folderLock: AsyncMutex(),
  library: library,
  catalog: Catalog(),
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
  hasFolderAccess: hasFolderAccess,
  pickFolder: pickFolder ?? () async => null,
  pickImage: () async => null,
  coverDirectory: Directory(p.join(temp.path, 'files', 'covers')),
  saveCoverToDownloads: (_, _) async => 'Downloads/cover.jpg',
  imageBounds: (_) async => (width: 2, height: 2),
  requestNotifications: () async => true,
  renameDocument: (uri, newName) => renameDocument(uri, newName),
  deleteDocument: (_) async {},
  pageSizes: (paths) async => [
    for (final _ in paths) (ratio: 0.5, sourceWidth: 0, sourceHeight: 0),
  ],
);

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist-manage'));
  tearDown(() => temp.deleteSync(recursive: true));

  group('chapter renaming', () {
    test(
      'renames the file, keeps identity and reading progress, and persists',
      () async {
        final file = File(p.join(temp.path, 'library.json'));
        final library = Library(file);
        const url = 'https://go-manga.com/story';
        const chapterUrl = 'https://go-manga.com/c1';
        final series =
            Series(
                url: url,
                title: 'Story',
                chapters: const [
                  MangaChapter(
                    title: 'Chapter 1',
                    url: chapterUrl,
                    mangaDexChapterId: 'md-1',
                  ),
                ],
                downloads: {
                  chapterUrl: (
                    uri: 'content://tree/doc/c1',
                    name: '01, Story.cbz',
                  ),
                },
              )
              ..pages[chapterUrl] = 4
              ..read.add(chapterUrl)
              ..lastChapterUrl = chapterUrl;
        library.series[url] = series;
        final controller = _controller(
          temp,
          library,
          renameDocument: (uri, name) async =>
              (uri: 'content://tree/doc/c1-renamed', name: name),
          hasFolderAccess: (_) async => true,
        );
        addTearDown(controller.dispose);

        expect(
          await controller.renameChapter(
            series,
            chapterUrl,
            ' 01, Story (fan).cbz ',
          ),
          isTrue,
        );
        expect(controller.problem, isNull);
        final entry = series.downloads[chapterUrl]!;
        expect(entry.name, '01, Story (fan).cbz');
        expect(entry.uri, 'content://tree/doc/c1-renamed');
        expect(series.pages[chapterUrl], 4);
        expect(series.read, contains(chapterUrl));
        expect(series.lastChapterUrl, chapterUrl);
        expect(series.chapters.single.mangaDexChapterId, 'md-1');

        await library.flush();
        final reopened = Library(file);
        expect(
          reopened.series[url]!.downloads[chapterUrl]!.name,
          '01, Story (fan).cbz',
        );
        expect(
          reopened.series[url]!.downloads[chapterUrl]!.uri,
          'content://tree/doc/c1-renamed',
        );
        expect(reopened.series[url]!.pages[chapterUrl], 4);
        expect(reopened.series[url]!.read, contains(chapterUrl));
      },
    );

    test('rejects invalid names without touching the file', () async {
      final file = File(p.join(temp.path, 'library.json'));
      final library = Library(file);
      const url = 'https://go-manga.com/story';
      const chapterUrl = 'https://go-manga.com/c1';
      final series = Series(
        url: url,
        title: 'Story',
        chapters: const [MangaChapter(title: 'Chapter 1', url: chapterUrl)],
        downloads: {
          chapterUrl: (uri: 'content://tree/doc/c1', name: 'old.cbz'),
        },
      );
      library.series[url] = series;
      final renameCalls = <String>[];
      final controller = _controller(
        temp,
        library,
        renameDocument: (uri, name) async {
          renameCalls.add(name);
          return (uri: uri, name: name);
        },
        hasFolderAccess: (_) async => true,
      );
      addTearDown(controller.dispose);

      expect(await controller.renameChapter(series, chapterUrl, '  '), isFalse);
      expect(controller.problem, contains('1 and 120'));
      expect(
        await controller.renameChapter(series, chapterUrl, '../escape.cbz'),
        isFalse,
      );
      expect(controller.problem, contains('slashes'));
      expect(
        await controller.renameChapter(series, chapterUrl, 'bad/name.cbz'),
        isFalse,
      );
      expect(renameCalls, isEmpty);
      expect(series.downloads[chapterUrl]!.name, 'old.cbz');
      expect(series.downloads[chapterUrl]!.uri, 'content://tree/doc/c1');
    });

    test(
      'a failed rename keeps the previous entry and reports a problem',
      () async {
        final file = File(p.join(temp.path, 'library.json'));
        final library = Library(file);
        const url = 'https://go-manga.com/story';
        const chapterUrl = 'https://go-manga.com/c1';
        final series = Series(
          url: url,
          title: 'Story',
          chapters: const [MangaChapter(title: 'Chapter 1', url: chapterUrl)],
          downloads: {
            chapterUrl: (uri: 'content://tree/doc/c1', name: 'old.cbz'),
          },
        );
        library.series[url] = series;
        final controller = _controller(
          temp,
          library,
          renameDocument: (_, _) async => null,
          hasFolderAccess: (_) async => true,
        );
        addTearDown(controller.dispose);

        expect(
          await controller.renameChapter(series, chapterUrl, 'new.cbz'),
          isFalse,
        );
        expect(controller.problem, contains('could not be renamed'));
        expect(series.downloads[chapterUrl]!.name, 'old.cbz');
        expect(series.downloads[chapterUrl]!.uri, 'content://tree/doc/c1');
      },
    );

    test('local-folder chapters keep their folder file names', () async {
      final file = File(p.join(temp.path, 'library.json'));
      final library = Library(file);
      final url = localSeriesUrl('m1');
      const chapterUrl = 'local://chapter/c1';
      final series = Series(
        url: url,
        title: 'Local',
        chapters: const [MangaChapter(title: 'Chapter 1', url: chapterUrl)],
        downloads: {
          chapterUrl: (uri: 'content://tree/c1', name: 'Chapter 1.cbz'),
        },
      );
      library.series[url] = series;
      final controller = _controller(
        temp,
        library,
        renameDocument: (uri, name) async => (uri: uri, name: name),
        hasFolderAccess: (_) async => true,
      );
      addTearDown(controller.dispose);

      expect(
        await controller.renameChapter(series, chapterUrl, 'renamed.cbz'),
        isFalse,
      );
      expect(controller.problem, contains('Local folder'));
      expect(series.downloads[chapterUrl]!.name, 'Chapter 1.cbz');
    });
  });

  group('download destination', () {
    test(
      'a per-download override is stored on the batch and used for scheduling',
      () async {
        final file = File(p.join(temp.path, 'library.json'));
        final library = Library(file);
        const url = 'https://go-manga.com/story';
        final series = Series(
          url: url,
          title: 'Story',
          chapters: const [
            MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
            MangaChapter(title: 'Chapter 2', url: 'https://go-manga.com/c2'),
          ],
        );
        library.series[url] = series;
        final controller = _controller(
          temp,
          library,
          renameDocument: (_, _) async => null,
          hasFolderAccess: (_) async => true,
          pickFolder: () async =>
              (uri: 'content://tree/global', name: 'Global Downloads'),
        );
        addTearDown(controller.dispose);

        final started = await controller.download(
          series,
          const [
            MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
          ],
          destination: (
            uri: 'content://tree/override',
            name: 'Override Folder',
          ),
        );
        expect(started, isTrue);
        final manifest = controller.queue.readAll().single;
        expect(manifest.destinationUri, 'content://tree/override');

        // The override is one-time: the global default stays untouched and a plain
        // download lands there.
        expect(library.destinationUri, isNull);
      },
    );

    test('already downloaded chapters are never queued again', () async {
      final file = File(p.join(temp.path, 'library.json'));
      final library = Library(file);
      const url = 'https://go-manga.com/story';
      final series = Series(
        url: url,
        title: 'Story',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
          MangaChapter(title: 'Chapter 2', url: 'https://go-manga.com/c2'),
        ],
        downloads: {
          'https://go-manga.com/c1': (
            uri: 'content://tree/doc/c1',
            name: 'Chapter 1.cbz',
          ),
        },
      );
      library.series[url] = series;
      library.destinationUri = 'content://tree/global';
      library.destinationName = 'Global Downloads';
      final controller = _controller(
        temp,
        library,
        renameDocument: (_, _) async => null,
        hasFolderAccess: (_) async => true,
      );
      addTearDown(controller.dispose);

      final started = await controller.download(
        series,
        series.chapters,
        destination: (uri: 'content://tree/override', name: 'Override Folder'),
      );
      expect(started, isTrue);
      final manifest = controller.queue.readAll().single;
      expect(manifest.chapters.map((it) => it.url), [
        'https://go-manga.com/c2',
      ]);
      expect(manifest.destinationUri, 'content://tree/override');
    });

    test('an inaccessible destination fails the download cleanly', () async {
      final file = File(p.join(temp.path, 'library.json'));
      final library = Library(file);
      const url = 'https://go-manga.com/story';
      final series = Series(
        url: url,
        title: 'Story',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
        ],
      );
      library.series[url] = series;
      final controller = _controller(
        temp,
        library,
        renameDocument: (_, _) async => null,
        hasFolderAccess: (uri) async => uri != 'content://tree/locked',
      );
      addTearDown(controller.dispose);

      final started = await controller.download(
        series,
        series.chapters,
        destination: (uri: 'content://tree/locked', name: 'Locked'),
      );
      expect(started, isFalse);
      expect(controller.problem, contains('not accessible'));
      expect(controller.queue.readAll(), isEmpty);
    });
  });
  group('story renaming', () {
    test(
      'renames the title, persists, and survives a source refresh',
      () async {
        final file = File(p.join(temp.path, 'library.json'));
        final library = Library(file);
        const url = 'https://go-manga.com/story';
        final series =
            Series(
                url: url,
                title: 'Old Name',
                chapters: const [
                  MangaChapter(
                    title: 'Chapter 1',
                    url: 'https://go-manga.com/c1',
                  ),
                ],
                downloads: {
                  'https://go-manga.com/c1': (
                    uri: 'content://tree/c1',
                    name: 'c1.cbz',
                  ),
                },
              )
              ..pages['https://go-manga.com/c1'] = 5
              ..read.add('https://go-manga.com/c1');
        library.series[url] = series;
        final controller = _controller(
          temp,
          library,
          renameDocument: (_, _) async => null,
          hasFolderAccess: (_) async => true,
        );
        addTearDown(controller.dispose);

        expect(
          await controller.renameSeries(series, '  New Story Title '),
          isTrue,
        );
        expect(series.title, 'New Story Title');
        expect(series.customTitle, 'New Story Title');

        await library.flush();
        final reopened = Library(file);
        expect(reopened.series[url]!.title, 'New Story Title');
        expect(reopened.series[url]!.customTitle, 'New Story Title');

        // A source refresh with a different title keeps the user's override.
        final merged = reopened.merge(Series(url: url, title: 'Fetched Name'));
        expect(merged.url, url);
        expect(merged.title, 'New Story Title');
        expect(merged.customTitle, 'New Story Title');
        expect(merged.pages, {'https://go-manga.com/c1': 5});
        expect(merged.read, {'https://go-manga.com/c1'});
        expect(merged.downloads['https://go-manga.com/c1'], (
          uri: 'content://tree/c1',
          name: 'c1.cbz',
        ));
      },
    );

    test('local rescans keep a renamed title', () async {
      final file = File(p.join(temp.path, 'library.json'));
      final library = Library(file);
      final url = localSeriesUrl('m1');
      library.series[url] = Series(
        url: url,
        title: 'Folder Name',
        customTitle: 'My Renamed Local',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'local://chapter/c1'),
        ],
      )..pages['local://chapter/c1'] = 2;
      await library.save();
      await library.flush();

      await library.replaceLocalSeries([
        Series(
          url: url,
          title: 'Folder Name',
          chapters: const [
            MangaChapter(title: 'Chapter 1', url: 'local://chapter/c1'),
          ],
        ),
      ]);
      expect(library.series[url]!.title, 'My Renamed Local');
      expect(library.series[url]!.customTitle, 'My Renamed Local');
      expect(library.series[url]!.pages['local://chapter/c1'], 2);
    });

    test('rejects an empty or too long title', () async {
      final library = Library(File(p.join(temp.path, 'library.json')));
      const url = 'https://go-manga.com/story';
      final series = Series(url: url, title: 'Old Name');
      library.series[url] = series;
      final controller = _controller(
        temp,
        library,
        renameDocument: (_, _) async => null,
        hasFolderAccess: (_) async => true,
      );
      addTearDown(controller.dispose);

      expect(await controller.renameSeries(series, '   '), isFalse);
      expect(controller.problem, contains('1 and 120'));
      expect(await controller.renameSeries(series, 'x' * 121), isFalse);
      expect(controller.problem, contains('1 and 120'));
      expect(series.title, 'Old Name');
      expect(series.customTitle, isNull);
    });

    test(
      'duplicate titles stay separate and keep their own progress',
      () async {
        final file = File(p.join(temp.path, 'library.json'));
        final library = Library(file);
        const firstUrl = 'https://go-manga.com/first';
        const secondUrl = 'https://go-manga.com/second';
        final first = Series(
          url: firstUrl,
          title: 'Shared Name',
          chapters: const [],
        )..pages['first-c1'] = 3;
        final second =
            Series(url: secondUrl, title: 'Other Name', chapters: const [])
              ..pages['second-c1'] = 7
              ..read.add('second-c1');
        library.series[firstUrl] = first;
        library.series[secondUrl] = second;
        final controller = _controller(
          temp,
          library,
          renameDocument: (_, _) async => null,
          hasFolderAccess: (_) async => true,
        );
        addTearDown(controller.dispose);

        expect(await controller.renameSeries(second, 'Shared Name'), isTrue);
        expect(library.series.length, 2);
        expect(first.url, firstUrl);
        expect(second.url, secondUrl);
        expect(first.pages, {'first-c1': 3});
        expect(second.pages, {'second-c1': 7});
        expect(second.read, {'second-c1'});

        await library.flush();
        final reopened = Library(file);
        expect(reopened.series[firstUrl]!.title, 'Shared Name');
        expect(reopened.series[firstUrl]!.pages, {'first-c1': 3});
        expect(reopened.series[secondUrl]!.title, 'Shared Name');
        expect(reopened.series[secondUrl]!.pages, {'second-c1': 7});
      },
    );

    testWidgets('story page rename action updates the title and persists it', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final file = File(p.join(temp.path, 'library.json'));
      final library = Library(file);
      final url = localSeriesUrl('m1');
      final series = Series(
        url: url,
        title: 'Local Story',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'local://chapter/c1'),
        ],
      );
      library.series[url] = series;
      final controller = _controller(
        temp,
        library,
        renameDocument: (_, _) async => null,
        hasFolderAccess: (_) async => true,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(home: SeriesScreen(controller, url, fromLibrary: true)),
      );
      await tester.pump();
      expect(find.byTooltip('Rename story'), findsOneWidget);
      expect(find.text('Local Story'), findsWidgets);

      await tester.tap(find.byTooltip('Rename story'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField), '  Renamed Story  ');
      await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();

      expect(series.title, 'Renamed Story');
      expect(series.customTitle, 'Renamed Story');
      expect(find.text('Renamed Story'), findsWidgets);
      expect(find.text('Local Story'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
