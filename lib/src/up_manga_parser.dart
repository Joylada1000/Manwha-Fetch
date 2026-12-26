import 'dart:convert';

import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;

import 'chapter.dart';
import 'chapter_file_names.dart';
import 'chapter_number.dart';
import 'failures.dart';
import 'manga_source.dart';

/// Parses only the site's chapter list and reader payload. URLs pass through the shared policy.
class UpMangaParser {
  const UpMangaParser();

  static const _sources = {MangaSource.upManga, MangaSource.goManga, MangaSource.godDoujin};
  static final _siteTitleSuffix = RegExp(
    r'\s*(?:\||[-–—])\s*(?:up[- ]?manga|go[- ]?mangax?|god[- ]?doujin)(?:\.com)?\s*$',
    caseSensitive: false,
  );

  List<MangaChapter> parseStory(String html, String storyUrl) {
    final source = MangaUrlPolicy.sourceForStory(storyUrl);
    require(_sources.contains(source), 'Madara story parser does not support this source.');
    final base = MangaUrlPolicy.validateDocument(source, storyUrl);
    final document = html_parser.parse(html);
    final storyName = _storyName(document, base);
    final chapters = <(int, MangaChapter)>[];
    for (final (index, row) in document.querySelectorAll('#chapterlist li').indexed) {
      final anchor = row.querySelector('a[href]');
      final href = anchor?.attributes['href']?.trim() ?? '';
      // Rows with {{placeholders}} are client-side templates, not chapters.
      if (anchor == null || href.isEmpty || href.contains('{{') || href.contains('}}')) continue;
      final anchorText = visibleText(anchor);
      chapters.add((
        index,
        MangaChapter(
          title: anchorText.isEmpty ? visibleText(row) : anchorText,
          url: MangaUrlPolicy.resolveDocument(source, base, href).toString(),
          number: ChapterNumber.tryParse(row.attributes['data-num']?.trim()),
          storyName: storyName,
        ),
      ));
    }
    if (chapters.isEmpty) throw const ParseException('No chapters found in #chapterlist');
    chapters.sort((left, right) {
      final a = left.$2.number;
      final b = right.$2.number;
      final byNumber = switch ((a, b)) {
        (final a?, final b?) => a.compareTo(b),
        (_?, null) => -1,
        (null, _?) => 1,
        _ => 0,
      };
      return byNumber != 0 ? byNumber : left.$1.compareTo(right.$1);
    });
    return [for (final (_, chapter) in chapters) chapter];
  }

  List<String> parseImages(String html, String chapterUrl) {
    final source = MangaUrlPolicy.sourceForStory(chapterUrl);
    require(_sources.contains(source), 'Madara reader parser does not support this source.');
    final base = MangaUrlPolicy.validateDocument(source, chapterUrl);
    final scripts = html_parser.parse(html).querySelectorAll('script').map((it) => it.text).join('\n');
    final payload = _findReaderObject(scripts);
    if (payload == null) throw const ParseException('Reader payload ts_reader.run was not found');
    final Object? reader;
    try {
      reader = jsonDecode(payload);
    } on FormatException catch (failure) {
      throw ParseException('Reader payload is malformed JSON', failure.message);
    }
    final sources = reader is Map ? reader['sources'] : null;
    if (sources is! List) throw const ParseException('Reader payload has no sources');
    final images = <String>[];
    for (final readerSource in sources) {
      if (readerSource is! Map) throw const ParseException('Reader source entry is malformed');
      final sourceImages = readerSource['images'];
      if (sourceImages is! List) throw const ParseException('Reader source image list is malformed');
      for (final entry in sourceImages) {
        if (entry is! String) throw const ParseException('Reader image entry is malformed');
        final image = entry.trim();
        if (image.isEmpty) throw const ParseException('Reader image URL is blank');
        images.add(MangaUrlPolicy.resolveImage(source, base, image).toString());
      }
    }
    if (images.isEmpty) throw const ParseException('Reader payload has no image URLs');
    return images;
  }

  String? _findReaderObject(String script) {
    const marker = 'ts_reader.run';
    final markerAt = script.indexOf(marker);
    if (markerAt < 0) return null;
    int skipSpace(int at) {
      while (at < script.length && script[at].trim().isEmpty) {
        at++;
      }
      return at;
    }

    var open = skipSpace(markerAt + marker.length);
    if (open == script.length || script[open] != '(') {
      throw const ParseException('Reader payload call is malformed');
    }
    open = skipSpace(open + 1);
    if (open == script.length || script[open] != '{') {
      throw const ParseException('Reader payload object is missing');
    }
    var depth = 0;
    var quoted = false;
    var escaped = false;
    for (var i = open; i < script.length; i++) {
      final char = script[i];
      if (quoted) {
        if (escaped) {
          escaped = false;
        } else if (char == r'\') {
          escaped = true;
        } else if (char == '"') {
          quoted = false;
        }
      } else if (char == '"') {
        quoted = true;
      } else if (char == '{') {
        depth++;
      } else if (char == '}' && --depth == 0) {
        final close = skipSpace(i + 1);
        if (close == script.length || script[close] != ')') {
          throw const ParseException('Reader payload call is missing its closing parenthesis');
        }
        return script.substring(open, i + 1);
      }
    }
    throw const ParseException('Reader payload has unbalanced braces');
  }

  String _storyName(Document document, Uri storyUrl) {
    String? textOf(String selector) {
      final element = document.querySelector(selector);
      return element == null ? null : visibleText(element);
    }

    final candidates = [
      textOf('h1.entry-title'),
      document.querySelector('meta[property="og:title"]')?.attributes['content'],
      textOf('h1'),
      textOf('title'),
    ];
    for (final candidate in candidates) {
      final text = candidate?.trim() ?? '';
      if (text.isEmpty) continue;
      final title = text.replaceFirst(_siteTitleSuffix, '').trim();
      if (title.isNotEmpty) return title;
      break;
    }
    return ChapterFileNames.storyNameFromUrl(storyUrl.toString());
  }
}

const _blockTags = {
  'address', 'article', 'aside', 'blockquote', 'br', 'dd', 'div', 'dl', 'dt', 'figcaption', 'figure',
  'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header', 'hr', 'li', 'main', 'nav', 'ol', 'p',
  'pre', 'section', 'table', 'tbody', 'td', 'tfoot', 'th', 'thead', 'tr', 'ul', //
};
final _htmlWhitespace = RegExp(r'\s+');

/// Text with collapsed whitespace, keeping a space where a block element separates words.
String visibleText(Element root) {
  final buffer = StringBuffer();
  void visit(Node node) {
    if (node is Text) {
      buffer.write(node.data);
    } else if (node is Element) {
      if (node.localName == 'script' || node.localName == 'style') return;
      final isBlock = _blockTags.contains(node.localName);
      if (isBlock) buffer.write(' ');
      node.nodes.forEach(visit);
      if (isBlock) buffer.write(' ');
    }
  }

  root.nodes.forEach(visit);
  return buffer.toString().replaceAll(_htmlWhitespace, ' ').trim();
}
