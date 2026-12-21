import 'dart:io';

import 'package:flutter/material.dart';

import 'src/adapters.dart';
import 'src/android/platform.dart';
import 'src/app_controller.dart';
import 'src/batch_runner.dart';
import 'src/async_mutex.dart';
import 'src/chapter_packager.dart';
import 'src/download_queue.dart';
import 'src/http_transport.dart';
import 'src/library/catalog.dart';
import 'src/library/chapter_pages.dart';
import 'src/library/library.dart';
import 'src/page_transfer.dart';
import 'src/scheduling.dart';
import 'src/ui/app.dart';

/// Also the entry point of the engine that background jobs start without a view.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final info = await platformInfo();
  // Sources see the same user agent the platform's own HTTP stack would send.
  if (info.userAgent != null) sharedHttpClient.userAgent = info.userAgent;
  final library = Library(File(info.libraryPath));
  final gate = Gate(() => library.seriesAtOnce);
  final folderLock = AsyncMutex();
  final transfer = PageTransfer(workers: () => library.pagesAtOnce);
  final queue = DownloadQueue(
    Directory(info.batchRoot),
    (slot, store, root) => SchedulingCoordinator(
      store,
      AndroidSchedulingBackend(info.sdkInt, slot, () => library.wifiOnly),
      hasFolderAccess,
      UpMangaBatchRunner(
        batchRoot: root,
        folderAccess: hasFolderAccess,
        openTree: AndroidSafDocumentTree.new,
        packager: const ChapterPackager(AndroidPackagerBackend()),
        transfer: transfer,
        folderLock: folderLock,
        reportProgress: (batchId, text) => reportProgress(slot, batchId, text),
      ),
    ),
  );
  await serveScheduler(
    SchedulerAdapters(queue, gate, (slot, batchId) => reportProgress(slot, batchId, 'Waiting in queue')),
  );
  runApp(
    PanelistApp(
      controller: AppController(
        queue: queue,
        gate: gate,
        folderLock: folderLock,

        library: library,
        catalog: Catalog(),
        pages: ChapterPages(Directory(info.cacheRoot), copyDocument: copyDocument, renderPdf: renderPdf),
        pickFolder: pickFolder,
        requestNotifications: requestNotificationPermission,
        deleteDocument: deleteDocument,
        pageSizes: _pageSizes,
      ),
    ),
  );
}

Future<List<double>> _pageSizes(List<String> paths) async {
  const backend = AndroidPackagerBackend();
  final ratios = <double>[];
  for (final path in paths) {
    final size = await backend.bounds(File(path));
    ratios.add(size.width > 0 && size.height > 0 ? size.width / size.height : 0.7);
  }
  return ratios;
}
