import '../chapter.dart';
import '../chapter_number.dart';
import '../manga_source.dart';

/// Stable identity for a website story.
///
/// MangaDex exposes immutable UUIDs. The HTML sources expose no separate story
/// identifier in their pages, so their canonical story URL is the stable
/// reference used by the existing source integration.
String websiteStoryId(MangaSource source, String storyUrl) {
  if (source == MangaSource.mangaDex) {
    final match = RegExp(r'^/title/([0-9a-fA-F-]{36})').firstMatch(Uri.tryParse(storyUrl.trim())?.path ?? '');
    if (match != null) return match.group(1)!.toLowerCase();
  }
  return canonicalWebsiteUrl(storyUrl);
}

/// Stable identity for a chapter on [source].
String websiteChapterId(MangaSource source, MangaChapter chapter) {
  if (source == MangaSource.mangaDex) {
    final id = chapter.mangaDexChapterId?.trim();
    if (id != null && id.isNotEmpty) return id.toLowerCase();
  }
  return canonicalWebsiteUrl(chapter.url);
}

/// Removes fragments, default ports, host case differences, and trailing path
/// slashes without discarding query parameters that may identify a chapter.
String canonicalWebsiteUrl(String value) {
  final trimmed = value.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return trimmed;
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  final defaultPort = (scheme == 'https' && uri.port == 443) || (scheme == 'http' && uri.port == 80);
  var path = uri.path;
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  final port = uri.hasPort && !defaultPort ? ':${uri.port}' : '';
  final query = uri.hasQuery ? '?${uri.query}' : '';
  return '$scheme://$host$port$path$query';
}

MangaSource? mangaSourceFromName(String value) {
  for (final source in MangaSource.values) {
    if (source.name == value) return source;
  }
  return null;
}

/// One chapter as published by a linked website.
class WebsiteChapter {
  const WebsiteChapter({
    required this.chapterId,
    required this.url,
    required this.title,
    this.number,
    this.language,
    this.groups = const [],
  });

  factory WebsiteChapter.fromChapter(MangaSource source, MangaChapter chapter) => WebsiteChapter(
    chapterId: websiteChapterId(source, chapter),
    url: canonicalWebsiteUrl(chapter.url),
    title: chapter.title,
    number: chapter.number,
    language: chapter.language,
    groups: chapter.scanlationGroupCredits,
  );

  factory WebsiteChapter.fromJson(Map<String, Object?> json) => WebsiteChapter(
    chapterId: json['chapterId'] as String,
    url: json['url'] as String,
    title: json['title'] as String? ?? '',
    number: ChapterNumber.tryParse(json['number'] as String?),
    language: json['language'] as String?,
    groups: (json['groups'] as List? ?? const []).cast<String>(),
  );

  final String chapterId;
  final String url;
  final String title;
  final ChapterNumber? number;
  final String? language;
  final List<String> groups;

  Map<String, Object?> toJson() => {
    'chapterId': chapterId,
    'url': url,
    'title': title,
    'number': ?number?.toPlainString(),
    'language': ?language,
    'groups': groups,
  };
}

/// A manual "downloaded elsewhere" mark. Stored separately from real files.
class ManualChapterMark {
  const ManualChapterMark({
    required this.libraryId,
    required this.source,
    required this.storyId,
    required this.chapterId,
    required this.url,
    required this.title,
    required this.markedAt,
    this.number,
    this.language,
    this.groups = const [],
  });

  factory ManualChapterMark.fromJson(Map<String, Object?> json) {
    final source = json['source'] as String;
    final storyId = json['storyId'] as String;
    final chapterId = json['chapterId'] as String;
    return ManualChapterMark(
      libraryId: json['libraryId'] as String? ?? '',
      source: source,
      storyId: storyId,
      chapterId: chapterId,
      url: json['url'] as String? ?? '',
      title: json['title'] as String? ?? '',
      number: ChapterNumber.tryParse(json['number'] as String?),
      language: json['language'] as String?,
      groups: (json['groups'] as List? ?? const []).cast<String>(),
      markedAt: json['markedAt'] as int? ?? 0,
    );
  }

  /// Stable identity of the library story that owns this mark.
  final String libraryId;
  final String source;
  final String storyId;
  final String chapterId;
  final String url;
  final String title;
  final ChapterNumber? number;
  final String? language;
  final List<String> groups;
  final int markedAt;

  String get key => manualChapterKey(libraryId, source, storyId, chapterId);

  WebsiteChapter get chapter =>
      WebsiteChapter(chapterId: chapterId, url: url, title: title, number: number, language: language, groups: groups);

  Map<String, Object?> toJson() => {
    'libraryId': libraryId,
    'source': source,
    'storyId': storyId,
    'chapterId': chapterId,
    'url': url,
    'title': title,
    'number': ?number?.toPlainString(),
    'language': ?language,
    'groups': groups,
    'markedAt': markedAt,
  };
}

String manualChapterKey(String libraryId, String source, String storyId, String chapterId) =>
    '${Uri.encodeComponent(libraryId)}|${Uri.encodeComponent(source)}|'
    '${Uri.encodeComponent(storyId)}|${Uri.encodeComponent(chapterId)}';

/// Relationship between a library story and one website entry.
///
/// [chapters] is the latest chapter snapshot used for display and update
/// detection. Manual marks are stored on the series separately so changing or
/// removing this link never discards them.
class WebsiteLink {
  WebsiteLink({
    required this.source,
    required this.storyId,
    required this.url,
    required this.title,
    required this.language,
    required this.linkedAt,
    required this.updatedAt,
    required this.lastCheckedAt,
    required this.chapters,
    List<String>? newChapterIds,
  }) : newChapterIds = newChapterIds ?? [];

  factory WebsiteLink.fromJson(Map<String, Object?> json) => WebsiteLink(
    source: json['source'] as String,
    storyId: json['storyId'] as String,
    url: json['url'] as String,
    title: json['title'] as String? ?? '',
    language: json['language'] as String? ?? 'en',
    linkedAt: json['linkedAt'] as int? ?? 0,
    updatedAt: json['updatedAt'] as int? ?? 0,
    lastCheckedAt: json['lastCheckedAt'] as int? ?? 0,
    chapters: [
      for (final item in (json['chapters'] as List? ?? const []))
        if (item is Map) WebsiteChapter.fromJson(Map<String, Object?>.from(item)),
    ],
    newChapterIds: (json['newChapterIds'] as List? ?? const []).cast<String>(),
  );

  final String source;
  final String storyId;
  final String url;
  final String title;
  final String language;
  final int linkedAt;
  final int updatedAt;
  final int lastCheckedAt;
  final List<WebsiteChapter> chapters;
  final List<String> newChapterIds;

  MangaSource? get mangaSource => mangaSourceFromName(source);

  Map<String, Object?> toJson() => {
    'source': source,
    'storyId': storyId,
    'url': url,
    'title': title,
    'language': language,
    'linkedAt': linkedAt,
    'updatedAt': updatedAt,
    'lastCheckedAt': lastCheckedAt,
    'chapters': [for (final chapter in chapters) chapter.toJson()],
    'newChapterIds': newChapterIds,
  };
}
