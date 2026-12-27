import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Decodes a picked cover and re-encodes it as a real JPEG for `cover.jpg`.
/// Returns null when the bytes are not a readable image.
Uint8List? encodeCoverJpeg(Uint8List bytes) {
  try {
    final decoded = img.decodeImage(bytes);
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) return null;
    final upright = img.bakeOrientation(decoded);
    final rgb = upright.convert(format: img.Format.uint8, numChannels: 3);
    return img.encodeJpg(rgb, quality: 90);
  } catch (_) {
    return null;
  }
}
