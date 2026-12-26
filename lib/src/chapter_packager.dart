import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import 'batch_cancellation.dart';
import 'chapter.dart';
import 'compression.dart';
import 'failures.dart';
import 'jpeg_pdf_writer.dart';
import 'random_id.dart';
import 'zip_writer.dart';

typedef ImageBounds = ({int width, int height});

abstract interface class DecodedPage {
  int get width;
  int get height;
  Future<void> recycle();
}

abstract interface class PdfSink {
  Future<void> addPage(DecodedPage page);

  /// Writes and syncs the document.
  Future<void> finish();
  Future<void> close();
}

/// Platform image decoding and raster PDF rendering, replaceable in tests.
abstract interface class ChapterPackagerBackend {
  Future<ImageBounds> bounds(File file);
  Future<DecodedPage?> decode(File file, int sampleSize);
  Future<PdfSink> createPdf(File output);
}

class ChapterPackager {
  const ChapterPackager(this._backend, {this._webpEncoder, this._beforeRename});

  static const _maxWidth = 2048;
  static const _maxHeight = 8192;
  static const _maxPixels = 8388608;
  static const _maxSampleSize = 1 << 30;
  static const _jpegValidationSampleSize = 4;
  static const _imageExtensions = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp'};

  final ChapterPackagerBackend _backend;
  final WebPImageEncoder? _webpEncoder;
  final void Function()? _beforeRename;

  /// Writes [pages] to [output] atomically; no partial package is ever left behind.
  Future<File> packageChapter(
    List<File> pages,
    ChapterOutputFormat format,
    File output, {
    BatchCancellation? cancellation,
    List<String> mangaDexCredits = const [],
    CompressionMode compression = CompressionMode.original,
  }) async {
    if (pages.isEmpty) throw const PermanentBatchFailure('Chapter has no pages.');
    for (final page in pages) {
      if (!await page.exists()) throw const PermanentBatchFailure('A chapter page is missing.');
    }
    final parent = output.absolute.parent;
    await parent.create(recursive: true);
    if (await output.exists()) throw const IoFailure('Chapter output already exists');
    final temp = File(p.join(parent.path, '.${p.basename(output.path)}.${randomUuid()}.part'));
    void checkActive() => cancellation?.throwIfCancelled('Chapter packaging cancelled');
    try {
      if (format == ChapterOutputFormat.cbz) {
        // In WebP mode the original page files stay intact until a converted,
        // validated archive is ready. Any conversion failure falls back to the
        // complete original CBZ instead of publishing a partial archive.
        final compressed =
            compression == CompressionMode.webp && await _compressCbz(pages, temp, checkActive, mangaDexCredits);
        if (!compressed) await _writeCbz(pages, temp, checkActive, mangaDexCredits);
      } else {
        await _writePdf(pages, temp, checkActive);
        checkActive();
      }
      if (await output.exists()) throw const IoFailure('Chapter output already exists');
      _beforeRename?.call();
      checkActive();
      await temp.rename(output.path);
      return output;
    } catch (_) {
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
  }

  Future<void> _writeCbz(List<File> pages, File output, void Function() checkActive, List<String> credits) async {
    final file = await output.open(mode: FileMode.write);
    try {
      final zip = ZipWriter(file);
      for (final (index, page) in pages.indexed) {
        checkActive();
        await (await _decodeWithinBudget(page, checkActive)).recycle();
        final extension = p.extension(page.path).replaceFirst('.', '').toLowerCase();
        if (!_imageExtensions.contains(extension)) {
          throw const PermanentBatchFailure('Page has an unsupported image filename extension');
        }
        checkActive();
        await zip.add('${(index + 1).toString().padLeft(5, '0')}.$extension', await page.readAsBytes());
      }
      if (credits.isNotEmpty) await _addCredits(zip, credits, checkActive);
      await zip.finish();
      await file.flush();
    } finally {
      await file.close();
    }
  }

  Future<void> _addCredits(ZipWriter zip, List<String> credits, void Function() checkActive) async {
    checkActive();
    final note = 'Scanlation group credit: ${credits.toSet().join(', ')}. Source: MangaDex.';
    await zip.add(
      'ComicInfo.xml',
      utf8.encode(
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<ComicInfo><Notes>${const HtmlEscape(_xml).convert(note)}</Notes>'
        '<Web>https://mangadex.org</Web></ComicInfo>',
      ),
    );
  }

  static const _xml = HtmlEscapeMode(escapeLtGt: true, escapeQuot: true, escapeApos: true);

  /// Writes a validated WebP CBZ to [archive], returning `false` on a
  /// compression failure so packaging can write the original CBZ instead.
  /// Cancellation always aborts packaging.
  Future<bool> _compressCbz(List<File> pages, File archive, void Function() checkActive, List<String> credits) async {
    final compressed = File(p.join(archive.parent.path, '.${p.basename(archive.path)}.${randomUuid()}.webp.part'));
    try {
      final encoder = _webpEncoder;
      if (encoder == null) throw const IoFailure('WebP compression is unavailable.');
      await _writeWebpCbz(pages, credits, compressed, checkActive, encoder);
      final expectedNames = [
        for (var i = 0; i < pages.length; i++) '${(i + 1).toString().padLeft(5, '0')}.webp',
        if (credits.isNotEmpty) 'ComicInfo.xml',
      ];
      final path = compressed.path;
      final problem = await Isolate.run(() => _validateCbzArchive(path, expectedNames));
      if (problem != null) throw IoFailure(problem);
      checkActive();
      await compressed.rename(archive.path);
      return true;
    } on BatchCancelledException {
      rethrow;
    } catch (_) {
      checkActive();
      return false;
    } finally {
      if (await compressed.exists()) {
        try {
          await compressed.delete();
        } catch (_) {
          // Best-effort cleanup of the unaccepted compressed copy.
        }
      }
    }
  }

  Future<void> _writeWebpCbz(
    List<File> pages,
    List<String> credits,
    File output,
    void Function() checkActive,
    WebPImageEncoder encoder,
  ) async {
    final tempDir = Directory(p.join(output.parent.path, '.webp-pages-${randomUuid()}'));
    final file = await output.open(mode: FileMode.write);
    var closed = false;
    try {
      await tempDir.create(recursive: true);
      // Stored entries match reCBZ2's `compress_zip = false` default.
      final zip = ZipWriter(file, comment: recbzArchiveComment, compress: false);
      for (final (index, page) in pages.indexed) {
        checkActive();
        final extension = p.extension(page.path).replaceFirst('.', '').toLowerCase();
        if (!_imageExtensions.contains(extension)) {
          throw const PermanentBatchFailure('Page has an unsupported image filename extension');
        }
        final bounds = await _backend.bounds(page);
        if (bounds.width <= 0 || bounds.height <= 0) {
          throw const PermanentBatchFailure('Page image has invalid dimensions');
        }
        // Validate the source within the same decode budget as an original CBZ.
        final source = await _decodeWithinBudget(page, checkActive, expected: bounds, knownBounds: bounds);
        await source.recycle();
        checkActive();
        final encodedFile = File(p.join(tempDir.path, '$index.webp'));
        final dimensions = await encoder.encodeWebp(page, encodedFile, quality: webpCompressionQuality);
        checkActive();
        if (dimensions.width != bounds.width || dimensions.height != bounds.height) {
          throw const IoFailure('WebP conversion changed the page dimensions.');
        }
        if (!await encodedFile.exists() || await encodedFile.length() == 0) {
          throw const IoFailure('WebP encoder did not write a page.');
        }
        final encoded = await _decodeWithinBudget(
          encodedFile,
          checkActive,
          expected: (width: dimensions.width, height: dimensions.height),
        );
        await encoded.recycle();
        final bytes = await encodedFile.readAsBytes();
        await encodedFile.delete();
        if (!_isWebp(bytes)) throw const IoFailure('Encoded WebP page could not be validated.');
        checkActive();
        await zip.add('${(index + 1).toString().padLeft(5, '0')}.webp', bytes);
      }
      if (credits.isNotEmpty) await _addCredits(zip, credits, checkActive);
      await zip.finish();
      await file.flush();
      await file.close();
      closed = true;
    } finally {
      if (!closed) {
        try {
          await file.close();
        } catch (_) {
          // Keep the original failure.
        }
      }
      if (await tempDir.exists()) {
        try {
          await tempDir.delete(recursive: true);
        } catch (_) {
          // Temporary page files are best-effort cleanup.
        }
      }
    }
  }

  static bool _isWebp(List<int> bytes) =>
      bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50;

  /// Runs in a worker isolate so validating a chapter never stalls the UI.
  static String? _validateCbzArchive(String path, List<String> expectedNames) {
    InputFileStream? input;
    try {
      input = InputFileStream(path);
      final decoded = ZipDecoder().decodeStream(input, verify: true);
      if (!_hasArchiveComment(path, recbzArchiveComment)) {
        return 'Compressed chapter archive comment is invalid.';
      }
      final files = decoded.files;
      if (files.length != expectedNames.length) {
        return 'Compressed chapter archive could not be validated.';
      }
      for (var i = 0; i < files.length; i++) {
        final entry = files[i];
        if (!entry.isFile || entry.name != expectedNames[i]) {
          return 'Compressed chapter archive order is invalid.';
        }
        final bytes = entry.readBytes();
        if (bytes == null || bytes.isEmpty || (entry.name.endsWith('.webp') && !_isWebp(bytes))) {
          return 'Compressed chapter archive contains an invalid page.';
        }
        entry.clear();
      }
      return null;
    } catch (_) {
      return 'Compressed chapter archive could not be validated.';
    } finally {
      input?.closeSync();
    }
  }

  /// The archive package's decoder does not expose the ZIP comment, so check EOCD directly.
  static bool _hasArchiveComment(String path, String comment) {
    final file = File(path).openSync();
    try {
      final commentBytes = utf8.encode(comment);
      final length = file.lengthSync();
      final tailSize = 22 + commentBytes.length;
      if (length < tailSize) return false;
      file.setPositionSync(length - tailSize);
      final tail = file.readSync(tailSize);
      if (tail.length != tailSize || tail[0] != 0x50 || tail[1] != 0x4B || tail[2] != 0x05 || tail[3] != 0x06) {
        return false;
      }
      if ((tail[20] | tail[21] << 8) != commentBytes.length) return false;
      for (var i = 0; i < commentBytes.length; i++) {
        if (tail[22 + i] != commentBytes[i]) return false;
      }
      return true;
    } finally {
      file.closeSync();
    }
  }

  Future<void> _writePdf(List<File> pages, File output, void Function() checkActive) async {
    final jpegPages = <JpegPdfPage>[];
    for (final page in pages) {
      final jpeg = await JpegPdfWriter.inspect(page, checkActive);
      if (jpeg == null) break;
      jpegPages.add(jpeg);
    }
    if (jpegPages.length != pages.length) return _writeRasterPdf(pages, output, checkActive);

    for (final jpeg in jpegPages) {
      final page = await _decodeWithinBudget(
        jpeg.file,
        checkActive,
        minimumSampleSize: _jpegValidationSampleSize,
        expected: (width: jpeg.width, height: jpeg.height),
      );
      await page.recycle();
    }
    final sink = output.openWrite();
    try {
      await JpegPdfWriter.write(jpegPages, sink, checkActive);
    } finally {
      await sink.close();
    }
    final file = await output.open(mode: FileMode.append);
    try {
      await file.flush();
    } finally {
      await file.close();
    }
  }

  Future<void> _writeRasterPdf(List<File> pages, File output, void Function() checkActive) async {
    final pdf = await _backend.createPdf(output);
    try {
      for (final file in pages) {
        checkActive();
        final page = await _decodeWithinBudget(file, checkActive);
        try {
          checkActive();
          await pdf.addPage(page);
        } finally {
          await page.recycle();
        }
      }
      await pdf.finish();
    } finally {
      await pdf.close();
    }
  }

  Future<DecodedPage> _decodeWithinBudget(
    File file,
    void Function() checkActive, {
    int minimumSampleSize = 1,
    ImageBounds? expected,
    ImageBounds? knownBounds,
  }) async {
    checkActive();
    final bounds = knownBounds ?? await _backend.bounds(file);
    if (bounds.width <= 0 || bounds.height <= 0) {
      throw const PermanentBatchFailure('Page image has invalid dimensions');
    }
    if (expected != null && bounds != expected) {
      throw const PermanentBatchFailure('Page dimensions changed while packaging');
    }
    var sample = 1;
    while (!_fitsBudget((bounds.width + sample - 1) ~/ sample, (bounds.height + sample - 1) ~/ sample)) {
      if (sample >= _maxSampleSize) throw const PermanentBatchFailure('Page image exceeds the decode budget');
      sample *= 2;
    }
    if (sample < minimumSampleSize) sample = minimumSampleSize;
    while (true) {
      checkActive();
      final page = await _backend.decode(file, sample);
      if (page == null) throw const PermanentBatchFailure('Page image is corrupt or unsupported');
      if (_fitsBudget(page.width, page.height)) return page;
      await page.recycle();
      if (sample >= _maxSampleSize) throw const PermanentBatchFailure('Page image exceeds the decode budget');
      sample *= 2;
    }
  }

  static bool _fitsBudget(int width, int height) =>
      width > 0 && height > 0 && width <= _maxWidth && height <= _maxHeight && width * height <= _maxPixels;
}
