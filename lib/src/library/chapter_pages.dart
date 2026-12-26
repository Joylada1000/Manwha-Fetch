import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../failures.dart';

const _images = {'.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp'};
const _keptChapters = 3;
const _pagesFile = 'pages.txt';
const _sizesFile = 'sizes.txt';
const _extractBufferSize = 64 * 1024;

const fallbackPageRatio = 0.7;
const PageMetadata fallbackPageMetadata = (ratio: fallbackPageRatio, sourceWidth: 0, sourceHeight: 0);

/// Width/height ratio and source dimensions of one page.
typedef PageMetadata = ({double ratio, int sourceWidth, int sourceHeight});
typedef PageDimensions = ({int width, int height});

/// Case-insensitive natural order, so `2.jpg` comes before `10.jpg`.
int comparePageNames(String a, String b) {
  final x = a.toLowerCase();
  final y = b.toLowerCase();
  var i = 0;
  var j = 0;
  while (i < x.length && j < y.length) {
    if (_isDigit(x.codeUnitAt(i)) && _isDigit(y.codeUnitAt(j))) {
      final xStart = i;
      final yStart = j;
      while (i < x.length && _isDigit(x.codeUnitAt(i))) {
        i++;
      }
      while (j < y.length && _isDigit(y.codeUnitAt(j))) {
        j++;
      }
      var xSignificant = xStart;
      while (xSignificant < i - 1 && x.codeUnitAt(xSignificant) == 0x30) {
        xSignificant++;
      }
      var ySignificant = yStart;
      while (ySignificant < j - 1 && y.codeUnitAt(ySignificant) == 0x30) {
        ySignificant++;
      }
      final xLength = i - xSignificant;
      final yLength = j - ySignificant;
      if (xLength != yLength) return xLength.compareTo(yLength);
      final digits = x.substring(xSignificant, i).compareTo(y.substring(ySignificant, j));
      if (digits != 0) return digits;
      final widths = (i - xStart).compareTo(j - yStart);
      if (widths != 0) return widths;
      continue;
    }
    final cx = x.codeUnitAt(i);
    final cy = y.codeUnitAt(j);
    if (cx != cy) return cx.compareTo(cy);
    i++;
    j++;
  }
  final remaining = (x.length - i).compareTo(y.length - j);
  if (remaining != 0) return remaining;
  return a.compareTo(b);
}

bool _isDigit(int codeUnit) => codeUnit >= 0x30 && codeUnit <= 0x39;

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
          ..sort((a, b) => comparePageNames(a.name, b.name));
    final pages = <String>[];
    for (final (index, entry) in entries.indexed) {
      final path = p.join(target, '${index.toString().padLeft(5, '0')}${p.extension(entry.name).toLowerCase()}');
      // Stream each entry straight to disk instead of holding every
      // decompressed page in the isolate until the whole archive is unpacked.
      final output = OutputFileStream(path, bufferSize: _extractBufferSize);
      var complete = false;
      try {
        entry.writeContent(output);
        complete = true;
      } finally {
        output.closeSync();
        if (!complete) {
          final partial = File(path);
          if (partial.existsSync()) partial.deleteSync();
        }
      }
      entry.clear();
      pages.add(path);
    }
    return pages;
  } finally {
    input.closeSync();
  }
}

/// Cache inspection and eviction run off the UI isolate.
List<String>? _readCachedPages(String directory) {
  final done = File(p.join(directory, _pagesFile));
  if (!done.existsSync()) return null;
  final pages = done.readAsLinesSync();
  if (pages.isEmpty || !pages.every((it) => File(it).existsSync())) return null;
  return pages;
}

void _prepareCacheDirectory(String cache, String directory) {
  final root = Directory(cache);
  if (root.existsSync()) {
    final old = root.listSync().whereType<Directory>().toList()
      ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
    for (final item in old.skip(_keptChapters - 1)) {
      item.deleteSync(recursive: true);
    }
  }
  final target = Directory(directory);
  if (target.existsSync()) target.deleteSync(recursive: true);
  target.createSync(recursive: true);
}

/// Reads persisted source dimensions for [count] cached pages. Missing or
/// invalid lines are null so only those pages are probed again.
List<PageDimensions?> readCachedPageSizes(String directory, int count) {
  if (count <= 0) return const [];
  final file = File(p.join(directory, _sizesFile));
  try {
    if (!file.existsSync()) return List<PageDimensions?>.filled(count, null);
    final lines = file.readAsLinesSync();
    return [for (var i = 0; i < count; i++) _parsePageDimensions(i < lines.length ? lines[i] : null)];
  } catch (_) {
    return List<PageDimensions?>.filled(count, null);
  }
}

PageDimensions? _parsePageDimensions(String? line) {
  if (line == null) return null;
  final parts = line.trim().split(RegExp(r'\s+'));
  if (parts.length != 2) return null;
  final width = int.tryParse(parts[0]);
  final height = int.tryParse(parts[1]);
  if (width == null || height == null || width <= 0 || height <= 0) return null;
  return (width: width, height: height);
}

/// Persists page dimensions beside the page files. Best effort: failure to
/// write metadata never stops the reader from opening.
Future<void> writeCachedPageSizes(String directory, List<PageDimensions?> dimensions) async {
  if (dimensions.isEmpty) return;
  final file = File(p.join(directory, _sizesFile));
  final temp = File('${file.path}.tmp');
  try {
    await temp.writeAsString(
      [for (final size in dimensions) size == null ? '0 0' : '${size.width} ${size.height}'].join('\n'),
      flush: true,
    );
    await temp.rename(file.path);
  } catch (_) {
    try {
      if (await temp.exists()) await temp.delete();
    } catch (_) {
      // Stale temporary metadata is harmless and cleaned up with the cache directory.
    }
  }
}

PageMetadata _metadataFromDimensions(PageDimensions size) =>
    size.width > 0 && size.height > 0
        ? (ratio: size.width / size.height, sourceWidth: size.width, sourceHeight: size.height)
        : fallbackPageMetadata;

/// Resolves page ratios and source dimensions, reusing in-memory entries and
/// the persisted `sizes.txt` in each cached chapter. Missing pages are probed
/// with one batched native call, and concurrent callers share an in-flight probe.
class PageMetadataCache {
  PageMetadataCache({required this.boundsAll, this.memoryLimit = 4000});

  final Future<List<PageDimensions>> Function(List<String> paths) boundsAll;
  final int memoryLimit;

  final _memory = <String, PageMetadata>{};
  final _pending = <String, Future<PageMetadata>>{};

  Future<List<PageMetadata>> resolve(List<String> paths) async {
    if (paths.isEmpty) return const [];
    final directory = _sharedDirectory(paths);
    final disk = directory == null ? null : readCachedPageSizes(directory, paths.length);
    final results = List<PageMetadata?>.filled(paths.length, null);
    final waiting = <int, Future<PageMetadata>>{};
    final probePaths = <String>[];
    final probeIndexes = <int>[];
    final probeCompleters = <Completer<PageMetadata>>[];
    var probed = false;

    for (var index = 0; index < paths.length; index++) {
      final path = paths[index];
      final cached = _memory.remove(path);
      if (cached != null) {
        _memory[path] = cached;
        results[index] = cached;
        continue;
      }
      final pending = _pending[path];
      if (pending != null) {
        waiting[index] = pending;
        continue;
      }
      final dimensions = disk != null ? disk[index] : null;
      if (dimensions != null) {
        final meta = _metadataFromDimensions(dimensions);
        _remember(path, meta);
        results[index] = meta;
        continue;
      }
      final completer = Completer<PageMetadata>();
      _pending[path] = completer.future;
      probePaths.add(path);
      probeIndexes.add(index);
      probeCompleters.add(completer);
    }

    if (probePaths.isNotEmpty) {
      probed = true;
      late List<PageDimensions> dimensions;
      try {
        final probedDimensions = await boundsAll(probePaths);
        dimensions = [
          for (var i = 0; i < probePaths.length; i++)
            i < probedDimensions.length ? probedDimensions[i] : (width: 0, height: 0),
        ];
      } catch (_) {
        dimensions = List.filled(probePaths.length, (width: 0, height: 0));
      }
      for (var i = 0; i < probePaths.length; i++) {
        final meta = _metadataFromDimensions(dimensions[i]);
        _remember(probePaths[i], meta);
        results[probeIndexes[i]] = meta;
        probeCompleters[i].complete(meta);
      }
      for (final path in probePaths) {
        _pending.remove(path);
      }
    }

    for (final entry in waiting.entries) {
      final meta = await entry.value;
      _remember(paths[entry.key], meta);
      results[entry.key] = meta;
    }

    final resolved = [for (final meta in results) meta ?? fallbackPageMetadata];
    if (probed && directory != null) {
      await writeCachedPageSizes(directory, [
        for (final meta in resolved)
          meta.sourceWidth > 0 && meta.sourceHeight > 0
              ? (width: meta.sourceWidth, height: meta.sourceHeight)
              : null,
      ]);
    }
    return resolved;
  }

  void _remember(String path, PageMetadata meta) {
    if (memoryLimit <= 0) return;
    _memory.remove(path);
    _memory[path] = meta;
    while (_memory.length > memoryLimit) {
      _memory.remove(_memory.keys.first);
    }
  }

  static String? _sharedDirectory(List<String> paths) {
    final directory = p.dirname(paths.first);
    for (final path in paths) {
      if (p.dirname(path) != directory) return null;
    }
    return directory;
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

  final _opening = <String, Future<List<String>>>{};

  /// Prepared pages shared by a background warm-up and the reader opening the
  /// same chapter at the same time.
  Future<List<String>> open(String uri, String name) {
    final directory = p.join(cache.path, sha1.convert('$uri\n$name'.codeUnits).toString());
    final existing = _opening[directory];
    if (existing != null) return existing;
    final future = _open(uri, name, directory);
    _opening[directory] = future;
    return future.whenComplete(() {
      if (identical(_opening[directory], future)) _opening.remove(directory);
    });
  }

  Future<List<String>> _open(String uri, String name, String directory) async {
    final cachePath = cache.path;
    final cached = await Isolate.run(() => _readCachedPages(directory));
    if (cached != null) return cached;
    await Isolate.run(() => _prepareCacheDirectory(cachePath, directory));
    final package = p.join(directory, 'chapter${p.extension(name).toLowerCase()}');
    await copyDocument(uri, package);
    final pages = package.endsWith('.pdf')
        ? await renderPdf(package, directory)
        : await Isolate.run(() => extractCbz(package, directory));
    if (pages.isEmpty) throw const IoFailure('This chapter has no readable pages.');
    await File(package).delete();
    final done = File(p.join(directory, _pagesFile));
    final temp = File('${done.path}.tmp');
    await temp.writeAsString(pages.join('\n'), flush: true);
    await temp.rename(done.path);
    return pages;
  }

  Future<void> clear() async {
    if (await cache.exists()) await cache.delete(recursive: true);
  }
}
