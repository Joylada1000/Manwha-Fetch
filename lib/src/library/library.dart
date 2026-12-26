import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import '../batch_model.dart';
import '../chapter.dart';
import '../chapter_number.dart';
import '../compression.dart';
import '../manga_dex_language.dart';

/// A chapter file in the destination folder.
typedef Download = ({String uri, String name});

const localSeriesPrefix = 'local://manga/';

String localSeriesUrl(String folderId) => '$localSeriesPrefix${Uri.encodeComponent(folderId)}';

class Series {
  Series({
    required this.url,
    required this.title,
    this.customTitle,
    this.coverUrl,
    this.customCoverPath,
    this.description = '',
    this.chapters = const [],
    Map<String, Download>? downloads,
    Map<String, int>? pages,
    Set<String>? read,
    this.lastChapterUrl,
    this.openedAt = 0,
    this.saved = false,
  }) : downloads = downloads ?? {},
       pages = pages ?? {},
       read = read ?? {};

  /// Story URL; the key that ties batches to a series.
  final String url;
  String title;

  /// User-set display name that survives source refreshes and local rescans.
  String? customTitle;
  String? coverUrl;

  /// User-picked cover copied into private app storage; overrides [coverUrl].
  String? customCoverPath;
  String description;
  List<MangaChapter> chapters;

  /// By chapter URL.
  final Map<String, Download> downloads;

  /// Last page seen, by chapter URL.
  final Map<String, int> pages;
  final Set<String> read;
  String? lastChapterUrl;
  int openedAt;

  /// Added by the reader, even with nothing downloaded.
  bool saved;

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
    'url': url,
    'title': title,
    'customTitle': ?customTitle,
    'coverUrl': ?coverUrl,
    'coverPath': ?customCoverPath,
    'description': description,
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
  };

  factory Series.fromJson(Map<String, Object?> json) => Series(
    url: json['url'] as String,
    title: json['title'] as String,
    customTitle: json['customTitle'] as String?,
    coverUrl: json['coverUrl'] as String?,
    customCoverPath: json['coverPath'] as String?,
    description: json['description'] as String? ?? '',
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
  );
}

/// Series, reading progress and settings, kept in one app-private JSON file.
class Library {
  Library(this._file) {
    _load();
  }

  final File _file;
  final series = <String, Series>{};

  var _pendingWrites = 0;
  Future<void> _writeTail = Future.value();
  Object? _lastError;

  /// Chapter files the user deleted, so old batch manifests do not bring them back.
  final _removed = <String>{};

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

  void _load() {
    if (!_file.existsSync()) return;
    try {
      final json = jsonDecode(_file.readAsStringSync()) as Map<String, Object?>;
      for (final item in (json['series'] as List).cast<Map<String, Object?>>()) {
        final entry = Series.fromJson(item);
        series[entry.url] = entry;
      }
      _removed.addAll((json['removed'] as List).cast<String>());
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
    } catch (_) {
      // Keep the unreadable file for inspection instead of overwriting it.
      _file.renameSync('${_file.path}.corrupt');
      series.clear();
    }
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
      final old = byUrl[fresh.url] ?? byTitle[fresh.title];
      if (old != null) {
        fresh
          ..title = old.customTitle ?? fresh.title
          ..pages.addAll(old.pages)
          ..read.addAll(old.read)
          ..openedAt = old.openedAt
          ..customCoverPath = old.customCoverPath
          ..customTitle = old.customTitle;
        final last = old.lastChapterUrl;
        if (last != null && fresh.downloads.containsKey(last)) fresh.lastChapterUrl = last;
      }
      series[fresh.url] = fresh;
    }
    await save();
  }

  /// Records every chapter a batch has published. Returns whether anything changed.
  bool absorb(Iterable<BatchManifest> manifests) {
    var changed = false;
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
        if (entry.downloads[record.url]?.uri == uri) continue;
        entry.downloads[record.url] = (uri: uri, name: record.publishedName!);
        changed = true;
      }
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
