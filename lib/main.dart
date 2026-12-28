import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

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
import 'src/library/local_library.dart';
import 'src/page_transfer.dart';
import 'src/scheduling.dart';
import 'src/ui/app.dart';
import 'src/ui/ram_pages.dart';

/// Also the entry point of the engine that background jobs start without a view.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(PanelistBootstrap(initialize: _initialize));
}

Future<AppController> _initialize() async {
  final info = await platformInfo();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 32 * mib;
  // Sources see the same user agent the platform's own HTTP stack would send.
  if (info.userAgent != null) sharedHttpClient.userAgent = info.userAgent;
  final windowBudget = pageWindowBudgetFor(
    lowRamDevice: info.isLowRamDevice,
    totalMemoryBytes: info.totalMem,
    memoryClassMb: info.memoryClass,
  );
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
        packager: const ChapterPackager(
          AndroidPackagerBackend(),
          webpEncoder: AndroidWebPImageEncoder(),
        ),
        compressionMode: () => library.compressionMode,
        transfer: transfer,
        folderLock: folderLock,
        reportProgress: (batchId, text) => reportProgress(slot, batchId, text),
      ),
    ),
  );
  final localLibrary = LocalLibrary(
    list: (treeUri, folderId) async => folderId == null
        ? await AndroidSafDocumentTree(treeUri).list()
        : await listChildren(treeUri, folderId),
    copyDocument: copyDocument,
    coverCache: Directory(
      p.join(Directory(info.cacheRoot).parent.path, 'local_covers'),
    ),
  );
  await serveScheduler(
    SchedulerAdapters(
      queue,
      gate,
      (slot, batchId) => reportProgress(slot, batchId, 'Waiting in queue'),
    ),
  );
  final controller = AppController(
    queue: queue,
    gate: gate,
    folderLock: folderLock,
    folderAccess: const AndroidLibraryFolderAccess(),
    appVersion: info.appVersion,

    library: library,
    catalog: Catalog(),
    pages: ChapterPages(
      Directory(info.cacheRoot),
      copyDocument: copyDocument,
      renderPdf: renderPdf,
    ),
    localLibrary: localLibrary,
    hasFolderAccess: hasFolderAccess,
    pickFolder: pickFolder,
    pickImage: pickImage,
    coverDirectory: Directory(
      p.join(Directory(info.libraryPath).parent.path, 'covers'),
    ),
    saveCoverToDownloads: saveCoverToDownloads,
    imageBounds: (file) => const AndroidPackagerBackend().bounds(file),
    requestNotifications: requestNotificationPermission,
    renameDocument: renameDocument,
    deleteDocument: deleteDocument,
    pageSizes: _pageSizeCatalog.resolve,
    pageWindowBudgetBytes: windowBudget,
  );
  await controller.validateStorage();
  return controller;
}

final _pageSizeCatalog = PageMetadataCache(boundsAll: boundsList);
