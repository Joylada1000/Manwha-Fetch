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
import 'library/chapter_availability.dart';
import 'library/chapter_pages.dart';
import 'library/library.dart';
import 'library/library_folders.dart';
import 'library/local_library.dart';
import 'library/story_folders.dart';
import 'library/website_links.dart';
import 'manga_dex_language.dart';
import 'manga_source.dart';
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
    this.createFolder,
    this.openFolder,
    this.appVersion = '0.2.13 (24)',
    this.pageWindowBudgetBytes = 128 * 1024 * 1024,
  });

  final DownloadQueue queue;
  final Gate gate;
  final AsyncMutex folderLock;
  final Library library;

  /// Platform access for real folder renames and folder covers. Null in
  /// host-only tests that do not exercise files on a chosen tree.
  final LibraryFolderAccess? folderAccess;

  /// Creates a child folder with its own persisted tree, when supported.
  final FolderCreator? createFolder;

  /// Opens the current Main Download Folder in the platform file UI.
  final FolderOpener? openFolder;

  /// Whether the current Main Download Folder has been checked this session.
  bool storageChecked = false;

  /// Result of the latest Main Download Folder accessibility check.
  bool storageAccessible = false;

  /// Why the configured Main Download Folder is unavailable, if known.
  String? storageProblem;

  /// Serializes automatic story-folder decisions across concurrent downloads.
  final _storyFolderLock = AsyncMutex();

  /// Serializes website links/manual marks with each other.
  final _linkLock = AsyncMutex();

  FolderCreator? get _folderCreator =>
      createFolder ??
      (folderAccess is LibraryFolderCreator
          ? (folderAccess as LibraryFolderCreator).createFolder
          : null);

  FolderOpener? get _folderOpener =>
      openFolder ??
      (folderAccess is LibraryFolderOpener
          ? (folderAccess as LibraryFolderOpener).openFolder
          : null);

  bool get hasMainFolder => (library.destinationUri?.trim().isNotEmpty ?? false);

  /// True while a configured folder needs replacement or before setup.
  bool get needsStorageSetup => !hasMainFolder || !storageAccessible;

  bool get canOpenMainFolder => _folderOpener != null;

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
    await validateStorage();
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

  /// Checks the persisted Main Download Folder without clearing it on failure.
  Future<void> validateStorage() async {
    final uri = library.destinationUri;
    if (uri == null || uri.trim().isEmpty) {
      storageChecked = true;
      storageAccessible = false;
      storageProblem = null;
      notifyListeners();
      return;
    }
    var accessible = false;
    try {
      accessible = await hasFolderAccess(uri);
    } catch (_) {
      accessible = false;
    }
    storageChecked = true;
    storageAccessible = accessible;
    if (accessible) {
      storageProblem = null;
    } else {
      final name = library.destinationName;
      storageProblem =
          'The Main Download Folder${name == null || name.isEmpty ? '' : ' “$name”'} '
          'is no longer accessible. Choose a replacement folder.';
    }
    notifyListeners();
  }

  void _applyMainFolder(String uri, String name) {
    library
      ..destinationUri = uri
      ..destinationName = name;
    storageChecked = true;
    storageAccessible = true;
    storageProblem = null;
    problem = null;
  }

  /// Opens the picker for the current Main Download Folder, then persists it
  /// only after access has been verified. Existing downloads stay untouched.
  Future<bool> chooseMainFolder() => _act(() async {
    final folder = await pickFolder();
    if (folder == null) return false;
    if (!await hasFolderAccess(folder.uri)) {
      throw const FolderAccessException(
        'That folder is not accessible. Choose another folder.',
      );
    }
    _applyMainFolder(folder.uri, folder.name);
    library.save();
    await library.flush();
    return true;
  }, 'Could not change the Main Download Folder.');

  /// Backwards-compatible alias used by older callers.
  Future<bool> chooseFolder() => chooseMainFolder();

  /// Opens the parent picker used by onboarding's "Create a new folder".
  Future<({String uri, String name})?> pickSetupParentFolder() async {
    try {
      problem = null;
      return await pickFolder();
    } catch (failure) {
      problem = failureMessage(failure) ?? 'Could not open the folder picker.';
      notifyListeners();
      return null;
    }
  }

  /// Creates a new folder inside [parentTreeUri] and makes it the Main
  /// Download Folder. Refuses duplicate names rather than overwriting.
  Future<bool> createMainFolderInParent(
    String parentTreeUri,
    String name,
  ) => _act(() async {
    final clean = sanitizeDownloadFolderName(name, fallback: '');
    if (clean.isEmpty) {
      throw const IoFailure('Enter a folder name.');
    }
    if (!await hasFolderAccess(parentTreeUri)) {
      throw const FolderAccessException(
        'The parent folder is not accessible. Choose it again.',
      );
    }
    final creator = _folderCreator;
    if (creator == null) {
      throw const IoFailure('This device cannot create folders here.');
    }
    final access = folderAccess;
    final created = await folderLock.withLock(() async {
      if (access != null) {
        final root = await access.root(parentTreeUri);
        if (root == null) {
          throw const FolderAccessException(
            'The parent folder is not accessible. Choose it again.',
          );
        }
        final existing = await access.list(parentTreeUri, root.id);
        if (existing.any(
          (it) => it.name.trim().toLowerCase() == clean.toLowerCase(),
        )) {
          throw IoFailure(
            'A folder named “$clean” already exists there. Choose another name.',
          );
        }
      }
      final folder = await creator(parentTreeUri, clean);
      if (folder == null) {
        throw const IoFailure('The new folder could not be created.');
      }
      if (!await hasFolderAccess(folder.treeUri)) {
        if (access != null) {
          try {
            await access.delete(folder.uri);
          } catch (_) {
            // Best-effort rollback of an unusable new folder.
          }
        }
        throw const FolderAccessException(
          'The new folder is not accessible.',
        );
      }
      return folder;
    });
    _applyMainFolder(created.treeUri, created.name);
    library.save();
    await library.flush();
    return true;
  }, 'Could not create the Main Download Folder.');

  /// Opens the Main Download Folder in the platform file manager where possible.
  Future<bool> openMainFolder() async {
    final uri = library.destinationUri;
    final opener = _folderOpener;
    if (uri == null || uri.trim().isEmpty || opener == null) return false;
    if (!await hasFolderAccess(uri)) {
      storageAccessible = false;
      storageProblem =
          'The Main Download Folder is no longer accessible. Choose a replacement folder.';
      notifyListeners();
      return false;
    }
    try {
      return await opener(uri);
    } catch (_) {
      return false;
    }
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

  Series _storyTarget(Series series) =>
      library.series.putIfAbsent(series.url, () => series);

  Future<({String uri, String name})> _requireMainFolder() async {
    final uri = library.destinationUri;
    if (uri == null || uri.trim().isEmpty) {
      throw const FolderAccessException(
        'Choose a Main Download Folder before downloading.',
      );
    }
    if (!await hasFolderAccess(uri)) {
      storageChecked = true;
      storageAccessible = false;
      final name = library.destinationName;
      storageProblem =
          'The Main Download Folder${name == null || name.isEmpty ? '' : ' “$name”'} '
          'is no longer accessible. Choose a replacement folder.';
      notifyListeners();
      throw const FolderAccessException(
        'The Main Download Folder is not accessible. Choose a replacement folder.',
      );
    }
    storageChecked = true;
    storageAccessible = true;
    storageProblem = null;
    return (uri: uri, name: library.destinationName ?? 'Main Folder');
  }

  SeriesFolder _rememberFolder(
    Series target,
    String treeUri, {
    required String id,
    required String uri,
    required String name,
  }) {
    final existing = target.folders
        .where((it) => it.treeUri == treeUri)
        .firstOrNull;
    if (existing != null) {
      existing
        ..id = id
        ..uri = uri
        ..name = name;
      return existing;
    }
    final folder = SeriesFolder(
      treeUri: treeUri,
      id: id,
      uri: uri,
      name: name,
      treeRoot: true,
    );
    target.folders.add(folder);
    return folder;
  }

  /// Resolves where a story's next chapters should land. Returns null on an
  /// error (with [problem] set), a ready destination for an existing story,
  /// or a needs-choice decision that the UI turns into the organization dialog.
  Future<StoryFolderDecision?> resolveStoryDownloadFolder(Series series) =>
      _storyFolderLock.withLock(() async {
        problem = null;
        busy = true;
        notifyListeners();
        try {
          final target = _storyTarget(series);
          final access = folderAccess;
          final creator = _folderCreator;
          final mainUri = library.destinationUri;
          if (access == null || creator == null) {
            if (mainUri == null || mainUri.trim().isEmpty) {
              return (needsChoice: false, destination: null);
            }
            return (
              needsChoice: false,
              destination: (
                uri: mainUri,
                name: library.destinationName ?? 'Main Folder',
              ),
            );
          }
          final main = await _requireMainFolder();
          if (target.useMainDownloadFolder) {
            return (needsChoice: false, destination: main);
          }
          final storedTree = target.downloadFolderTreeUri;
          if (storedTree != null && storedTree.isNotEmpty) {
            final root = await access.root(storedTree);
            if (root == null) {
              throw const IoFailure(
                'The folder for this story is no longer accessible.',
              );
            }
            final folder = _rememberFolder(
              target,
              storedTree,
              id: root.id,
              uri: root.uri,
              name: root.name,
            );
            library.save();
            await library.flush();
            await _ensureStoryCover(target, folder.treeUri, root.id);
            return (
              needsChoice: false,
              destination: (uri: folder.treeUri, name: folder.name),
            );
          }
          if (target.folders.isNotEmpty) {
            final mainFolder = target.folders
                .where((it) => it.treeUri == mainUri)
                .firstOrNull;
            final dedicated = target.folders
                .where((it) => it.treeUri != mainUri && it.treeRoot)
                .toList();
            if (dedicated.length == 1) {
              final root = await access.root(dedicated.single.treeUri);
              if (root == null) {
                if (mainFolder != null) {
                  target
                    ..useMainDownloadFolder = true
                    ..downloadFolderTreeUri = null;
                  library.save();
                  await library.flush();
                  return (needsChoice: false, destination: main);
                }
                throw const IoFailure(
                  'The folder for this story is no longer accessible.',
                );
              }
              target.downloadFolderTreeUri = dedicated.single.treeUri;
              final folder = _rememberFolder(
                target,
                dedicated.single.treeUri,
                id: root.id,
                uri: root.uri,
                name: root.name,
              );
              library.save();
              await library.flush();
              await _ensureStoryCover(target, folder.treeUri, root.id);
              return (
                needsChoice: false,
                destination: (uri: folder.treeUri, name: folder.name),
              );
            }
            if (mainFolder != null) {
              target
                ..useMainDownloadFolder = true
                ..downloadFolderTreeUri = null;
              library.save();
              await library.flush();
              return (needsChoice: false, destination: main);
            }
          }
          if (target.downloads.isNotEmpty) {
            target.useMainDownloadFolder = true;
            library.save();
            await library.flush();
            return (needsChoice: false, destination: main);
          }
          return const (needsChoice: true, destination: null);
        } catch (failure) {
          problem =
              failureMessage(failure) ?? 'Could not prepare the story folder.';
          return null;
        } finally {
          busy = false;
          notifyListeners();
        }
      });

  /// Creates (or reuses) this story's dedicated folder inside the current
  /// Main Download Folder, writes its cover when missing, and persists the
  /// stable story association.
  Future<({String uri, String name})?> createStoryFolder(Series series) =>
      _storyFolderLock.withLock(() async {
        problem = null;
        busy = true;
        notifyListeners();
        try {
          final target = _storyTarget(series);
          final access = folderAccess;
          final creator = _folderCreator;
          if (access == null || creator == null) {
            return await _requireMainFolder();
          }
          if (target.useMainDownloadFolder) {
            return await _requireMainFolder();
          }
          final storedTree = target.downloadFolderTreeUri;
          if (storedTree != null && storedTree.isNotEmpty) {
            final root = await access.root(storedTree);
            if (root == null) {
              throw const IoFailure(
                'The folder for this story is no longer accessible.',
              );
            }
            final folder = _rememberFolder(
              target,
              storedTree,
              id: root.id,
              uri: root.uri,
              name: root.name,
            );
            library.save();
            await library.flush();
            await _ensureStoryCover(target, folder.treeUri, root.id);
            return (uri: folder.treeUri, name: folder.name);
          }
          final main = await _requireMainFolder();
          final created = await folderLock.withLock(() async {
            final current = target.downloadFolderTreeUri;
            if (current != null && current.isNotEmpty) {
              final root = await access.root(current);
              if (root != null) {
                final folder = _rememberFolder(
                  target,
                  current,
                  id: root.id,
                  uri: root.uri,
                  name: root.name,
                );
                return (
                  treeUri: folder.treeUri,
                  name: folder.name,
                  id: root.id,
                );
              }
            }
            final mainRoot = await access.root(main.uri);
            if (mainRoot == null) {
              storageChecked = true;
              storageAccessible = false;
              storageProblem =
                  'The Main Download Folder is no longer accessible. Choose a replacement folder.';
              notifyListeners();
              throw const FolderAccessException(
                'The Main Download Folder is not accessible. Choose a replacement folder.',
              );
            }
            final existing = await access.list(main.uri, mainRoot.id);
            final folderName = uniqueDownloadFolderName(
              sanitizeDownloadFolderName(target.title),
              existing.map((it) => it.name),
            );
            final folder = await creator(main.uri, folderName);
            if (folder == null) {
              throw const IoFailure('The story folder could not be created.');
            }
            if (!await hasFolderAccess(folder.treeUri)) {
              try {
                await access.delete(folder.uri);
              } catch (_) {
                // Best-effort rollback of an unusable new folder.
              }
              throw const FolderAccessException(
                'The new story folder is not accessible.',
              );
            }
            target
              ..downloadFolderTreeUri = folder.treeUri
              ..useMainDownloadFolder = false;
            _rememberFolder(
              target,
              folder.treeUri,
              id: folder.id,
              uri: folder.uri,
              name: folder.name,
            );
            library.save();
            await library.flush();
            return (
              treeUri: folder.treeUri,
              name: folder.name,
              id: folder.id,
            );
          });
          await _ensureStoryCover(target, created.treeUri, created.id);
          return (uri: created.treeUri, name: created.name);
        } catch (failure) {
          problem =
              failureMessage(failure) ?? 'Could not create the story folder.';
          return null;
        } finally {
          busy = false;
          notifyListeners();
        }
      });

  /// Persists "Use Main Folder" for this story so later chapters go straight
  /// into the Main Download Folder without asking again.
  Future<({String uri, String name})?> useMainFolderForStory(Series series) =>
      _storyFolderLock.withLock(() async {
        problem = null;
        busy = true;
        notifyListeners();
        try {
          final target = _storyTarget(series);
          final main = await _requireMainFolder();
          target
            ..useMainDownloadFolder = true
            ..downloadFolderTreeUri = null;
          library.save();
          await library.flush();
          return main;
        } catch (failure) {
          problem = failureMessage(failure) ?? 'Could not use the Main Folder.';
          return null;
        } finally {
          busy = false;
          notifyListeners();
        }
      });

  Future<Uint8List?> _storyCoverJpeg(Series series) async {
    final url = series.coverUrl?.trim();
    if (url != null && url.isNotEmpty) {
      try {
        final image = await coverFetcher.fetch(
          storyUrl: series.url,
          coverUrl: url,
        );
        final jpeg = encodeCoverJpeg(image.bytes);
        if (jpeg != null) return jpeg;
      } catch (_) {
        // Fall through to an already cached cover, if any.
      }
    }
    final cached = series.customCoverPath;
    if (cached != null && cached.isNotEmpty) {
      try {
        final file = File(cached);
        if (await file.exists()) {
          return encodeCoverJpeg(await file.readAsBytes());
        }
      } catch (_) {
        // Best effort; a missing cover must not block chapters.
      }
    }
    return null;
  }

  static const _maxFolderCoverBytes = 16 * 1024 * 1024;

  /// Writes `cover.jpg` into a dedicated story folder only when missing.
  /// Always non-fatal: a cover failure never blocks chapter downloads.
  Future<void> _ensureStoryCover(
    Series series,
    String treeUri,
    String folderId,
  ) async {
    final access = folderAccess;
    if (access == null) return;
    try {
      final initial = await folderLock.withLock(
        () => access.list(treeUri, folderId),
      );
      if (initial.any(
        (it) => !_isDirectory(it) && it.name.toLowerCase() == 'cover.jpg',
      )) {
        return;
      }
      final jpeg = await _storyCoverJpeg(series);
      if (jpeg == null ||
          jpeg.isEmpty ||
          jpeg.length > _maxFolderCoverBytes) {
        return;
      }
      final directory = coverDirectory;
      await directory.create(recursive: true);
      final temp = File(
        p.join(directory.path, '.story-cover-${randomUuid()}.part'),
      );
      try {
        await temp.writeAsBytes(jpeg, flush: true);
        await folderLock.withLock(() async {
          final entries = await access.list(treeUri, folderId);
          if (entries.any(
            (it) =>
                !_isDirectory(it) && it.name.toLowerCase() == 'cover.jpg',
          )) {
            return;
          }
          final tempName = '.panelist-cover-tmp-${randomUuid()}.jpg';
          final document = await access.create(
            treeUri,
            folderId,
            tempName,
            'image/jpeg',
          );
          if (document == null) return;
          if (document.name != tempName) {
            try {
              await access.delete(document.uri);
            } catch (_) {
              // Best-effort cleanup of a rejected temporary cover.
            }
            return;
          }
          try {
            await access.write(document.uri, temp.path);
            final installed = await access.rename(document.uri, 'cover.jpg');
            if (installed == null || installed.name != 'cover.jpg') {
              try {
                await access.delete(installed?.uri ?? document.uri);
              } catch (_) {
                // Best-effort cleanup; never disturb an existing cover.
              }
            }
          } catch (_) {
            try {
              await access.delete(document.uri);
            } catch (_) {
              // Best-effort cleanup of the temporary cover document.
            }
          }
        });
      } finally {
        if (await temp.exists()) {
          try {
            await temp.delete();
          } catch (_) {
            // Best-effort cleanup of the private temporary file.
          }
        }
      }
    } catch (_) {
      // Cover handling is deliberately independent from chapter downloads.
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

  bool get _managesStoryFolders =>
      folderAccess != null && _folderCreator != null;

  /// Queues a series' chapters. Uses [destination] for this batch when given,
  /// otherwise the library's global default. With managed folders, resolves
  /// the story's dedicated folder by stable story ID (or asks via
  /// [chooseStoryFolder] for a new story) and persists the association.
  /// Chapters already downloaded are never queued again.
  Future<bool> download(
    Series series,
    List<MangaChapter> chapters, {
    ({String uri, String name})? destination,
    StoryFolderChooser? chooseStoryFolder,
  }) async {
    var dest = destination;
    if (dest == null) {
      if (_managesStoryFolders) {
        try {
          final decision = await resolveStoryDownloadFolder(series);
          if (decision == null) return false;
          if (decision.needsChoice) {
            if (chooseStoryFolder == null) {
              problem = 'Choose how to organize this story before downloading.';
              notifyListeners();
              return false;
            }
            final action = await chooseStoryFolder(series);
            if (action == null) return false;
            final chosen = action == StoryFolderAction.createFolder
                ? await createStoryFolder(series)
                : await useMainFolderForStory(series);
            if (chosen == null) return false;
            dest = chosen;
          } else {
            dest = decision.destination;
          }
        } catch (failure) {
          problem =
              failureMessage(failure) ?? 'Could not prepare the download folder.';
          notifyListeners();
          return false;
        }
        if (dest == null) {
          problem = 'Choose a Main Download Folder before downloading.';
          notifyListeners();
          return false;
        }
      } else {
        return _act(() async {
          var legacy = library.destinationUri;
          if (legacy == null || legacy.trim().isEmpty) {
            final folder = await pickFolder();
            if (folder == null) return false;
            if (!await hasFolderAccess(folder.uri)) {
              throw const FolderAccessException(
                'The destination folder is not accessible.',
              );
            }
            _applyMainFolder(folder.uri, folder.name);
            legacy = library.destinationUri;
          }
          return _scheduleDownloadUnlocked(
            series,
            chapters,
            (uri: legacy!, name: library.destinationName ?? ''),
          );
        }, 'Could not schedule the download.');
      }
    }
    return _scheduleDownload(series, chapters, dest);
  }

  Future<bool> _scheduleDownload(
    Series series,
    List<MangaChapter> chapters,
    ({String uri, String name}) dest,
  ) => _act(
    () => _scheduleDownloadUnlocked(series, chapters, dest),
    'Could not schedule the download.',
  );

  Future<bool> _scheduleDownloadUnlocked(
    Series series,
    List<MangaChapter> chapters,
    ({String uri, String name}) dest,
  ) async {
    if (!await hasFolderAccess(dest.uri)) {
      if (dest.uri == library.destinationUri) {
        storageChecked = true;
        storageAccessible = false;
        storageProblem =
            'The Main Download Folder is no longer accessible. Choose a replacement folder.';
      }
      throw const FolderAccessException(
        'The destination folder is not accessible.',
      );
    }
    await requestNotifications();
    final manuallyMarked = manuallyMarkedChapterUrls(series);
    library.save();
    final added = await queue.add(
      BatchRequest(
        storyUrl: series.url,
        outputFormat: library.format,
        destinationUri: dest.uri,
        chapters: [
          for (final it in chapters)
            if (!series.downloads.containsKey(it.url) &&
                !manuallyMarked.contains(it.url) &&
                stateOf(series, it.url) == null)
              it,
        ],
        chapterConcurrency: library.chapterConcurrency,
      ),
    );
    if (!added.ownsActiveSlot)
      throw IoFailure(added.error ?? 'Could not schedule the download.');
    return true;
  }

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

  static List<WebsiteChapter> _websiteChapters(MangaSource source, Iterable<MangaChapter> chapters) {
    final seen = <String>{};
    return [
      for (final chapter in chapters)
        if (seen.add(websiteChapterId(source, chapter))) WebsiteChapter.fromChapter(source, chapter),
    ];
  }

  /// Fetches [websiteUrl] through the existing catalog and atomically replaces
  /// the story's website relationship. A failed fetch leaves the old link,
  /// chapter snapshot, manual marks, and real downloads untouched.
  Future<bool> linkWebsite(String seriesUrl, String websiteUrl) async {
    problem = null;
    try {
      final language = library.mangaDexLanguage;
      final source = MangaUrlPolicy.sourceForStory(websiteUrl);
      final fetched = await catalog.fetch(websiteUrl, language: language);
      final now = DateTime.now().millisecondsSinceEpoch;
      final canonicalUrl = canonicalWebsiteUrl(websiteUrl);
      final storyId = websiteStoryId(source, websiteUrl);
      final chapters = _websiteChapters(source, fetched.chapters);
      await _linkLock.withLock(() async {
        final target = library.series[seriesUrl];
        if (target == null) {
          throw const PermanentBatchFailure('This library story is no longer available.');
        }
        final previous = target.websiteLink;
        final same = previous != null && previous.source == source.name && previous.storyId == storyId;
        target.websiteLink = WebsiteLink(
          source: source.name,
          storyId: storyId,
          url: canonicalUrl,
          title: fetched.title,
          language: language.code,
          linkedAt: same ? previous.linkedAt : now,
          updatedAt: now,
          lastCheckedAt: now,
          chapters: chapters,
        );
        library.save();
        await library.flush();
      });
      notifyListeners();
      return true;
    } catch (failure) {
      problem = failureMessage(failure) ?? 'Could not link the website for this story.';
      notifyListeners();
      return false;
    }
  }

  /// Refreshes the current link's chapter snapshot. First-seen additions are
  /// recorded as updates; chapters are never marked downloaded automatically.
  Future<bool> refreshWebsiteLink(String seriesUrl) async {
    problem = null;
    try {
      final before = library.series[seriesUrl]?.websiteLink;
      if (before == null) {
        throw const PermanentBatchFailure('This story has no linked website.');
      }
      final source = MangaUrlPolicy.sourceForStory(before.url);
      final language = MangaDexLanguage.tryParse(before.language) ?? library.mangaDexLanguage;
      final fetched = await catalog.fetch(before.url, language: language);
      final chapters = _websiteChapters(source, fetched.chapters);
      final now = DateTime.now().millisecondsSinceEpoch;
      await _linkLock.withLock(() async {
        final target = library.series[seriesUrl];
        final current = target?.websiteLink;
        if (target == null ||
            current == null ||
            current.source != before.source ||
            current.storyId != before.storyId ||
            current.url != before.url) {
          throw const PermanentBatchFailure('The linked website changed while it was refreshing.');
        }
        final oldIds = {for (final chapter in current.chapters) chapter.chapterId};
        final freshIds = {for (final chapter in chapters) chapter.chapterId};
        final updates = {
          for (final id in current.newChapterIds)
            if (freshIds.contains(id)) id,
          for (final id in freshIds)
            if (!oldIds.contains(id)) id,
        }.toList();
        target.websiteLink = WebsiteLink(
          source: current.source,
          storyId: current.storyId,
          url: current.url,
          title: fetched.title,
          language: language.code,
          linkedAt: current.linkedAt,
          updatedAt: now,
          lastCheckedAt: now,
          chapters: chapters,
          newChapterIds: updates,
        );
        library.save();
        await library.flush();
      });
      notifyListeners();
      return true;
    } catch (failure) {
      problem = failureMessage(failure) ?? 'Could not refresh the linked website.';
      notifyListeners();
      return false;
    }
  }

  Future<void> acknowledgeWebsiteUpdates(String seriesUrl) async {
    problem = null;
    try {
      await _linkLock.withLock(() async {
        final target = library.series[seriesUrl];
        final link = target?.websiteLink;
        if (target == null || link == null || link.newChapterIds.isEmpty) return;
        target.websiteLink = WebsiteLink(
          source: link.source,
          storyId: link.storyId,
          url: link.url,
          title: link.title,
          language: link.language,
          linkedAt: link.linkedAt,
          updatedAt: link.updatedAt,
          lastCheckedAt: link.lastCheckedAt,
          chapters: link.chapters,
        );
        library.save();
        await library.flush();
        notifyListeners();
      });
    } catch (failure) {
      problem = failureMessage(failure) ?? 'Could not mark website updates as seen.';
      notifyListeners();
    }
  }

  /// Removes only the website relationship. Manual marks, real downloads, and
  /// chapter progress remain stored.
  Future<bool> unlinkWebsite(String seriesUrl) async {
    problem = null;
    try {
      await _linkLock.withLock(() async {
        final target = library.series[seriesUrl];
        if (target == null || target.websiteLink == null) return;
        target.websiteLink = null;
        library.save();
        await library.flush();
      });
      notifyListeners();
      return true;
    } catch (failure) {
      problem = failureMessage(failure) ?? 'Could not unlink the website for this story.';
      notifyListeners();
      return false;
    }
  }

  /// Replaces the manual marks belonging to the current link with [selected].
  /// Marks for other websites/entries and all real downloads are untouched.
  Future<bool> saveManualChapterMarks(String seriesUrl, Set<String> selectedChapterIds) async {
    problem = null;
    try {
      await _linkLock.withLock(() async {
        final target = library.series[seriesUrl];
        final link = target?.websiteLink;
        if (target == null || link == null) {
          throw const PermanentBatchFailure('This story has no linked website.');
        }
        final existing = {for (final mark in currentLinkMarks(target)) mark.chapterId: mark};
        final available = {for (final chapter in linkedWebsiteChapters(target)) chapter.chapterId: chapter};
        final now = DateTime.now().millisecondsSinceEpoch;
        final remove = [
          for (final mark in currentLinkMarks(target))
            if (!selectedChapterIds.contains(mark.chapterId)) mark.key,
        ];
        for (final key in remove) {
          target.manualChapters.remove(key);
        }
        for (final id in selectedChapterIds) {
          if (existing.containsKey(id)) continue;
          final chapter = available[id];
          if (chapter == null) continue;
          final mark = ManualChapterMark(
            libraryId: target.libraryId,
            source: link.source,
            storyId: link.storyId,
            chapterId: chapter.chapterId,
            url: chapter.url,
            title: chapter.title,
            number: chapter.number,
            language: chapter.language,
            groups: chapter.groups,
            markedAt: now,
          );
          target.manualChapters[mark.key] = mark;
        }
        library.save();
        await library.flush();
      });
      notifyListeners();
      return true;
    } catch (failure) {
      problem = failureMessage(failure) ?? 'Could not save the downloaded chapter selections.';
      notifyListeners();
      return false;
    }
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
    if (target.useMainDownloadFolder) return null;
    final mainUri = library.destinationUri;
    for (final folder in folders) {
      if (!folder.treeRoot) {
        if (!folder.resolved)
          throw const IoFailure('The story folder is no longer available.');
        continue;
      }
      if (mainUri != null && folder.treeUri == mainUri) continue;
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
    final dedicated = folders
        .where(
          (it) =>
              !it.treeRoot ||
              !(mainUri != null && it.treeUri == mainUri),
        )
        .toList();
    if (dedicated.length != 1 || !dedicated.single.resolved) {
      if (dedicated.isEmpty) return null;
      throw const IoFailure(
        'This story is saved in more than one folder. Rename it in the file manager instead.',
      );
    }
    final folder = dedicated.single;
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

  static String _coverFileBase(String title) =>
      sanitizeDownloadFolderName(title, fallback: 'Story', maxLength: 80);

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
    if (target.downloadFolderTreeUri == oldFolder.treeUri) {
      target.downloadFolderTreeUri = newFolder.treeUri;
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
    final tempName = '.panelist-cover-tmp-${randomUuid()}.jpg';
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
