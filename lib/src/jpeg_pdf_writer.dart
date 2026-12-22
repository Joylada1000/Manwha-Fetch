import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'failures.dart';

class JpegPdfPage {
  const JpegPdfPage(this.file, this.width, this.height, this.colorTransform, this.length);

  final File file;
  final int width;
  final int height;

  /// Null for grayscale.
  final int? colorTransform;
  final int length;
}

/// Writes bounded baseline and progressive JPEG pages as PDF DCT image streams without full-size rasterization.
abstract final class JpegPdfWriter {
  static const _soi = 0xD8, _eoi = 0xD9, _sos = 0xDA, _tem = 0x01, _sof0 = 0xC0, _sof2 = 0xC2;
  static const _app2 = 0xE2, _app14 = 0xEE;
  static const _unsupportedSof = {0xC1, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF};
  static const _maxPageEdge = 14400;
  static const _minPageEdge = 3.0;
  static const _maxXrefOffset = 9999999999;
  static const _copyBufferSize = 64 * 1024;

  /// Null when this JPEG cannot be embedded as-is and needs the raster fallback.
  static Future<JpegPdfPage?> inspect(File file, void Function() checkActive) async {
    if (!const {'.jpg', '.jpeg'}.contains(p.extension(file.path).toLowerCase())) return null;
    final length = await file.length();
    if (length < 4) return null;
    final input = await file.open();
    try {
      final soi = await input.read(2);
      if (soi.length < 2 || soi[0] != 0xFF || soi[1] != _soi) return null;
      int? width, height, components, adobeTransform;

      Future<Uint8List?> readSegment() async {
        final size = await input.read(2);
        if (size.length < 2) return null;
        final declared = size[0] << 8 | size[1];
        if (declared < 2) return null;
        final payload = await input.read(declared - 2);
        return payload.length == declared - 2 ? payload : null;
      }

      while (true) {
        checkActive();
        if (await input.readByte() != 0xFF) return null;
        var marker = await input.readByte();
        while (marker == 0xFF) {
          marker = await input.readByte();
        }
        if (marker < 0 || marker == 0x00 || marker == _soi || marker == _eoi) return null;
        if (marker == _sos) {
          final scan = await readSegment();
          if (scan == null || scan.length < 4 || components == null) return null;
          if (scan[0] < 1 || scan[0] > components) return null;
          final int? transform;
          if (components == 1) {
            if (adobeTransform != null && adobeTransform != 0) return null;
            transform = null;
          } else {
            transform = adobeTransform ?? 1;
            if (transform < 0 || transform > 1) return null;
          }
          if (await file.length() != length) return null;
          await input.setPosition(length - 2);
          final tail = await input.read(2);
          if (tail.length < 2 || tail[0] != 0xFF || tail[1] != _eoi) return null;
          return JpegPdfPage(file, width!, height!, transform, length);
        }
        if ((marker >= 0xD0 && marker <= 0xD7) || marker == _tem) continue;

        final segment = await readSegment();
        if (segment == null) return null;
        switch (marker) {
          case _sof0 || _sof2:
            if (components != null || segment.length < 9) return null;
            final precision = segment[0];
            height = segment[1] << 8 | segment[2];
            width = segment[3] << 8 | segment[4];
            components = segment[5];
            if (precision != 8 ||
                width <= 0 ||
                height <= 0 ||
                (components != 1 && components != 3) ||
                segment.length != 6 + components * 3) {
              return null;
            }
          case _ when _unsupportedSof.contains(marker):
            return null; // Unsupported JPEG modes use the raster fallback.
          case _app2 when _startsWith(segment, 'ICC_PROFILE\u0000'):
            return null;
          case _app14 when _startsWith(segment, 'Adobe'):
            if (segment.length < 12) return null;
            adobeTransform = segment[11];
        }
      }
    } finally {
      await input.close();
    }
  }

  static Future<void> write(List<JpegPdfPage> pages, IOSink output, void Function() checkActive) async {
    require(pages.isNotEmpty, 'PDF needs at least one page.');
    final objectCount = 2 + pages.length * 3;
    final offsets = List<int>.filled(objectCount + 1, 0);
    var count = 0;
    void write(List<int> bytes) {
      output.add(bytes);
      count += bytes.length;
    }

    void text(String value) => write(latin1.encode(value));
    void object(int id, String body) {
      offsets[id] = count;
      text('$id 0 obj\n$body\nendobj\n');
    }

    text('%PDF-1.4\n%\u00e2\u00e3\u00cf\u00d3\n');
    object(1, '<< /Type /Catalog /Pages 2 0 R >>');
    final kids = [for (var i = 0; i < pages.length; i++) '${3 + i * 3} 0 R'].join(' ');
    object(2, '<< /Type /Pages /Kids [$kids] /Count ${pages.length} >>');

    for (final (index, page) in pages.indexed) {
      checkActive();
      final pageId = 3 + index * 3;
      final contentId = pageId + 1;
      final imageId = pageId + 2;
      final scale = [1.0, _maxPageEdge / page.width, _maxPageEdge / page.height].reduce(min);
      final imageWidth = page.width * scale;
      final imageHeight = page.height * scale;
      final pageWidth = max(_minPageEdge, imageWidth);
      final pageHeight = max(_minPageEdge, imageHeight);
      object(
        pageId,
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${_number(pageWidth)} ${_number(pageHeight)}] '
        '/Resources << /XObject << /Im0 $imageId 0 R >> >> /Contents $contentId 0 R >>',
      );
      final content =
          'q\n${_number(imageWidth)} 0 0 ${_number(imageHeight)} '
          '${_number((pageWidth - imageWidth) / 2)} ${_number((pageHeight - imageHeight) / 2)} cm\n/Im0 Do\nQ\n';
      object(contentId, '<< /Length ${content.length} >>\nstream\n${content}endstream');

      offsets[imageId] = count;
      final colorSpace = page.colorTransform == null ? '/DeviceGray' : '/DeviceRGB';
      final parameters = page.colorTransform == null
          ? ''
          : '/DecodeParms << /ColorTransform ${page.colorTransform} >> ';
      text(
        '$imageId 0 obj\n<< /Type /XObject /Subtype /Image /Width ${page.width} /Height ${page.height} '
        '/ColorSpace $colorSpace /BitsPerComponent 8 /Filter /DCTDecode $parameters/Length ${page.length} >>\nstream\n',
      );
      var copied = 0;
      final input = await page.file.open();
      try {
        while (true) {
          checkActive();
          final chunk = await input.read(_copyBufferSize);
          if (chunk.isEmpty) break;
          copied += chunk.length;
          if (copied > page.length) throw const IoFailure('JPEG changed while packaging');
          write(chunk);
          await output.flush();
        }
      } finally {
        await input.close();
      }
      if (copied != page.length) throw const IoFailure('JPEG changed while packaging');
      text('\nendstream\nendobj\n');
    }

    final xref = count;
    text('xref\n0 ${objectCount + 1}\n0000000000 65535 f \n');
    for (var id = 1; id <= objectCount; id++) {
      checkActive();
      if (offsets[id] > _maxXrefOffset) throw const IoFailure('PDF exceeds classic xref offset limit');
      text('${offsets[id].toString().padLeft(10, '0')} 00000 n \n');
    }
    text('trailer\n<< /Size ${objectCount + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n');
    await output.flush();
  }

  /// PDF numbers have no exponent form.
  static String _number(double value) {
    final text = value.toString();
    if (!text.contains('e')) return text;
    return value.toStringAsFixed(20).replaceFirst(RegExp(r'\.?0+$'), '');
  }

  static bool _startsWith(Uint8List bytes, String prefix) =>
      bytes.length >= prefix.length && latin1.decode(bytes.sublist(0, prefix.length)) == prefix;
}
