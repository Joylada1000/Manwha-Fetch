import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/app_controller.dart';
import 'package:panelist/src/async_mutex.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/download_queue.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/library/local_library.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:panelist/src/ui/app.dart';
import 'package:panelist/src/ui/loading_screen.dart';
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

AppController _controller(Directory temp) {
  final library = Library(File(p.join(temp.path, 'library.json')))
    ..destinationUri = 'content://tree/main'
    ..destinationName = 'Main Folder';
  return AppController(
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
    coverCache: Directory(p.join(temp.path, 'local-covers')),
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
}

void main() {
  testWidgets('loading screen shows brand, indicator and status', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: LoadingScreen(slowAfter: Duration(hours: 1))),
    );
    await tester.pump(const Duration(milliseconds: 1200));

    expect(find.byKey(const ValueKey('loading-screen')), findsOneWidget);
    expect(find.byKey(const ValueKey('loading-logo')), findsOneWidget);
    expect(find.text('Panelist'), findsOneWidget);
    expect(find.byKey(const ValueKey('loading-indicator')), findsOneWidget);
    expect(find.text('Opening your library'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('loading screen updates its message on slow startup', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: LoadingScreen(slowAfter: Duration(milliseconds: 400)),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Opening your library'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Still getting things ready'), findsOneWidget);
    expect(find.text('Opening your library'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('loading screen respects reduced motion', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: LoadingScreen(slowAfter: Duration(hours: 1)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('loading-logo')), findsOneWidget);
    expect(find.text('Panelist'), findsOneWidget);
    expect(find.text('Opening your library'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('bootstrap keeps loading visible until initialization finishes', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync('panelist-bootstrap-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final ready = Completer<AppController>();
    await tester.pumpWidget(PanelistBootstrap(initialize: () => ready.future));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byKey(const ValueKey('loading-screen')), findsOneWidget);
    expect(find.byKey(const ValueKey('home')), findsNothing);

    final controller = _controller(temp);
    ready.complete(controller);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('loading-screen')), findsNothing);
    expect(find.byKey(const ValueKey('home')), findsOneWidget);
    expect(find.text('Library'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('bootstrap shows an error and recovers on retry', (tester) async {
    final temp = Directory.systemTemp.createTempSync('panelist-retry-');
    addTearDown(() => temp.deleteSync(recursive: true));
    var attempts = 0;
    await tester.pumpWidget(
      PanelistBootstrap(
        initialize: () async {
          attempts++;
          if (attempts == 1) throw StateError('Library storage unavailable');
          return _controller(temp);
        },
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('Could not open your library'), findsOneWidget);
    expect(find.textContaining('Library storage unavailable'), findsOneWidget);

    await tester.tap(find.text('Try again'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.byKey(const ValueKey('home')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
