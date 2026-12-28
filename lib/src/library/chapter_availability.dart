import '../chapter.dart';
import 'library.dart';
import 'website_links.dart';

/// One unique chapter row shown to the user.
///
/// Real files and manual website marks remain separate origins; [downloaded] is
/// only the combined display state.
class ChapterAvailability {
  const ChapterAvailability({
    required this.chapter,
    required this.fileAvailable,
    required this.manuallyMarked,
    this.websiteChapter,
    this.isNew = false,
    this.orphanMark = false,
  });

  final MangaChapter chapter;
  final bool fileAvailable;
  final bool manuallyMarked;
  final WebsiteChapter? websiteChapter;
  final bool isNew;

  /// A manual mark whose chapter is no longer present in the website snapshot.
  final bool orphanMark;

  bool get downloaded => fileAvailable || manuallyMarked;
  bool get playable => fileAvailable;
}

class LinkedChapterOption {
  const LinkedChapterOption({
    required this.chapter,
    required this.fileAvailable,
    required this.manuallyMarked,
    required this.isNew,
    required this.orphanMark,
  });

  final WebsiteChapter chapter;
  final bool fileAvailable;
  final bool manuallyMarked;
  final bool isNew;
  final bool orphanMark;

  bool get downloaded => fileAvailable || manuallyMarked;
}

/// Manual marks belonging to the series' current website link only.
Iterable<ManualChapterMark> currentLinkMarks(Series series) sync* {
  final link = series.websiteLink;
  if (link == null) return;
  for (final mark in series.manualChapters.values) {
    if (mark.libraryId == series.libraryId && mark.source == link.source && mark.storyId == link.storyId) {
      yield mark;
    }
  }
}

/// Website snapshot plus orphaned manual marks, in stable website order.
List<WebsiteChapter> linkedWebsiteChapters(Series series) {
  final link = series.websiteLink;
  if (link == null) return const [];
  final seen = <String>{};
  final chapters = <WebsiteChapter>[];
  for (final chapter in link.chapters) {
    if (seen.add(chapter.chapterId)) chapters.add(chapter);
  }
  final orphans = [
    for (final mark in currentLinkMarks(series))
      if (!seen.contains(mark.chapterId)) mark,
  ]..sort((a, b) => a.markedAt.compareTo(b.markedAt));
  for (final mark in orphans) {
    seen.add(mark.chapterId);
    chapters.add(mark.chapter);
  }
  return chapters;
}

/// Merges real chapter rows with the current website chapter list.
///
/// Automatic matching is deliberately conservative:
/// 1. stable website chapter ID;
/// 2. canonical chapter URL;
/// 3. for local libraries only, an unambiguous chapter number with compatible
///    numbering. Titles and filenames are never used as identity.
List<ChapterAvailability> chapterAvailability(Series series) {
  final base = [
    for (final chapter in series.chapters)
      ChapterAvailability(
        chapter: chapter,
        fileAvailable: series.downloads.containsKey(chapter.url),
        manuallyMarked: false,
      ),
  ];
  final link = series.websiteLink;
  final source = link?.mangaSource;
  if (link == null || source == null) return base;

  final marks = {for (final mark in currentLinkMarks(series)) mark.chapterId: mark};
  final websites = [
    for (final chapter in linkedWebsiteChapters(series))
      (
        chapter: chapter,
        marked: marks[chapter.chapterId],
        orphan: !link.chapters.any((it) => it.chapterId == chapter.chapterId),
      ),
  ];
  final matchBase = <int, int>{};
  final usedWebsites = <int>{};

  void matchPairs(Map<String, List<int>> baseGroups, Map<String, List<int>> siteGroups) {
    for (final entry in siteGroups.entries) {
      if (entry.value.length != 1) continue;
      final wIndex = entry.value.single;
      if (usedWebsites.contains(wIndex)) continue;
      final b = baseGroups[entry.key];
      if (b == null || b.length != 1) continue;
      final bIndex = b.single;
      if (matchBase.containsKey(bIndex)) continue;
      matchBase[bIndex] = wIndex;
      usedWebsites.add(wIndex);
    }
  }

  Map<String, List<int>> groupsBy(int length, String? Function(int index) key) {
    final groups = <String, List<int>>{};
    for (var i = 0; i < length; i++) {
      final value = key(i);
      if (value != null) (groups[value] ??= []).add(i);
    }
    return groups;
  }

  // Stable source chapter ID. MangaDex UUIDs are globally unique; canonical
  // website URLs are stable for the HTML sources.
  matchPairs(
    groupsBy(base.length, (index) {
      final id = base[index].chapter.mangaDexChapterId?.trim();
      if (id != null && id.isNotEmpty) return id.toLowerCase();
      if (!series.isLocal) {
        final value = base[index].chapter.url.trim();
        if (value.startsWith('http://') || value.startsWith('https://')) {
          return canonicalWebsiteUrl(value);
        }
      }
      return null;
    }),
    groupsBy(websites.length, (index) {
      final chapter = websites[index].chapter;
      if (chapter.chapterId.contains('://')) return chapter.chapterId;
      return chapter.chapterId.toLowerCase();
    }),
  );

  // Canonical URLs are reliable even when an HTML chapter's ID is its URL.
  matchPairs(
    groupsBy(base.length, (index) {
      final value = base[index].chapter.url.trim();
      return value.startsWith('http://') || value.startsWith('https://') ? canonicalWebsiteUrl(value) : null;
    }),
    groupsBy(websites.length, (index) => websites[index].chapter.url),
  );

  // Number-only fallback is limited to local folders, which have no source
  // chapter IDs. It requires one exact non-negative number on each side,
  // matching numbering markers, and no ambiguous/volume-style labels.
  if (series.isLocal) {
    matchPairs(
      groupsBy(base.length, (index) {
        final chapter = base[index].chapter;
        final number = chapter.number;
        if (number == null || number.isNegative || !_compatibleTitle(chapter.title)) {
          return null;
        }
        return number.toPlainString();
      }),
      groupsBy(websites.length, (index) {
        final chapter = websites[index].chapter;
        final number = chapter.number;
        if (number == null || number.isNegative || !_compatibleTitle(chapter.title)) {
          return null;
        }
        return number.toPlainString();
      }),
    );
  }

  final rows = <ChapterAvailability>[];
  final matchWebsiteToBase = {for (final entry in matchBase.entries) entry.value: entry.key};
  for (var i = 0; i < base.length; i++) {
    final match = matchBase[i];
    if (match == null) {
      rows.add(base[i]);
      continue;
    }
    final website = websites[match];
    rows.add(
      ChapterAvailability(
        chapter: base[i].chapter,
        fileAvailable: base[i].fileAvailable,
        manuallyMarked: website.marked != null,
        websiteChapter: website.chapter,
        isNew: link.newChapterIds.contains(website.chapter.chapterId),
        orphanMark: website.orphan,
      ),
    );
  }
  for (var i = 0; i < websites.length; i++) {
    if (matchWebsiteToBase.containsKey(i)) continue;
    final website = websites[i];
    final chapter = website.chapter;
    rows.add(
      ChapterAvailability(
        chapter: MangaChapter(
          title: chapter.title.isEmpty ? 'Chapter' : chapter.title,
          url: chapter.url,
          number: chapter.number,
          storyName: series.title,
          language: chapter.language,
          scanlationGroupCredits: chapter.groups,
        ),
        fileAvailable: false,
        manuallyMarked: website.marked != null,
        websiteChapter: chapter,
        isNew: link.newChapterIds.contains(chapter.chapterId),
        orphanMark: website.orphan,
      ),
    );
  }
  return rows;
}

final _incompatibleNumbering = RegExp(
  r'\b(?:vol(?:ume)?|season|special|oneshot|one-shot|extra|omake|prologue|epilogue)\b',
  caseSensitive: false,
);

bool _compatibleTitle(String title) => !_incompatibleNumbering.hasMatch(title);

/// URLs of base chapters already covered by a manual website mark.
Set<String> manuallyMarkedChapterUrls(Series series) {
  final baseUrls = {for (final chapter in series.chapters) chapter.url};
  return {
    for (final row in chapterAvailability(series))
      if (row.manuallyMarked && baseUrls.contains(row.chapter.url)) row.chapter.url,
  };
}

List<LinkedChapterOption> linkedChapterOptions(Series series) {
  final link = series.websiteLink;
  if (link == null) return const [];
  final availability = chapterAvailability(series);
  final byWebsiteId = <String, ChapterAvailability>{};
  for (final row in availability) {
    final id = row.websiteChapter?.chapterId;
    if (id != null) byWebsiteId[id] = row;
  }
  final rows = <LinkedChapterOption>[];
  for (final chapter in linkedWebsiteChapters(series)) {
    final row = byWebsiteId[chapter.chapterId];
    if (row == null) continue;
    rows.add(
      LinkedChapterOption(
        chapter: chapter,
        fileAvailable: row.fileAvailable,
        manuallyMarked: row.manuallyMarked,
        isNew: row.isNew,
        orphanMark: row.orphanMark,
      ),
    );
  }
  return rows;
}
