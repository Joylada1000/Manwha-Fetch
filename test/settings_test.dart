import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/app_controller.dart';
import 'package:panelist/src/async_mutex.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/compression.dart';
import 'package:panelist/src/download_queue.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/library/local_library.dart';
import 'package:panelist/src/manga_dex_language.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:panelist/src/ui/settings_screen.dart';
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

AppController _controller(Directory temp, Library library) => AppController(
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
  catalog: Catalog(),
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

void main() {
  testWidgets(
    'Compression settings explain both modes, show selection and persist',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('panelist-settings');
      addTearDown(() => temp.deleteSync(recursive: true));
      tester.view.physicalSize = const Size(430, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final file = File(p.join(temp.path, 'library.json'));
      final library = Library(file);
      final controller = _controller(temp, library);
      addTearDown(controller.dispose);

      await tester.pumpWidget(MaterialApp(home: SettingsScreen(controller)));
      await tester.pump();

      expect(find.text('Compression'), findsOneWidget);
      expect(find.text('Original'), findsOneWidget);
      expect(find.text('WebP'), findsOneWidget);
      expect(find.textContaining('No WebP conversion'), findsOneWidget);
      expect(find.textContaining('quality 80'), findsOneWidget);

      ListTile tile(String title) => tester.widget<ListTile>(
        find.ancestor(of: find.text(title), matching: find.byType(ListTile)),
      );
      expect(tile('Original').selected, isTrue);
      expect(tile('WebP').selected, isFalse);

      await tester.tap(find.text('WebP'));
      await tester.pump();
      expect(library.compressionMode, CompressionMode.webp);
      expect(tile('Original').selected, isFalse);
      expect(tile('WebP').selected, isTrue);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      expect(Library(file).compressionMode, CompressionMode.webp);

      await tester.tap(find.text('Original'));
      await tester.pump();
      expect(library.compressionMode, CompressionMode.original);
      expect(tile('Original').selected, isTrue);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      expect(Library(file).compressionMode, CompressionMode.original);
    },
  );

  testWidgets(
    'MangaDex chapter language defaults to English, changes and persists',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync(
        'panelist-settings-language',
      );
      addTearDown(() => temp.deleteSync(recursive: true));
      tester.view.physicalSize = const Size(430, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final file = File(p.join(temp.path, 'library.json'));
      final library = Library(file);
      final controller = _controller(temp, library);
      addTearDown(controller.dispose);

      await tester.pumpWidget(MaterialApp(home: SettingsScreen(controller)));
      await tester.pump();

      final dropdown = find.byType(DropdownButton<MangaDexLanguage>);
      expect(find.text('MangaDex'), findsOneWidget);
      expect(find.text('Chapter language'), findsOneWidget);
      expect(library.mangaDexLanguage, MangaDexLanguage.english);
      expect(
        tester.widget<DropdownButton<MangaDexLanguage>>(dropdown).value,
        MangaDexLanguage.english,
      );

      await tester.ensureVisible(dropdown);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Japanese').last);
      await tester.pumpAndSettle();

      expect(library.mangaDexLanguage, MangaDexLanguage.japanese);
      expect(
        tester.widget<DropdownButton<MangaDexLanguage>>(dropdown).value,
        MangaDexLanguage.japanese,
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      expect(Library(file).mangaDexLanguage, MangaDexLanguage.japanese);
    },
  );

  testWidgets('About shows the installed app version', (tester) async {
    final temp = Directory.systemTemp.createTempSync(
      'panelist-settings-version',
    );
    addTearDown(() => temp.deleteSync(recursive: true));
    tester.view.physicalSize = const Size(430, 2800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = _controller(
      temp,
      Library(File(p.join(temp.path, 'library.json'))),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(MaterialApp(home: SettingsScreen(controller)));
    await tester.pump();

    expect(find.text('About'), findsOneWidget);
    expect(find.text('App version'), findsOneWidget);
    expect(find.text('0.2.13 (24)'), findsOneWidget);
  });
}
