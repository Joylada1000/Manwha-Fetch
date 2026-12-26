import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'batch_model.dart';
import 'async_mutex.dart';
import 'chapter.dart';
import 'download_queue.dart';
import 'failures.dart';
import 'library/catalog.dart';
import 'library/chapter_pages.dart';
import 'library/library.dart';
import 'library/local_library.dart';
import 'random_id.dart';

/// What the screens share: the library, the download batch and the catalog.
class AppController extends ChangeNotifier {
  AppController({
    required this.queue,
    required this.gate,
    required this.library,
    required this.catalog,
    required this.pages,
    required this.localLibrary,
    required this.hasFolderAccess,
    required this.pickFolder,
    required this.pickImage,
    required this.coverDirectory,
    required this.imageBounds,
    required this.requestNotifications,
    required this.renameDocument,
    required this.deleteDocument,
    required this.pageSizes,
    required this.folderLock,
    this.pageWindowBudgetBytes = 128 * 1024 * 1024,
  });

  final DownloadQueue queue;
  final Gate gate;
  final AsyncMutex folderLock;
  final Library library;
  final Catalog catalog;
  final ChapterPages pages;
  final LocalLibrary localLibrary;
  final Future<bool> Function(String uri) hasFolderAccess;
  final Future<({String uri, String name})?> Function() pickFolder;
  final Future<({String uri, String name, String? mime})?> Function() pickImage;
  final Directory coverDirectory;
  final Future<({int width, int height})> Function(File file) imageBounds;
  final Future<bool> Function() requestNotifications;

  /// Renames a downloaded document; returns its new uri and name.
  final Future<({String uri, String name})?> Function(String uri, String newName) renameDocument;
  final Future<void> Function(String uri) deleteDocument;

  /// Width/height ratio and source dimensions of each page image.
  final Future<List<PageMetadata>> Function(List<String> paths) pageSizes;

  /// Budget for decoded pages held around the reader position; tiered by device RAM.
  final int pageWindowBudgetBytes;

  /// Every batch not cleared from the Downloads tab, active ones first.
  var batches = <BatchManifest>[];
  String? problem;
  var busy = false;
  var _scanningLocal = false;
  Timer? _poll;
  String _lastFingerprint = '';
  String? _lastProblem;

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
    await refreshLocal();
  }

  void pause() {
    _poll?.cancel();
    _poll = null;
  }

  void _sync() {
    String? caught;
    try {
      final all = queue.readAll();
      library.absorb(all);
      final shown = all.where((it) => it.ownsActiveSlot || !library.dismissed.contains(it.batchId)).toList();
      batches = [...shown.where((it) => it.ownsActiveSlot), ...shown.where((it) => !it.ownsActiveSlot)];
    } catch (failure) {
      caught = failureMessage(failure);
      problem = caught;
    }
    if (activeCount > 0) {
      _poll ??= Timer.periodic(const Duration(milliseconds: 750), (_) => _sync());
    } else {
      pause();
    }
    // Rebuild screens only when the visible batch state actually changed, not
    // on every 750 ms poll of an idle or unchanged queue.
    final fingerprint = [
      for (final batch in batches)
        '${batch.batchId}|${batch.state.name}|${batch.ownsActiveSlot}|${batch.error}|'
            '[${batch.chapters.map((it) => '${it.url}=${it.state.name}:${it.pagesCompleted}/${it.totalPages}:${it.error}').join(',')}]',
    ].join(';');
    if (fingerprint == _lastFingerprint && caught == _lastProblem) return;
    _lastFingerprint = fingerprint;
    _lastProblem = caught;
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

  /// Chooses the local library root, then scans its manga folders.
  Future<bool> chooseLocalFolder() => _act(() async {
    final folder = await pickFolder();
    if (folder == null) return false;
    library
      ..localFolderUri = folder.uri
      ..localFolderName = folder.name
      ..save();
    await refreshLocal();
    return problem == null;
  }, 'Could not read the local folder.');

  /// Rescans the chosen local folder and updates its shelf entries.
  Future<void> refreshLocal() async {
    final uri = library.localFolderUri;
    if (uri == null || _scanningLocal) return;
    _scanningLocal = true;
    try {
      if (!await hasFolderAccess(uri)) {
        problem = 'Local folder access was revoked. Choose it again.';
      } else {
        final scanned = await localLibrary.scan(uri);
        if (library.localFolderUri == uri) {
          await library.replaceLocalSeries(scanned);
          problem = null;
        }
      }
    } catch (failure) {
      problem = failureMessage(failure) ?? 'Could not read the local folder.';
    } finally {
      _scanningLocal = false;
      notifyListeners();
    }
  }

  /// Picks a one-time destination for the next download without changing the global default.
  Future<({String uri, String name})?> chooseDownloadDestination() async {
    final folder = await pickFolder();
    if (folder == null) return null;
    if (!await hasFolderAccess(folder.uri)) {
      problem = 'The chosen folder is not accessible. Choose it again.';
      return null;
    }
    return folder;
  }

  /// Queues a series' chapters. Uses [destination] for this batch when given,
  /// otherwise the library's global default (asking for one when none exists).
  /// Chapters already downloaded are never queued again.
  Future<bool> download(Series series, List<MangaChapter> chapters, {({String uri, String name})? destination}) =>
      _act(() async {
        var dest = destination;
        if (dest == null) {
          if (library.destinationUri == null && !await chooseFolder()) return false;
          dest = (uri: library.destinationUri!, name: library.destinationName ?? '');
        }
        if (!await hasFolderAccess(dest.uri)) {
          throw const FolderAccessException('The destination folder is not accessible.');
        }
        await requestNotifications();
        library.save();
        try {
          final added = await queue.add(
            BatchRequest(
              storyUrl: series.url,
              outputFormat: library.format,
              destinationUri: dest.uri,
              chapters: [
                for (final it in chapters)
                  if (!series.downloads.containsKey(it.url) && stateOf(series, it.url) == null) it,
              ],
              chapterConcurrency: library.chapterConcurrency,
            ),
          );
          if (!added.ownsActiveSlot) throw IoFailure(added.error ?? 'Could not schedule the download.');
        } on FolderAccessException {
          if (destination == null) {
            library.destinationUri = library.destinationName = null;
            library.save();
          }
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
    if (url.startsWith(localSeriesPrefix)) {
      final existing = library.series[url];
      if (existing != null) return existing;
      throw const PermanentBatchFailure('This local manga is no longer available.');
    }
    final series = library.merge(await catalog.fetch(url, language: library.mangaDexLanguage));
    notifyListeners();
    return series;
  }

  static const _coverExtensions = {'jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp'};

  static String _coverExtension(String name, String? mime) {
    final extension = p.extension(name).replaceFirst('.', '').toLowerCase();
    if (_coverExtensions.contains(extension)) return extension;
    return switch (mime?.toLowerCase()) {
      'image/png' => 'png',
      'image/webp' => 'webp',
      'image/gif' => 'gif',
      'image/bmp' || 'image/x-ms-bmp' => 'bmp',
      _ => 'jpg',
    };
  }

  /// Lets the user pick a cover image, copies it into persistent app storage
  /// and replaces the previous custom cover only after validation succeeds.
  Future<bool> chooseCover(Series series) => _act(() async {
    final target = library.series[series.url] ?? series;
    final picked = await pickImage();
    if (picked == null) return false;
    final directory = coverDirectory;
    await directory.create(recursive: true);
    final temp = File(p.join(directory.path, '.cover-${randomUuid()}.part'));
    try {
      await pages.copyDocument(picked.uri, temp.path);
      if (!await temp.exists() || await temp.length() == 0) {
        throw const IoFailure('Selected image could not be read.');
      }
      final bounds = await imageBounds(temp);
      if (bounds.width <= 0 || bounds.height <= 0) {
        throw const IoFailure('Selected file is not a readable image.');
      }
      final extension = _coverExtension(picked.name, picked.mime);
      final name = '${sha1.convert(target.url.codeUnits)}-${randomUuid()}.$extension';
      final file = File(p.join(directory.path, name));
      await temp.rename(file.path);
      final previous = target.customCoverPath;
      target.customCoverPath = file.path;
      try {
        library.save();
        await library.flush();
      } catch (_) {
        target.customCoverPath = previous;
        try {
          await file.delete();
        } catch (_) {
          // Best-effort cleanup of the rejected cover.
        }
        rethrow;
      }
      notifyListeners();
      if (previous != null && previous != file.path && p.isWithin(directory.path, previous)) {
        try {
          final old = File(previous);
          if (await old.exists()) await old.delete();
        } catch (_) {
          // An unused previous cover is harmless if cleanup fails.
        }
      }
      return true;
    } finally {
      if (await temp.exists()) {
        try {
          await temp.delete();
        } catch (_) {
          // Best-effort cleanup of the temporary copy.
        }
      }
    }
  }, 'Could not update the cover.');

  static final _invalidFileNameCharacters = RegExp(r'[\x00-\x1f/\\]');
  static const _maxChapterNameLength = 120;

  /// Renames a downloaded chapter's file, keeping its identity, progress and
  /// reading history. Local-folder chapters keep their scanned file names.
  Future<bool> renameChapter(Series series, String chapterUrl, String newName) => _act(() async {
    final target = library.series[series.url] ?? series;
    final entry = target.downloads[chapterUrl];
    if (entry == null) throw const IoFailure('This chapter is no longer downloaded.');
    if (target.isLocal) throw const IoFailure('Local folder chapters keep their folder file names.');
    final name = newName.trim();
    if (name.isEmpty || name.length > _maxChapterNameLength) {
      throw const IoFailure('The name must have between 1 and 120 characters.');
    }
    if (name == '.' || name == '..' || name.endsWith('.') || name.endsWith(' ')) {
      throw const IoFailure('That file name is not allowed.');
    }
    if (_invalidFileNameCharacters.hasMatch(name)) {
      throw const IoFailure('File names cannot contain slashes or control characters.');
    }
    final renamed = await renameDocument(entry.uri, name);
    if (renamed == null) throw const IoFailure('The file could not be renamed.');
    target.downloads[chapterUrl] = (uri: renamed.uri, name: renamed.name);
    library.save();
    notifyListeners();
    return true;
  }, 'Could not rename the chapter.');

  static const _maxSeriesTitleLength = 120;

  /// Renames a story's display title. Chapters, progress and bookmarks are
  /// keyed by URL, so none of them move; the override survives source
  /// refreshes and local folder rescans.
  Future<bool> renameSeries(Series series, String newTitle) => _act(() async {
    final target = library.series[series.url] ?? series;
    final name = newTitle.trim();
    if (name.isEmpty || name.length > _maxSeriesTitleLength) {
      throw const IoFailure('The name must have between 1 and 120 characters.');
    }
    target
      ..customTitle = name
      ..title = name;
    library.save();
    notifyListeners();
    return true;
  }, 'Could not rename the story.');

  Future<void> remove(Series series, String chapterUrl) async {
    final download = series.downloads[chapterUrl];
    if (download == null) return;
    try {
      // Never while a batch is checking the folder's contents.
      await folderLock.withLock(() => deleteDocument(download.uri));
    } catch (failure) {
      problem = failureMessage(failure);
    }
    await library.forgetDownload(series, chapterUrl);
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
