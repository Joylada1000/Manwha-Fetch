import 'dart:math';

import 'chapter.dart';
import 'chapter_number.dart';
import 'failures.dart';

abstract final class ChapterFileNames {
  static const _maxLabelCodePoints = 80;
  static const _maxCreditCodePoints = 36;
  static final _invalidCharacters = RegExp(r'[\x00-\x1F\x7F-\x9F/\\:*?"<>|]');
  static final _whitespace = RegExp(r'[ \t\n\v\f\r]+');
  static final _edgeSpacesAndDots = RegExp(r'^[ .]+|[ .]+$');
  static final _slugSeparator = RegExp('[-_]+');

  static String candidate(
    int sequence,
    String storyName,
    ChapterOutputFormat format, {
    String? chapterNumber,
    List<String> mangaDexCredits = const [],
  }) {
    require(sequence > 0, 'Chapter sequence must be positive.');
    final sanitized = _sanitize(storyName);
    final cleaned = sanitized.isEmpty ? 'chapter' : sanitized;
    final credits = mangaDexCredits.map(_sanitize).where((it) => it.trim().isNotEmpty).toSet().join(' + ');
    final String label;
    if (credits.isEmpty) {
      label = _truncate(cleaned, _maxLabelCodePoints);
    } else {
      final prefix = 'MangaDex - ${_truncate(credits, _maxCreditCodePoints)} - ';
      label = prefix + _truncate(cleaned, max(_maxLabelCodePoints - prefix.runes.length, 8));
    }
    final parsed = ChapterNumber.tryParse(chapterNumber);
    final number = parsed != null && !parsed.isNegative
        ? parsed.stripTrailingZeros().toPlainString()
        : sequence.toString().padLeft(3, '0');
    return '$number, $label.${format.extension}';
  }

  static String storyNameFromUrl(String url) {
    try {
      final segments = Uri.parse(url).pathSegments.where((it) => it.isNotEmpty);
      final name = segments.isEmpty ? '' : segments.last.replaceAll(_slugSeparator, ' ');
      return name.trim().isEmpty ? 'story' : name;
    } catch (_) {
      return 'story';
    }
  }

  static String withCollisionSuffix(String name, Iterable<String> existingNames) {
    final existing = existingNames.map((it) => it.toLowerCase()).toSet();
    if (!existing.contains(name.toLowerCase())) return name;
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final extension = dot > 0 ? name.substring(dot) : '';
    var suffix = 2;
    while (existing.contains('$stem ($suffix)$extension'.toLowerCase())) {
      suffix++;
    }
    return '$stem ($suffix)$extension';
  }

  static String _sanitize(String value) =>
      value.replaceAll(_invalidCharacters, ' ').replaceAll(_whitespace, ' ').replaceAll(_edgeSpacesAndDots, '');

  static String _truncate(String value, int maxCodePoints) {
    final result = String.fromCharCodes(value.runes.take(maxCodePoints));
    return result.isEmpty ? 'chapter' : result;
  }
}
