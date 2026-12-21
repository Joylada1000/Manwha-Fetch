import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'batch_cancellation.dart';
import 'chapter.dart';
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
  const ChapterPackager(this._backend, {this._beforeRename});

  static const _maxWidth = 2048;
  static const _maxHeight = 8192;
  static const _maxPixels = 8388608;
  static const _maxSampleSize = 1 << 30;
  static const _jpegValidationSampleSize = 4;
  static const _imageExtensions = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp'};

  final ChapterPackagerBackend _backend;
  final void Function()? _beforeRename;

  /// Writes [pages] to [output] atomically; no partial package is ever left behind.
  Future<File> packageChapter(
    List<File> pages,
    ChapterOutputFormat format,
    File output, {
    BatchCancellation? cancellation,
    List<String> mangaDexCredits = const [],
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
        await _writeCbz(pages, temp, checkActive, mangaDexCredits);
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
      if (credits.isNotEmpty) {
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
      await zip.finish();
      await file.flush();
    } finally {
      await file.close();
    }
  }

  static const _xml = HtmlEscapeMode(escapeLtGt: true, escapeQuot: true, escapeApos: true);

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
  }) async {
    checkActive();
    final bounds = await _backend.bounds(file);
    if (bounds.width <= 0 || bounds.height <= 0) {
      throw const PermanentBatchFailure('Page image has invalid dimensions');
    }
    if (expected != null && bounds != expected) {
      throw const PermanentBatchFailure('JPEG dimensions changed while packaging');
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
