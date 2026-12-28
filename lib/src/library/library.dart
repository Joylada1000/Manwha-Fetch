import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import '../batch_model.dart';
import '../chapter.dart';
import '../chapter_number.dart';
import '../compression.dart';
import '../manga_dex_language.dart';
import '../random_id.dart';
import 'website_links.dart';

/// A chapter file in the destination folder.
typedef Download = ({String uri, String name});

/// A real folder associated with a series.
///
/// Downloaded stories use the selected folder itself ([treeRoot]); local
/// stories use one child folder under the chosen local-library root.
class SeriesFolder {
  SeriesFolder({
    required this.treeUri,
    this.id = '',
    this.uri = '',
    this.name = '',
    this.treeRoot = true,
  });

  factory SeriesFolder.fromJson(Map<String, Object?> json) => SeriesFolder(
    treeUri: json['treeUri'] as String,
    id: json['id'] as String? ?? '',
    uri: json['uri'] as String? ?? '',
    name: json['name'] as String? ?? '',
    treeRoot: json['treeRoot'] as bool? ?? true,
  );

  /// The document tree that grants access to this folder.
  String treeUri;

  /// Current provider document ID and URI. Empty until a legacy tree is resolved.
  String id;
  String uri;
  String name;
  final bool treeRoot;

  bool get resolved => id.isNotEmpty && uri.isNotEmpty;

  String get key => treeRoot ? treeUri : '$treeUri|$id';

  Map<String, Object?> toJson() => {
    'treeUri': treeUri,
    'id': id,
    'uri': uri,
    'name': name,
    'treeRoot': treeRoot,
  };
}

const localSeriesPrefix = 'local://manga/';

String localSeriesUrl(String folderId) => '$localSeriesPrefix${Uri.encodeComponent(folderId)}';

class Series {
  Series({
    required this.url,
    required this.title,
    String? libraryId,
    this.customTitle,
    this.coverUrl,
    this.customCoverPath,
    this.description = '',
    this.chapters = const [],
    List<SeriesFolder>? folders,
    Map<String, Download>? downloads,
    Map<String, int>? pages,
    Set<String>? read,
    this.lastChapterUrl,
    this.openedAt = 0,
    this.saved = false,
    this.downloadFolderTreeUri,
    this.useMainDownloadFolder = false,
    this.websiteLink,
    Map<String, ManualChapterMark>? manualChapters,
  }) : libraryId = switch (libraryId) {
         final value when value != null && value.trim().isNotEmpty => value,
         _ => randomUuid(),
       },
       folders = folders ?? [],
       downloads = downloads ?? {},
       pages = pages ?? {},
       read = read ?? {},
       manualChapters = manualChapters ?? {};

  /// Story URL; the key that ties batches to a series.
  final String url;

  /// Immutable internal identity. Manual marks and website relationships use
  /// this rather than source URLs, which can change across refreshes/rescans.
  final String libraryId;

  String title;

  /// User-set display name that survives source refreshes and local rescans.
  String? customTitle;
  String? coverUrl;

  /// User-picked cover copied into private app storage; overrides [coverUrl].
  String? customCoverPath;
  String description;
  List<MangaChapter> chapters;

  /// Folders this story has files in. Legacy downloaded entries start as
  /// unresolved tree roots and are resolved by the platform when needed.
  final List<SeriesFolder> folders;

  /// By chapter URL.
  final Map<String, Download> downloads;

  /// Last page seen, by chapter URL.
  final Map<String, int> pages;
  final Set<String> read;
  String? lastChapterUrl;
  int openedAt;

  /// Added by the reader, even with nothing downloaded.
  bool saved;

  /// Tree of the dedicated automatic download folder for this story, keyed to
  /// its stable story URL. Null when the story uses the Main Download Folder.
  String? downloadFolderTreeUri;

  /// True when the user chose "Use Main Folder" for this story. Persists so
  /// subsequent downloads do not ask again.
  bool useMainDownloadFolder;

  /// The website entry associated with this library story, if any.
  WebsiteLink? websiteLink;

  /// Externally downloaded website chapters. Kept separately from real files
  /// and from the website relationship so unlinking/relinking never erases it.
  final Map<String, ManualChapterMark> manualChapters;

  bool get isLocal => url.startsWith(localSeriesPrefix);

  bool get hasCustomCover => customCoverPath != null;

  String? get displayCoverUrl => customCoverPath == null ? coverUrl : Uri.file(customCoverPath!).toString();

  /// Only series scanned from the chosen local folder appear in the library.
  bool get inLibrary => isLocal;

  MangaChapter? chapter(String? url) => chapters.where((it) => it.url == url).firstOrNull;

  /// The downloaded chapter after [url] in reading order, or before it when [step] is -1.
  MangaChapter? neighbour(String url, int step) {
    for (var i = chapters.indexWhere((it) => it.url == url) + step; i >= 0 && i < chapters.length; i += step) {
      if (downloads.containsKey(chapters[i].url)) return chapters[i];
    }
    return null;
  }

  Map<String, Object?> toJson() => {
    'libraryId': libraryId,
    'url': url,
    'title': title,
    'customTitle': ?customTitle,
    'coverUrl': ?coverUrl,
    'coverPath': ?customCoverPath,
    'description': description,
    'folders': [for (final it in folders) it.toJson()],
    'chapters': [
      for (final it in chapters)
        {
          'title': it.title,
          'url': it.url,
          'number': ?it.number?.toPlainString(),
          'storyName': ?it.storyName,
          'mangaDexChapterId': ?it.mangaDexChapterId,
          'language': ?it.language,
          'groups': it.scanlationGroupCredits,
        },
    ],
    'downloads': {
      for (final e in downloads.entries) e.key: {'uri': e.value.uri, 'name': e.value.name},
    },
    'pages': pages,
    'read': read.toList(),
    'lastChapterUrl': ?lastChapterUrl,
    'openedAt': openedAt,
    'saved': saved,
    'downloadFolderTreeUri': ?downloadFolderTreeUri,
    'useMainDownloadFolder': useMainDownloadFolder,
    'websiteLink': ?websiteLink?.toJson(),
    'manualChapters': {
      for (final entry in manualChapters.entries)
        entry.key: entry.value.toJson(),
    },
  };

  factory Series.fromJson(Map<String, Object?> json) => Series(
    libraryId: switch (json['libraryId']) {
      final String value when value.trim().isNotEmpty => value,
      _ => null,
    },
    url: json['url'] as String,
    title: json['title'] as String,
    customTitle: json['customTitle'] as String?,
    coverUrl: json['coverUrl'] as String?,
    customCoverPath: json['coverPath'] as String?,
    description: json['description'] as String? ?? '',
    folders: [
      for (final it in (json['folders'] as List? ?? const []).cast<Map<String, Object?>>())
        SeriesFolder.fromJson(it),
    ],
    chapters: [
      for (final it in (json['chapters'] as List).cast<Map<String, Object?>>())
        MangaChapter(
          title: it['title'] as String,
          url: it['url'] as String,
          number: ChapterNumber.tryParse(it['number'] as String?),
          storyName: it['storyName'] as String?,
          mangaDexChapterId: it['mangaDexChapterId'] as String?,
          language: it['language'] as String?,
          scanlationGroupCredits: (it['groups'] as List).cast<String>(),
        ),
    ],
    downloads: {
      for (final e in (json['downloads'] as Map<String, Object?>).entries)
        e.key: (uri: (e.value as Map)['uri'] as String, name: (e.value as Map)['name'] as String),
    },
    pages: (json['pages'] as Map).cast<String, int>(),
    read: (json['read'] as List).cast<String>().toSet(),
    lastChapterUrl: json['lastChapterUrl'] as String?,
    openedAt: json['openedAt'] as int? ?? 0,
    saved: json['saved'] as bool? ?? false,
    downloadFolderTreeUri: json['downloadFolderTreeUri'] as String?,
    useMainDownloadFolder: json['useMainDownloadFolder'] as bool? ?? false,
    websiteLink: switch (json['websiteLink']) {
      final Map value => WebsiteLink.fromJson(Map<String, Object?>.from(value)),
      _ => null,
    },
    manualChapters: {
      for (final entry
          in switch (json['manualChapters']) {
            final Map value => value.entries,
            _ => const <MapEntry<dynamic, dynamic>>[],
          })
        if (entry.value is Map)
          entry.key as String: ManualChapterMark.fromJson(
            Map<String, Object?>.from(entry.value as Map),
          ),
    },
  );
}

/// Series, reading progress and settings, kept in one app-private JSON file.
class Library {
  Library(this._file) {
    if (_load()) unawaited(save());
  }

  final File _file;
  final series = <String, Series>{};

  var _pendingWrites = 0;
  Future<void> _writeTail = Future.value();
  Object? _lastError;

  /// Chapter files the user deleted, so old batch manifests do not bring them back.
  final _removed = <String>{};

  /// Stories whose existing downloads have already been associated with their
  /// batch folders. Prevents historical manifests re-adding an old folder tree
  /// after a physical rename; new downloads still record their destination.
  final _foldersSeeded = <String>{};

  /// New local-folder ID -> old ID after a physical folder rename. Keeps
  /// progress attached when the scan sees a different provider document ID.
  final localFolderAliases = <String, String>{};

  String? destinationUri;
  String? destinationName;
  String? localFolderUri;
  String? localFolderName;
  var format = ChapterOutputFormat.cbz;
  var compressionMode = CompressionMode.original;
  var chapterConcurrency = 2;
  var pagedReader = false;
  var rightToLeft = false;
  var seriesAtOnce = 2;
  var pagesAtOnce = 6;
  var wifiOnly = false;
  var mangaDexLanguage = MangaDexLanguage.english;

  /// Finished batches cleared from the Downloads tab.
  final dismissed = <String>{};

  List<Series> get shelf =>
      series.values.where((it) => it.inLibrary).toList()..sort((a, b) => b.openedAt.compareTo(a.openedAt));

  /// Loads stored state. Returns true when legacy records needed a new stable ID.
  bool _load() {
    if (!_file.existsSync()) return false;
    var migrated = false;
    try {
      final json = jsonDecode(_file.readAsStringSync()) as Map<String, Object?>;
      for (final item in (json['series'] as List).cast<Map<String, Object?>>()) {
        final storedId = item['libraryId'];
        final entry = Series.fromJson(item);
        if (storedId is! String || storedId.trim().isEmpty) migrated = true;
        series[entry.url] = entry;
      }
      _removed.addAll((json['removed'] as List? ?? const []).cast<String>());
      destinationUri = json['destinationUri'] as String?;
      destinationName = json['destinationName'] as String?;
      localFolderUri = json['localFolderUri'] as String?;
      localFolderName = json['localFolderName'] as String?;
      format = ChapterOutputFormat.tryParse(json['format'] as String? ?? '') ?? format;
      compressionMode = CompressionMode.tryParse(json['compressionMode'] as String? ?? '') ?? compressionMode;
      chapterConcurrency = (json['chapterConcurrency'] as int? ?? 2).clamp(1, 4);
      pagedReader = json['pagedReader'] as bool? ?? false;
      rightToLeft = json['rightToLeft'] as bool? ?? false;
      seriesAtOnce = (json['seriesAtOnce'] as int? ?? 2).clamp(1, 3);
      pagesAtOnce = (json['pagesAtOnce'] as int? ?? 6).clamp(1, 10);
      wifiOnly = json['wifiOnly'] as bool? ?? false;
      final language = json['mangaDexLanguage'];
      mangaDexLanguage = (language is String ? MangaDexLanguage.tryParse(language) : null) ?? MangaDexLanguage.english;
      dismissed.addAll((json['dismissed'] as List? ?? const []).cast<String>());
      _foldersSeeded.addAll((json['foldersSeeded'] as List? ?? const []).cast<String>());
      final aliases = json['localFolderAliases'];
      if (aliases is Map) {
        for (final entry in aliases.entries) {
          if (entry.key is String && entry.value is String) {
            localFolderAliases[entry.key as String] = entry.value as String;
          }
        }
      }
    } catch (_) {
      // Keep the unreadable file for inspection instead of overwriting it.
      _file.renameSync('${_file.path}.corrupt');
      series.clear();
      return false;
    }
    return migrated;
  }

  /// Queues a durable write. The JSON encode and disk write run on a background
  /// isolate, serialized, so page-turn progress records never block the UI.
  /// The returned future completes when this write reaches the file; call
  /// [flush] when every queued write must be on disk before continuing.
  Future<void> save() {
    _pendingWrites++;
    final write = _writeTail.catchError((_) {}).then((_) => _writeNow());
    _writeTail = write.catchError((_) {}).whenComplete(() => _pendingWrites--);
    return _writeTail;
  }

  /// Completes once every queued save has reached the file; rethrows the first
  /// write failure since the previous flush.
  Future<void> flush() async {
    while (_pendingWrites > 0) {
      await _writeTail;
    }
    final error = _lastError;
    _lastError = null;
    if (error != null) throw error;
  }

  Map<String, Object?> _snapshot() => {
    'series': [for (final it in series.values) it.toJson()],
    'removed': _removed.toList(),
    'localFolderAliases': localFolderAliases,
    'foldersSeeded': _foldersSeeded.toList(),
    'destinationUri': ?destinationUri,
    'destinationName': ?destinationName,
    'localFolderUri': ?localFolderUri,
    'localFolderName': ?localFolderName,
    'format': format.wireName,
    'compressionMode': compressionMode.wireName,
    'chapterConcurrency': chapterConcurrency,
    'pagedReader': pagedReader,
    'rightToLeft': rightToLeft,
    'seriesAtOnce': seriesAtOnce,
    'pagesAtOnce': pagesAtOnce,
    'wifiOnly': wifiOnly,
    'mangaDexLanguage': mangaDexLanguage.code,
    'dismissed': dismissed.toList(),
  };

  Future<void> _writeNow() async {
    final path = _file.path;
    final snapshot = _snapshot();
    try {
      await Isolate.run(() => _persist(path, snapshot));
    } catch (error) {
      _lastError = error;
      rethrow;
    }
  }

  static Future<void> _persist(String path, Map<String, Object?> snapshot) async {
    File(path).parent.createSync(recursive: true);
    final temp = File('$path.tmp');
    temp.writeAsStringSync(jsonEncode(snapshot), flush: true);
    temp.renameSync(path);
  }

  /// Replaces the chosen local folder's series, preserving reading progress.
  Future<void> replaceLocalSeries(List<Series> scanned) async {
    final previous = series.values.where((it) => it.isLocal).toList();
    final byUrl = {for (final it in previous) it.url: it};
    final byTitle = {for (final it in previous) it.title: it};
    for (final it in previous) {
      series.remove(it.url);
    }
    for (final fresh in scanned) {
      final folderId = fresh.folders.firstOrNull?.id;
      final aliasId = folderId == null ? null : localFolderAliases[folderId];
      final old = byUrl[fresh.url] ?? (aliasId == null ? null : byUrl[localSeriesUrl(aliasId)]) ?? byTitle[fresh.title];
      if (folderId != null) localFolderAliases.remove(folderId);
      if (old != null) {
        // Folder rename can change every chapter's provider ID. Match files
        // by name so page position and finished state follow the chapter.
        final oldByFile = <String, String>{};
        final oldByTitle = <String, List<String>>{};
        for (final chapter in old.chapters) {
          final fileName = old.downloads[chapter.url]?.name;
          if (fileName != null) oldByFile[fileName] = chapter.url;
          (oldByTitle[chapter.title] ??= []).add(chapter.url);
        }
        String? oldChapterUrl(MangaChapter chapter) {
          final fileName = fresh.downloads[chapter.url]?.name;
          final byFile = fileName == null ? null : oldByFile[fileName];
          if (byFile != null) return byFile;
          final candidates = oldByTitle[chapter.title];
          return candidates != null && candidates.length == 1 ? candidates.single : null;
        }

        final kept = Series(
          libraryId: old.libraryId,
          url: fresh.url,
          title: old.customTitle ?? fresh.title,
          customTitle: old.customTitle,
          coverUrl: fresh.coverUrl,
          customCoverPath: old.customCoverPath,
          description: fresh.description,
          chapters: fresh.chapters,
          folders: fresh.folders,
          downloads: fresh.downloads,
          pages: fresh.pages,
          read: fresh.read,
          lastChapterUrl: fresh.lastChapterUrl,
          openedAt: old.openedAt,
          saved: fresh.saved,
          downloadFolderTreeUri: fresh.downloadFolderTreeUri,
          useMainDownloadFolder: fresh.useMainDownloadFolder,
          websiteLink: old.websiteLink,
          manualChapters: {...old.manualChapters},
        );
        for (final chapter in kept.chapters) {
          final previousUrl = oldChapterUrl(chapter);
          if (previousUrl == null) continue;
          final page = old.pages[previousUrl];
          if (page != null) kept.pages[chapter.url] = page;
          if (old.read.contains(previousUrl)) kept.read.add(chapter.url);
          if (old.lastChapterUrl == previousUrl) kept.lastChapterUrl = chapter.url;
        }
        series[kept.url] = kept;
      } else {
        series[fresh.url] = fresh;
      }
    }
    await save();
  }

  /// Historical manifests for [storyUrl] must not re-add a folder tree after
  /// the story's real folder has been renamed.
  void markFoldersSeeded(String storyUrl) => _foldersSeeded.add(storyUrl);

  /// Records every chapter a batch has published. Returns whether anything changed.
  bool absorb(Iterable<BatchManifest> manifests) {
    var changed = false;
    final seedOnLegacy = <String>{};
    for (final manifest in manifests) {
      for (final record in manifest.chapters) {
        if (record.state != ChapterRunState.complete || !record.hasVerifiedPublication) continue;
        final uri = record.publishedUri!;
        if (_removed.contains(uri)) continue;
        final entry = series.putIfAbsent(
          manifest.storyUrl,
          () => Series(url: manifest.storyUrl, title: manifest.storyName ?? manifest.storyUrl),
        );
        if (entry.chapter(record.url) == null) {
          entry.chapters = [
            ...entry.chapters,
            MangaChapter(title: record.title, url: record.url, number: ChapterNumber.tryParse(record.number)),
          ];
        }
        final hasDownload = entry.downloads.containsKey(record.url);
        final legacyFolder = hasDownload && !_foldersSeeded.contains(manifest.storyUrl);
        final destination = manifest.destinationUri;
        if (destination.isNotEmpty && (!hasDownload || legacyFolder) && !entry.folders.any((it) => it.treeUri == destination)) {
          entry.folders.add(SeriesFolder(treeUri: destination));
          changed = true;
        }
        if (hasDownload) {
          if (legacyFolder) seedOnLegacy.add(manifest.storyUrl);
          // A completed manifest is historical. Never replace a live download
          // reference: it may have been relinked after a folder rename.
          continue;
        }
        entry.downloads[record.url] = (uri: uri, name: record.publishedName!);
        _foldersSeeded.add(manifest.storyUrl);
        changed = true;
      }
    }
    for (final url in seedOnLegacy) {
      if (_foldersSeeded.add(url)) changed = true;
    }
    if (changed) save();
    return changed;
  }

  Future<void> forgetDownload(Series entry, String chapterUrl) async {
    final removed = entry.downloads.remove(chapterUrl);
    if (removed != null) _removed.add(removed.uri);
    await save();
  }

  /// Takes a freshly fetched series, keeping progress and downloads.
  Series merge(Series fetched) {
    final existing = series[fetched.url];
    if (existing == null) return series[fetched.url] = fetched;
    existing
      ..title = existing.customTitle ?? fetched.title
      ..coverUrl = fetched.coverUrl ?? existing.coverUrl
      ..description = fetched.description
      // Downloaded chapters stay listed even if the source dropped them.
      ..chapters = [
        ...fetched.chapters,
        for (final old in existing.chapters)
          if (existing.downloads.containsKey(old.url) && !fetched.chapters.any((it) => it.url == old.url)) old,
      ];
    return existing;
  }
}
