import 'chapter_number.dart';

enum ChapterOutputFormat {
  cbz('CBZ'),
  pdf('PDF');

  const ChapterOutputFormat(this.label);

  final String label;

  /// Name stored in batch manifests.
  String get wireName => label;
  String get extension => name;

  static ChapterOutputFormat? tryParse(String value) {
    for (final format in values) {
      if (format.wireName == value) return format;
    }
    return null;
  }
}

/// One selectable chapter, from any source.
class MangaChapter {
  const MangaChapter({
    required this.title,
    required this.url,
    this.number,
    this.storyName,
    this.mangaDexChapterId,
    this.language,
    this.scanlationGroupCredits = const [],
  });

  final String title;
  final String url;
  final ChapterNumber? number;
  final String? storyName;
  final String? mangaDexChapterId;

  /// MangaDex language code for chapters fetched from its catalog.
  final String? language;
  final List<String> scanlationGroupCredits;
}
