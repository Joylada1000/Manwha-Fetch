import 'dart:convert';

import 'chapter.dart';
import 'chapter_number.dart';
import 'failures.dart';
import 'manga_source.dart';
import 'uris.dart';

/// Parses complete story/reader payloads embedded in WhyToon's Next.js Flight stream.
class WhyToonParser {
  const WhyToonParser();

  static final _cdn = Uri.parse('https://storage.whytoon.com/');

  List<MangaChapter> parseStory(String html, String storyUrl) {
    final base = MangaUrlPolicy.validateDocument(MangaSource.whyToon, storyUrl);
    final path = _pathSegments(base);
    if (path.length != 2 || path[0] != 'content') {
      throw const ParseException('WhyToon story URL has no story slug');
    }
    final slug = path[1];
    final candidates = _jsonObjects(_flightText(html)).where((it) => it['contentSlug'] == slug).toList();
    final owner =
        candidates.where((it) => it['episodes'] is List).firstOrNull ??
        candidates.where((it) => it.containsKey('episodes')).firstOrNull;
    if (owner == null) throw const ParseException('WhyToon complete episode list was not found');
    final episodes = owner['episodes'];
    if (episodes is! List) throw const ParseException('WhyToon episode list is incomplete');
    String titleOf(Map<String, Object?> entry) => (entry['title'] ?? entry['contentTitle'])?.toString().trim() ?? '';
    final ownerTitle = [titleOf(owner), ...candidates.map(titleOf)].where((it) => it.isNotEmpty).firstOrNull ?? '';
    final storyName = ownerTitle.isEmpty ? slug : ownerTitle;

    final found = <String, (int, MangaChapter)>{};
    for (final (index, episode) in episodes.indexed) {
      if (episode is! Map) throw const ParseException('WhyToon episode entry is malformed');
      final number = ChapterNumber.tryParse(episode['no']?.toString().trim());
      if (number == null) throw const ParseException('WhyToon episode number is invalid');
      final numberPath = number.stripTrailingZeros().toPlainString();
      final url = MangaUrlPolicy.resolveDocument(
        MangaSource.whyToon,
        base,
        '/content/${Uri.encodeComponent(slug)}/$numberPath',
      ).toString();
      final name = episode['name']?.toString().trim() ?? '';
      found.putIfAbsent(
        url,
        () => (
          index,
          MangaChapter(
            title: name.isEmpty ? 'Episode $numberPath' : name,
            url: url,
            number: number,
            storyName: storyName,
          ),
        ),
      );
    }
    if (found.isEmpty) throw const ParseException('WhyToon complete episode list is empty');
    final ordered = found.values.toList()
      ..sort((left, right) {
        final byNumber = left.$2.number!.compareTo(right.$2.number!);
        return byNumber != 0 ? byNumber : left.$1.compareTo(right.$1);
      });
    return [for (final (_, chapter) in ordered) chapter];
  }

  List<String> parseImages(String html, String chapterUrl) {
    final path = _pathSegments(MangaUrlPolicy.validateDocument(MangaSource.whyToon, chapterUrl));
    if (path.length != 3 || path[0] != 'content') throw const ParseException('WhyToon chapter URL is invalid');
    final slug = path[1];
    final requested = ChapterNumber.tryParse(path[2]);
    if (requested == null) throw const ParseException('WhyToon chapter number is invalid');
    final owner = _jsonObjects(_flightText(html))
        .where(
          (it) => it['slug'] == slug && ChapterNumber.tryParse(it['no']?.toString()) == requested && it['data'] is Map,
        )
        .firstOrNull;
    if (owner == null) throw const ParseException('WhyToon reader data does not match requested episode');
    final images = (owner['data'] as Map)['images'];
    if (images is! List) throw const ParseException('WhyToon reader image list is missing');
    final result = <String>[];
    for (final image in images) {
      if (image is! String) throw const ParseException('WhyToon reader image entry is malformed');
      final bool isAbsolute;
      try {
        isAbsolute = parseStrictUri(image).hasScheme;
      } on FormatException catch (failure) {
        throw ParseException('WhyToon reader image path is malformed', failure.message);
      }
      if (image.trim().isEmpty || image.startsWith('//') || isAbsolute) {
        throw const ParseException('WhyToon reader image path is invalid');
      }
      result.add(MangaUrlPolicy.resolveImage(MangaSource.whyToon, _cdn, image).toString());
    }
    if (result.isEmpty) throw const ParseException('WhyToon reader has no page images');
    return result;
  }

  static List<String> _pathSegments(Uri uri) => uri.pathSegments.where((it) => it.isNotEmpty).toList();

  static String _flightText(String html) {
    const marker = 'self.__next_f.push(';
    final output = StringBuffer();
    var cursor = 0;
    var found = false;
    while (true) {
      final markerAt = html.indexOf(marker, cursor);
      if (markerAt < 0) break;
      final open = markerAt + marker.length;
      final end = _matchingCallEnd(html, open);
      final Object? values;
      try {
        values = jsonDecode(html.substring(open, end));
      } on FormatException catch (failure) {
        throw ParseException('WhyToon episode stream is malformed', failure.message);
      }
      if (values is! List) throw const ParseException('WhyToon episode stream is malformed');
      values.whereType<String>().forEach(output.writeln);
      found = true;
      cursor = end + 1;
    }
    if (!found) throw const ParseException('WhyToon episode stream was not found');
    return output.toString();
  }

  static int _matchingCallEnd(String value, int start) {
    var depth = 0;
    for (final (index, char) in _unquoted(value, start)) {
      if (char == 0x28) depth++;
      if (char == 0x29 && depth-- == 0) return index;
    }
    throw const ParseException('WhyToon episode stream call is incomplete');
  }

  /// Every JSON object embedded in [text], outermost first.
  static Iterable<Map<String, Object?>> _jsonObjects(String text) sync* {
    var index = 0;
    while (index < text.length) {
      if (text.codeUnitAt(index) == 0x7B) {
        final end = _matchingObjectEnd(text, index);
        if (end != null) {
          Object? parsed;
          try {
            parsed = jsonDecode(text.substring(index, end + 1));
          } on FormatException {
            parsed = null; // Flight rows mix JSON with other syntax.
          }
          if (parsed is Map<String, Object?>) {
            yield* _nestedObjects(parsed);
            index = end + 1;
            continue;
          }
        }
      }
      index++;
    }
  }

  static int? _matchingObjectEnd(String value, int start) {
    var depth = 0;
    for (final (index, char) in _unquoted(value, start + 1)) {
      if (char == 0x7B) depth++;
      if (char == 0x7D && depth-- == 0) return index;
    }
    return null;
  }

  static Iterable<Map<String, Object?>> _nestedObjects(Object? value) sync* {
    if (value is Map<String, Object?>) {
      yield value;
      for (final child in value.values) {
        yield* _nestedObjects(child);
      }
    } else if (value is List) {
      for (final item in value) {
        yield* _nestedObjects(item);
      }
    }
  }

  /// Code units outside double-quoted strings, with their positions.
  static Iterable<(int, int)> _unquoted(String text, int start) sync* {
    var quoted = false;
    var escaped = false;
    for (var index = start; index < text.length; index++) {
      final char = text.codeUnitAt(index);
      if (quoted) {
        if (escaped) {
          escaped = false;
        } else if (char == 0x5C) {
          escaped = true;
        } else if (char == 0x22) {
          quoted = false;
        }
      } else if (char == 0x22) {
        quoted = true;
      } else {
        yield (index, char);
      }
    }
  }
}
