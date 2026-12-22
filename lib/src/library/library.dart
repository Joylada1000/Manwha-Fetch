import 'dart:convert';
import 'dart:io';

import '../batch_model.dart';
import '../chapter.dart';
import '../chapter_number.dart';

/// A chapter file in the destination folder.
typedef Download = ({String uri, String name});

class Series {
  Series({
    required this.url,
    required this.title,
    this.coverUrl,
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
  String? coverUrl;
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

  bool get inLibrary => saved || downloads.isNotEmpty;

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
    'coverUrl': ?coverUrl,
    'description': description,
    'chapters': [
      for (final it in chapters)
        {
          'title': it.title,
          'url': it.url,
          'number': ?it.number?.toPlainString(),
          'storyName': ?it.storyName,
          'mangaDexChapterId': ?it.mangaDexChapterId,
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
    coverUrl: json['coverUrl'] as String?,
    description: json['description'] as String? ?? '',
    chapters: [
      for (final it in (json['chapters'] as List).cast<Map<String, Object?>>())
        MangaChapter(
          title: it['title'] as String,
          url: it['url'] as String,
          number: ChapterNumber.tryParse(it['number'] as String?),
          storyName: it['storyName'] as String?,
          mangaDexChapterId: it['mangaDexChapterId'] as String?,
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

  /// Chapter files the user deleted, so old batch manifests do not bring them back.
  final _removed = <String>{};

  String? destinationUri;
  String? destinationName;
  var format = ChapterOutputFormat.cbz;
  var chapterConcurrency = 2;
  var pagedReader = false;
  var rightToLeft = false;
  var seriesAtOnce = 2;
  var pagesAtOnce = 6;
  var wifiOnly = false;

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
      format = ChapterOutputFormat.tryParse(json['format'] as String? ?? '') ?? format;
      chapterConcurrency = (json['chapterConcurrency'] as int? ?? 2).clamp(1, 4);
      pagedReader = json['pagedReader'] as bool? ?? false;
      rightToLeft = json['rightToLeft'] as bool? ?? false;
      seriesAtOnce = (json['seriesAtOnce'] as int? ?? 2).clamp(1, 3);
      pagesAtOnce = (json['pagesAtOnce'] as int? ?? 6).clamp(1, 10);
      wifiOnly = json['wifiOnly'] as bool? ?? false;
      dismissed.addAll((json['dismissed'] as List? ?? const []).cast<String>());
    } catch (_) {
      // Keep the unreadable file for inspection instead of overwriting it.
      _file.renameSync('${_file.path}.corrupt');
      series.clear();
    }
  }

  void save() {
    _file.parent.createSync(recursive: true);
    final temp = File('${_file.path}.tmp');
    temp.writeAsStringSync(
      jsonEncode({
        'series': [for (final it in series.values) it.toJson()],
        'removed': _removed.toList(),
        'destinationUri': ?destinationUri,
        'destinationName': ?destinationName,
        'format': format.wireName,
        'chapterConcurrency': chapterConcurrency,
        'pagedReader': pagedReader,
        'rightToLeft': rightToLeft,
        'seriesAtOnce': seriesAtOnce,
        'pagesAtOnce': pagesAtOnce,
        'wifiOnly': wifiOnly,
        'dismissed': dismissed.toList(),
      }),
      flush: true,
    );
    temp.renameSync(_file.path);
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

  void forgetDownload(Series entry, String chapterUrl) {
    final removed = entry.downloads.remove(chapterUrl);
    if (removed != null) _removed.add(removed.uri);
    save();
  }

  /// Takes a freshly fetched series, keeping progress and downloads.
  Series merge(Series fetched) {
    final existing = series[fetched.url];
    if (existing == null) return series[fetched.url] = fetched;
    existing
      ..title = fetched.title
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
