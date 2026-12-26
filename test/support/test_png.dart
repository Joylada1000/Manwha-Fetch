import 'dart:io';
import 'dart:typed_data';

/// Builds a tiny real PNG so tests can exercise actual image decoding.
Uint8List makeTestPng(int width, int height) {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    table[n] = c;
  }
  int crc32(List<int> bytes) {
    var c = 0xFFFFFFFF;
    for (final b in bytes) {
      c = table[(c ^ b) & 0xFF] ^ (c >> 8);
    }
    return c ^ 0xFFFFFFFF;
  }

  final out = BytesBuilder();
  out.add([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  void chunk(String type, List<int> data) {
    final typeBytes = type.codeUnits;
    out.add((ByteData(4)..setUint32(0, data.length)).buffer.asUint8List());
    out.add(typeBytes);
    out.add(data);
    out.add((ByteData(4)..setUint32(0, crc32([...typeBytes, ...data]))).buffer.asUint8List());
  }

  final ihdr = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8)
    ..setUint8(9, 6)
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);
  chunk('IHDR', ihdr.buffer.asUint8List());
  final scanlines = BytesBuilder();
  for (var y = 0; y < height; y++) {
    scanlines.add([0]);
    for (var x = 0; x < width; x++) {
      scanlines.add([200, 30, 30, 255]);
    }
  }
  chunk('IDAT', zlib.encode(scanlines.takeBytes()));
  chunk('IEND', []);
  return out.takeBytes();
}
