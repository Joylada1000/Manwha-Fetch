import 'dart:io';

/// How downloaded CBZ chapters are stored after packaging.
enum CompressionMode {
  original('Original', 'original'),
  webp('WebP', 'webp');

  const CompressionMode(this.label, this.wireName);

  final String label;

  /// Name stored in the library file and batch manifests.
  final String wireName;

  static CompressionMode? tryParse(String value) {
    for (final mode in values) {
      if (mode.wireName == value) return mode;
    }
    return null;
  }
}

/// reCBZ2's lossy WebP defaults: quality 80, original dimensions, no grayscale.
const webpCompressionQuality = 80;

/// Written to archives compressed by the WebP mode, matching reCBZ2's default.
const recbzArchiveComment = 'repacked with reCBZ';

typedef WebPDimensions = ({int width, int height});

/// Platform WebP encoder, replaceable in tests.
abstract interface class WebPImageEncoder {
  /// Encodes [input] as lossy WebP at [output], preserving its dimensions.
  ///
  /// Implementations must write a complete file or throw.
  Future<WebPDimensions> encodeWebp(File input, File output, {int quality = webpCompressionQuality});
}
