import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../failures.dart';

const _images = {'.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp'};
const _keptChapters = 3;

/// Unpacks [archive] into [target] and returns its pages in order. Entry names never become paths.
List<String> extractCbz(String archive, String target) {
  final input = InputFileStream(archive);
  try {
    final entries =
        ZipDecoder()
            .decodeStream(input)
            .files
            .where((it) => it.isFile && _images.contains(p.extension(it.name).toLowerCase()))
            .toList()
          ..sort((a, b) => a.name.compareTo(b.name));
    return [
      for (final (index, entry) in entries.indexed)
        (File(
          p.join(target, '${index.toString().padLeft(5, '0')}${p.extension(entry.name).toLowerCase()}'),
        )..writeAsBytesSync(entry.content as List<int>)).path,
    ];
  } finally {
    input.closeSync();
  }
}

/// Turns a downloaded chapter into page images in the cache.
class ChapterPages {
  ChapterPages(this.cache, {required this.copyDocument, required this.renderPdf});

  final Directory cache;

  /// Copies a folder document to a private file.
  final Future<void> Function(String uri, String path) copyDocument;

  /// Renders a PDF's pages as images inside a directory.
  final Future<List<String>> Function(String path, String target) renderPdf;

  Future<List<String>> open(String uri, String name) async {
    final directory = Directory(p.join(cache.path, sha1.convert('$uri\n$name'.codeUnits).toString()));
    final done = File(p.join(directory.path, 'pages.txt'));
    if (done.existsSync()) {
      final pages = done.readAsLinesSync();
      if (pages.every((it) => File(it).existsSync())) return pages;
    }
    _trim();
    if (directory.existsSync()) directory.deleteSync(recursive: true);
    directory.createSync(recursive: true);
    final package = p.join(directory.path, 'chapter${p.extension(name).toLowerCase()}');
    await copyDocument(uri, package);
    final target = directory.path;
    final pages = package.endsWith('.pdf')
        ? await renderPdf(package, target)
        : await Isolate.run(() => extractCbz(package, target));
    if (pages.isEmpty) throw const IoFailure('This chapter has no readable pages.');
    File(package).deleteSync();
    done.writeAsStringSync(pages.join('\n'));
    return pages;
  }

  void clear() {
    if (cache.existsSync()) cache.deleteSync(recursive: true);
  }

  /// Keeps the cache to the most recently unpacked chapters.
  void _trim() {
    if (!cache.existsSync()) return;
    final old = cache.listSync().whereType<Directory>().toList()
      ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
    for (final directory in old.skip(_keptChapters - 1)) {
      directory.deleteSync(recursive: true);
    }
  }
}
