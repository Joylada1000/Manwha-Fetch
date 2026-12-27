import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'batch_model.dart';
import 'async_mutex.dart';
import 'chapter.dart';
import 'cover_fetcher.dart';
import 'cover_image.dart';
import 'download_queue.dart';
import 'failures.dart';
import 'library/catalog.dart';
import 'library/chapter_pages.dart';
import 'library/library.dart';
import 'library/library_folders.dart';
import 'library/local_library.dart';
import 'publication.dart';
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
    required this.saveCoverToDownloads,
    required this.imageBounds,
    required this.requestNotifications,
    required this.renameDocument,
    required this.deleteDocument,
    required this.pageSizes,
    required this.folderLock,
    this.coverFetcher = const CoverFetcher(),
    this.folderAccess,
    this.appVersion = '0.2.12 (23)',
    this.pageWindowBudgetBytes = 128 * 1024 * 1024,
  });

  final DownloadQueue queue;
  final Gate gate;
  final AsyncMutex folderLock;
  final Library library;

  /// Platform access for real folder renames and folder covers. Null in
  /// host-only tests that do not exercise files on a chosen tree.
  final LibraryFolderAccess? folderAccess;

  /// Installed app version shown in Settings.
  final String appVersion;
  final Catalog catalog;
  final ChapterPages pages;
  final LocalLibrary localLibrary;
  final Future<bool> Function(String uri) hasFolderAccess;
  final Future<({String uri, String name})?> Function() pickFolder;
  final Future<({String uri, String name, String? mime})?> Function() pickImage;
  final Directory coverDirectory;
  final Future<String> Function(String sourcePath, String fileName)
  saveCoverToDownloads;
  final CoverFetcher coverFetcher;
  final Future<({int width, int height})> Function(File file) imageBounds;
  final Future<bool> Function() requestNotifications;

  /// Renames a downloaded document; returns its new uri and name.
  final Future<({String uri, String name})?> Function(
    String uri,
    String newName,
  )
  renameDocument;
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
      final shown = all
          .where(
            (it) =>
                it.ownsActiveSlot || !library.dismissed.contains(it.batchId),
          )
          .toList();
      batches = [
        ...shown.where((it) => it.ownsActiveSlot),
        ...shown.where((it) => !it.ownsActiveSlot),
      ];
    } catch (failure) {
      caught = failureMessage(failure);
      problem = caught;
    }
    if (activeCount > 0) {
      _poll ??= Timer.periodic(
        const Duration(milliseconds: 750),
        (_) => _sync(),
      );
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
      final chapter = batch.chapters
          .where((it) => it.url == chapterUrl)
          .firstOrNull;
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
  Future<bool> download(
    Series series,
    List<MangaChapter> chapters, {
    ({String uri, String name})? destination,
  }) => _act(() async {
    var dest = destination;
    if (dest == null) {
      if (library.destinationUri == null && !await chooseFolder()) return false;
      dest = (
        uri: library.destinationUri!,
        name: library.destinationName ?? '',
      );
    }
    if (!await hasFolderAccess(dest.uri)) {
      throw const FolderAccessException(
        'The destination folder is not accessible.',
      );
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
              if (!series.downloads.containsKey(it.url) &&
                  stateOf(series, it.url) == null)
                it,
          ],
          chapterConcurrency: library.chapterConcurrency,
        ),
      );
      if (!added.ownsActiveSlot)
        throw IoFailure(added.error ?? 'Could not schedule the download.');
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
    library.dismissed.addAll(
      batches.where((it) => !it.ownsActiveSlot).map((it) => it.batchId),
    );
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
      throw const PermanentBatchFailure(
        'This local manga is no longer available.',
      );
    }
    final series = library.merge(
      await catalog.fetch(url, language: library.mangaDexLanguage),
    );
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

  static const _coverFileNames = {
    'cover.jpg',
    'cover.jpeg',
    'cover.png',
    'cover.webp',
  };
  static const _directoryMime = 'vnd.android.document/directory';

  static bool _isDirectory(SafDocument document) =>
      document.metadata['mime_type'] == _directoryMime;

  bool _folderIsShared(Series target, SeriesFolder folder) =>
      library.series.values.any(
        (other) =>
            other.url != target.url &&
            other.folders.any(
              (it) => it.resolved
                  ? folder.resolved &&
                        it.id == folder.id &&
                        it.treeUri == folder.treeUri
                  : it.treeUri == folder.treeUri,
            ),
      );

  /// Resolves the story's single real folder, or returns null when it has none.
  /// A legacy unresolved folder or a folder split across destinations is an
  /// error rather than a silent display-only rename.
  Future<SeriesFolder?> _singleFolder(
    Series target,
    LibraryFolderAccess access,
  ) async {
    final folders = target.folders;
    if (folders.isEmpty) return null;
    for (final folder in folders) {
      if (!folder.treeRoot) {
        if (!folder.resolved)
          throw const IoFailure('The story folder is no longer available.');
        continue;
      }
      final document = await access.root(folder.treeUri);
      if (document == null)
        throw const IoFailure(
          'The story folder is no longer accessible. Choose it again.',
        );
      folder
        ..id = document.id
        ..uri = document.uri
        ..name = document.name;
    }
    if (folders.length != 1 || !folders.single.resolved) {
      throw const IoFailure(
        'This story is saved in more than one folder. Rename it in the file manager instead.',
      );
    }
    final folder = folders.single;
    if (_folderIsShared(target, folder)) {
      throw const IoFailure(
        'This folder is shared with another story, so its name and cover are left unchanged.',
      );
    }
    return folder;
  }

  /// Lets the user pick a cover image. A story with a real folder gets a real
  /// JPEG `cover.jpg`; otherwise the existing private app-only cover is kept.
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

      final access = folderAccess;
      final folder = access == null
          ? null
          : await _singleFolder(target, access);
      final Uint8List privateBytes;
      final String extension;
      if (folder != null && access != null) {
        final jpeg = encodeCoverJpeg(await temp.readAsBytes());
        if (jpeg == null)
          throw const IoFailure('Selected file is not a readable image.');
        privateBytes = jpeg;
        extension = 'jpg';
      } else {
        privateBytes = await temp.readAsBytes();
        extension = _coverExtension(picked.name, picked.mime);
      }
      final name =
          '${sha1.convert(target.url.codeUnits)}-${randomUuid()}.$extension';
      final file = File(p.join(directory.path, name));
      await temp.writeAsBytes(privateBytes, flush: true);
      await temp.rename(file.path);

      _CoverTransaction? transaction;
      final previous = target.customCoverPath;
      try {
        if (folder != null && access != null) {
          transaction = await folderLock.withLock(
            () => _CoverTransaction.begin(access, folder, file.path),
          );
        }
        target.customCoverPath = file.path;
        try {
          library.save();
          await library.flush();
        } catch (_) {
          target.customCoverPath = previous;
          await transaction?.rollback();
          try {
            await file.delete();
          } catch (_) {
            // Best-effort cleanup of the rejected cover.
          }
          rethrow;
        }
        await transaction?.commit();
      } catch (_) {
        target.customCoverPath = previous;
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {
          // Best-effort cleanup of the rejected cover.
        }
        rethrow;
      }
      notifyListeners();
      if (previous != null &&
          previous != file.path &&
          p.isWithin(directory.path, previous)) {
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

  static String _coverFileBase(String title) {
    final cleaned = title
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceAll(RegExp(r'[. ]+$'), '');
    final clipped = cleaned.length > 80
        ? cleaned.substring(0, 80).trim()
        : cleaned;
    return clipped.isEmpty ? 'Story' : clipped;
  }

  /// Downloads the story's source cover image and saves it in device Downloads.
  /// Returns the saved location, or null with [problem] set.
  Future<String?> downloadCover(Series series) async {
    if (busy) return null;
    busy = true;
    problem = null;
    notifyListeners();
    String? saved;
    try {
      final coverUrl = series.coverUrl?.trim();
      if (coverUrl == null || coverUrl.isEmpty) {
        throw const IoFailure('This story has no cover to download.');
      }
      final image = await coverFetcher.fetch(
        storyUrl: series.url,
        coverUrl: coverUrl,
      );
      final directory = coverDirectory;
      await directory.create(recursive: true);
      final temp = File(
        p.join(directory.path, '.cover-download-${randomUuid()}.part'),
      );
      try {
        await temp.writeAsBytes(image.bytes, flush: true);
        saved = await saveCoverToDownloads(
          temp.path,
          '${_coverFileBase(series.title)} cover.${image.extension}',
        );
      } finally {
        if (await temp.exists()) {
          try {
            await temp.delete();
          } catch (_) {
            // Best-effort cleanup of the temporary cover download.
          }
        }
      }
    } catch (failure) {
      problem = failureMessage(failure) ?? 'Could not download the cover.';
    }
    busy = false;
    notifyListeners();
    return saved;
  }

  static final _invalidFileNameCharacters = RegExp(r'[\x00-\x1f/\\]');
  static const _maxChapterNameLength = 120;

  /// Renames a downloaded chapter's file, keeping its identity, progress and
  /// reading history. Local-folder chapters keep their scanned file names.
  Future<bool> renameChapter(
    Series series,
    String chapterUrl,
    String newName,
  ) => _act(() async {
    final target = library.series[series.url] ?? series;
    final entry = target.downloads[chapterUrl];
    if (entry == null)
      throw const IoFailure('This chapter is no longer downloaded.');
    if (target.isLocal)
      throw const IoFailure(
        'Local folder chapters keep their folder file names.',
      );
    final name = newName.trim();
    if (name.isEmpty || name.length > _maxChapterNameLength) {
      throw const IoFailure('The name must have between 1 and 120 characters.');
    }
    if (name == '.' ||
        name == '..' ||
        name.endsWith('.') ||
        name.endsWith(' ')) {
      throw const IoFailure('That file name is not allowed.');
    }
    if (_invalidFileNameCharacters.hasMatch(name)) {
      throw const IoFailure(
        'File names cannot contain slashes or control characters.',
      );
    }
    final renamed = await renameDocument(entry.uri, name);
    if (renamed == null)
      throw const IoFailure('The file could not be renamed.');
    target.downloads[chapterUrl] = (uri: renamed.uri, name: renamed.name);
    library.save();
    notifyListeners();
    return true;
  }, 'Could not rename the chapter.');

  static const _maxSeriesTitleLength = 120;

  void _requireFolderName(String name) {
    if (_invalidFileNameCharacters.hasMatch(name) ||
        name == '.' ||
        name == '..') {
      throw const IoFailure(
        'Folder names cannot contain slashes or control characters.',
      );
    }
    if (name.endsWith('.'))
      throw const IoFailure('A folder name cannot end with a dot.');
  }

  /// Relinks chapter references to the renamed folder's documents.
  /// Providers may preserve IDs; this works either way.
  static int _relinkDownloads(Series target, List<SafDocument> documents) {
    final byName = <String, List<SafDocument>>{};
    for (final document in documents.where((it) => !_isDirectory(it))) {
      (byName[document.name] ??= []).add(document);
    }
    var missing = 0;
    for (final entry in target.downloads.entries) {
      final matches = byName[entry.value.name] ?? const <SafDocument>[];
      if (matches.length != 1) {
        missing++;
        continue;
      }
      final match = matches.single;
      target.downloads[entry.key] = (uri: match.uri, name: match.name);
    }
    return missing;
  }

  /// Renames a story and its real folder. Chapters, progress and bookmarks stay
  /// attached by URL; physical chapter references are relinked after the move.
  /// A story with no files has no folder to rename and only changes its title.
  Future<bool> renameSeries(Series series, String newTitle) => _act(() async {
    final target = library.series[series.url] ?? series;
    final name = newTitle.trim();
    if (name.isEmpty || name.length > _maxSeriesTitleLength) {
      throw const IoFailure('The name must have between 1 and 120 characters.');
    }
    final access = folderAccess;
    final folder = access == null ? null : await _singleFolder(target, access);

    if (access == null || folder == null) {
      target
        ..customTitle = name
        ..title = name;
      library.save();
      notifyListeners();
      return true;
    }

    _requireFolderName(name);
    if (folder.name == name) {
      target
        ..customTitle = name
        ..title = name;
      library.save();
      await library.flush();
      notifyListeners();
      return true;
    }
    if (batches.any((it) => it.ownsActiveSlot && it.storyUrl == target.url)) {
      throw const IoFailure(
        'Wait for this story\'s active download to finish before renaming its folder.',
      );
    }
    library.markFoldersSeeded(target.url);

    final oldFolder = SeriesFolder(
      treeUri: folder.treeUri,
      id: folder.id,
      uri: folder.uri,
      name: folder.name,
      treeRoot: folder.treeRoot,
    );
    final oldName = folder.name;
    var newFolder = oldFolder;
    var missing = 0;
    String? failure;
    var resultingName = name;
    await folderLock.withLock(() async {
      late final String actualName;
      if (folder.treeRoot) {
        final renamed = await access.renameRoot(folder.treeUri, name);
        if (renamed == null)
          throw const IoFailure('The folder could not be renamed.');
        if (renamed.name == name) {
          actualName = renamed.name;
          newFolder = SeriesFolder(
            treeUri: renamed.treeUri,
            id: renamed.id,
            uri: renamed.uri,
            name: renamed.name,
            treeRoot: true,
          );
        } else {
          // Some providers disambiguate a collision instead of refusing. Undo
          // it so the requested name is never silently approximated.
          final reverted = await access.renameRoot(renamed.treeUri, oldName);
          if (reverted != null && reverted.name == oldName) {
            actualName = oldName;
            newFolder = SeriesFolder(
              treeUri: reverted.treeUri,
              id: reverted.id,
              uri: reverted.uri,
              name: reverted.name,
              treeRoot: true,
            );
            failure = 'That folder name is already in use.';
          } else {
            final actual = reverted ?? renamed;
            actualName = actual.name;
            newFolder = SeriesFolder(
              treeUri: actual.treeUri,
              id: actual.id,
              uri: actual.uri,
              name: actual.name,
              treeRoot: true,
            );
            failure =
                'The folder was renamed as “$actualName” because “$name” is unavailable.';
          }
        }
      } else {
        final renamed = await access.rename(folder.uri, name);
        if (renamed == null)
          throw const IoFailure('The folder could not be renamed.');
        if (renamed.name == name) {
          actualName = renamed.name;
          newFolder = SeriesFolder(
            treeUri: folder.treeUri,
            id: renamed.id,
            uri: renamed.uri,
            name: renamed.name,
            treeRoot: false,
          );
        } else {
          final reverted = await access.rename(renamed.uri, oldName);
          if (reverted != null && reverted.name == oldName) {
            actualName = oldName;
            newFolder = SeriesFolder(
              treeUri: folder.treeUri,
              id: reverted.id,
              uri: reverted.uri,
              name: reverted.name,
              treeRoot: false,
            );
            failure = 'That folder name is already in use.';
          } else {
            final actual = reverted ?? renamed;
            actualName = actual.name;
            newFolder = SeriesFolder(
              treeUri: folder.treeUri,
              id: actual.id,
              uri: actual.uri,
              name: actual.name,
              treeRoot: false,
            );
            failure =
                'The folder was renamed as “$actualName” because “$name” is unavailable.';
          }
        }
      }
      resultingName = actualName;
      target.folders[target.folders.indexOf(folder)] = newFolder;
      final documents = await access.list(newFolder.treeUri, newFolder.id);
      missing = _relinkDownloads(target, documents);
    });

    if (failure == null || resultingName != oldName) {
      target
        ..customTitle = resultingName
        ..title = resultingName;
    }
    if (newFolder.treeRoot == false) {
      library.localFolderAliases[newFolder.id] = oldFolder.id;
    }
    library.save();
    await library.flush();
    if (newFolder.treeRoot == false) await refreshLocal();
    notifyListeners();
    final folderFailure = failure;
    if (folderFailure != null) throw IoFailure(folderFailure);
    if (missing > 0) {
      throw IoFailure(
        'The folder was renamed, but $missing downloaded chapter link(s) could not be relinked.',
      );
    }
    return true;
  }, 'Could not rename the story folder.');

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

  void recordProgress(
    Series series,
    String chapterUrl,
    int page, {
    required bool finished,
  }) {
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

/// Replaces one folder's cover through a staged document and a temporary backup.
class _CoverTransaction {
  _CoverTransaction._(this._access, this._installed, this._backup, this._stale);

  final LibraryFolderAccess _access;
  final SafDocument _installed;
  final SafDocument? _backup;
  final List<SafDocument> _stale;
  var _done = false;

  static Future<_CoverTransaction> begin(
    LibraryFolderAccess access,
    SeriesFolder folder,
    String sourcePath,
  ) async {
    final entries = await access.list(folder.treeUri, folder.id);
    final files = entries
        .where((it) => !AppController._isDirectory(it))
        .toList();
    final existing = files.where((it) => it.name == 'cover.jpg').firstOrNull;
    final aliases = files
        .where(
          (it) => AppController._coverFileNames.contains(it.name.toLowerCase()),
        )
        .toList();
    final tempName = '.panelist-cover-tmp-${randomUuid()}.part';
    final temp = await access.create(
      folder.treeUri,
      folder.id,
      tempName,
      'image/jpeg',
    );
    if (temp == null || temp.name != tempName) {
      throw const IoFailure(
        'The folder would not accept a temporary cover file.',
      );
    }
    SafDocument? backup;
    SafDocument? installed;
    try {
      await access.write(temp.uri, sourcePath);
      if (existing != null) {
        final backupName = '.panelist-cover-backup-${randomUuid()}.jpg';
        backup = await access.rename(existing.uri, backupName);
        if (backup == null || backup.name != backupName) {
          throw const IoFailure(
            'The old cover.jpg could not be set aside safely.',
          );
        }
      }
      installed = await access.rename(temp.uri, 'cover.jpg');
      if (installed == null || installed.name != 'cover.jpg') {
        if (installed != null) {
          try {
            await access.delete(installed.uri);
          } catch (_) {
            // The install is rejected below; keep the original failure.
          }
        }
        throw const IoFailure('cover.jpg could not be replaced.');
      }
      return _CoverTransaction._(
        access,
        installed,
        backup,
        aliases.where((it) => it.id != existing?.id).toList(),
      );
    } catch (_) {
      if (installed == null) {
        try {
          await access.delete(temp.uri);
        } catch (_) {
          // Best-effort cleanup of the staged document.
        }
      }
      if (backup != null) {
        try {
          await access.rename(backup.uri, 'cover.jpg');
        } catch (_) {
          // Preserve the original error; the backup remains in the folder.
        }
      }
      rethrow;
    }
  }

  Future<void> commit() async {
    if (_done) return;
    _done = true;
    final backup = _backup;
    if (backup != null) {
      try {
        await _access.delete(backup.uri);
      } catch (_) {
        // An unused hidden backup does not affect readers.
      }
    }
    for (final stale in _stale) {
      try {
        await _access.delete(stale.uri);
      } catch (_) {
        // Best effort: cover.jpg already has the new bytes.
      }
    }
  }

  Future<void> rollback() async {
    if (_done) return;
    _done = true;
    try {
      await _access.delete(_installed.uri);
    } catch (_) {
      // Restore the previous cover even if removing the new one fails.
    }
    final backup = _backup;
    if (backup != null) {
      await _access.rename(backup.uri, 'cover.jpg');
    }
  }
}
