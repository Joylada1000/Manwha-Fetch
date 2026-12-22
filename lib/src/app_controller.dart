import 'dart:async';

import 'package:flutter/foundation.dart';

import 'batch_model.dart';
import 'async_mutex.dart';
import 'chapter.dart';
import 'download_queue.dart';
import 'failures.dart';
import 'library/catalog.dart';
import 'library/chapter_pages.dart';
import 'library/library.dart';

/// What the screens share: the library, the download batch and the catalog.
class AppController extends ChangeNotifier {
  AppController({
    required this.queue,
    required this.gate,
    required this.library,
    required this.catalog,
    required this.pages,
    required this.pickFolder,
    required this.requestNotifications,
    required this.deleteDocument,
    required this.pageSizes,
    required this.folderLock,
  });

  final DownloadQueue queue;
  final Gate gate;
  final AsyncMutex folderLock;
  final Library library;
  final Catalog catalog;
  final ChapterPages pages;
  final Future<({String uri, String name})?> Function() pickFolder;
  final Future<bool> Function() requestNotifications;
  final Future<void> Function(String uri) deleteDocument;

  /// Width over height of each page image.
  final Future<List<double>> Function(List<String> paths) pageSizes;

  /// Every batch not cleared from the Downloads tab, active ones first.
  var batches = <BatchManifest>[];
  String? problem;
  var busy = false;
  Timer? _poll;

  int get activeCount => batches.where((it) => it.ownsActiveSlot).length;

  /// Reconciles with the scheduler and keeps watching active batches.
  Future<void> refresh() async {
    try {
      await queue.reconcile();
      problem = null;
    } catch (failure) {
      problem = failureMessage(failure) ?? 'Batch recovery is unavailable.';
    }
    _sync();
  }

  void pause() {
    _poll?.cancel();
    _poll = null;
  }

  void _sync() {
    try {
      final all = queue.readAll();
      library.absorb(all);
      final shown = all.where((it) => it.ownsActiveSlot || !library.dismissed.contains(it.batchId)).toList();
      batches = [...shown.where((it) => it.ownsActiveSlot), ...shown.where((it) => !it.ownsActiveSlot)];
    } catch (failure) {
      problem = failureMessage(failure);
    }
    if (activeCount > 0) {
      _poll ??= Timer.periodic(const Duration(milliseconds: 750), (_) => _sync());
    } else {
      pause();
    }
    notifyListeners();
  }

  /// Where the chapter stands in an active batch.
  ChapterRunState? stateOf(Series series, String chapterUrl) {
    for (final batch in batches) {
      if (!batch.ownsActiveSlot || batch.storyUrl != series.url) continue;
      final chapter = batch.chapters.where((it) => it.url == chapterUrl).firstOrNull;
      if (chapter != null) return chapter.state;
    }
    return null;
  }

  Future<bool> chooseFolder() async {
    final folder = await pickFolder();
    if (folder == null) return false;
    library
      ..destinationUri = folder.uri
      ..destinationName = folder.name
      ..save();
    notifyListeners();
    return true;
  }

  /// Queues a series' chapters; asks for a folder first when none is usable.
  Future<bool> download(Series series, List<MangaChapter> chapters) => _act(() async {
    if (library.destinationUri == null && !await chooseFolder()) return false;
    await requestNotifications();
    library.save();
    try {
      final added = await queue.add(
        BatchRequest(
          storyUrl: series.url,
          outputFormat: library.format,
          destinationUri: library.destinationUri!,
          chapters: [
            for (final it in chapters)
              if (stateOf(series, it.url) == null) it,
          ],
          chapterConcurrency: library.chapterConcurrency,
        ),
      );
      if (!added.ownsActiveSlot) throw IoFailure(added.error ?? 'Could not schedule the download.');
    } on FolderAccessException {
      library.destinationUri = library.destinationName = null;
      library.save();
      rethrow;
    }
    return true;
  }, 'Could not schedule the download.');

  Future<bool> retry(String batchId) => _act(() async {
    final next = await queue.retry(batchId);
    library.dismissed.add(batchId);
    library.save();
    return next.ownsActiveSlot;
  }, 'Could not retry the download.');

  Future<bool> cancel(String batchId) => _act(() async {
    await queue.cancel(batchId);
    return true;
  }, 'Could not cancel the download.');

  void clearFinished() {
    library.dismissed.addAll(batches.where((it) => !it.ownsActiveSlot).map((it) => it.batchId));
    library.save();
    _sync();
  }

  Future<bool> _act(Future<bool> Function() action, String fallback) async {
    if (busy) return false;
    busy = true;
    problem = null;
    notifyListeners();
    var ok = false;
    try {
      ok = await action();
    } catch (failure) {
      problem = failureMessage(failure) ?? fallback;
    }
    busy = false;
    _sync();
    return ok;
  }

  Future<Series> load(String url) async {
    final series = library.merge(await catalog.fetch(url));
    if (series.inLibrary) library.save();
    notifyListeners();
    return series;
  }

  void toggleSaved(Series series) {
    series.saved = !series.saved;
    library.series[series.url] = series;
    library.save();
    notifyListeners();
  }

  Future<void> remove(Series series, String chapterUrl) async {
    final download = series.downloads[chapterUrl];
    if (download == null) return;
    try {
      // Never while a batch is checking the folder's contents.
      await folderLock.withLock(() => deleteDocument(download.uri));
    } catch (failure) {
      problem = failureMessage(failure);
    }
    library.forgetDownload(series, chapterUrl);
    notifyListeners();
  }

  void recordProgress(Series series, String chapterUrl, int page, {required bool finished}) {
    series
      ..pages[chapterUrl] = page
      ..lastChapterUrl = chapterUrl
      ..openedAt = DateTime.now().millisecondsSinceEpoch;
    if (finished) series.read.add(chapterUrl);
    library.save();
    notifyListeners();
  }

  void settingsChanged(void Function(Library) change) {
    change(library);
    library.save();
    gate.admit();
    notifyListeners();
  }

  ChapterOutputFormat get format => library.format;

  @override
  void dispose() {
    pause();
    super.dispose();
  }
}
