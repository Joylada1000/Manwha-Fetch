import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'failures.dart';

final Uint32List _crcTable = Uint32List.fromList([
  for (var n = 0; n < 256; n++)
    () {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = c.isOdd ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      return c;
    }(),
]);

int crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc = _crcTable[(crc ^ byte) & 0xFF] ^ (crc >> 8);
  }
  return crc ^ 0xFFFFFFFF;
}

/// Minimal deflate ZIP writer for CBZ archives. No ZIP64: chapters stay far below 4 GiB.
class ZipWriter {
  ZipWriter(this._file);

  static const _utf8Names = 0x0800;
  static const _deflated = 8;
  static const _limit = 0xFFFFFFFF;

  final RandomAccessFile _file;
  final _directory = BytesBuilder();
  var _offset = 0;
  var _entries = 0;

  Future<void> add(String name, Uint8List bytes) async {
    final compressed = ZLibEncoder(raw: true).convert(bytes);
    if (_offset + compressed.length >= _limit || _entries >= 0xFFFF) throw const IoFailure('Archive is too large');
    final nameBytes = utf8.encode(name);
    final common = [
      ..._u16(20),
      ..._u16(_utf8Names),
      ..._u16(_deflated),
      ..._u32(0x00210000), // 1980-01-01 00:00
      ..._u32(crc32(bytes)),
      ..._u32(compressed.length),
      ..._u32(bytes.length),
      ..._u16(nameBytes.length),
      ..._u16(0),
    ];
    _directory
      ..add(_u32(0x02014B50))
      ..add(_u16(20))
      ..add(common)
      ..add(List.filled(10, 0)) // comment length, disk, attributes
      ..add(_u32(_offset))
      ..add(nameBytes);
    final header = [..._u32(0x04034B50), ...common, ...nameBytes];
    await _file.writeFrom(header);
    await _file.writeFrom(compressed);
    _offset += header.length + compressed.length;
    _entries++;
  }

  Future<void> finish() async {
    final directory = _directory.takeBytes();
    await _file.writeFrom(directory);
    await _file.writeFrom([
      ..._u32(0x06054B50),
      ..._u32(0),
      ..._u16(_entries),
      ..._u16(_entries),
      ..._u32(directory.length),
      ..._u32(_offset),
      ..._u16(0),
    ]);
  }

  static List<int> _u16(int value) => [value & 0xFF, value >> 8 & 0xFF];
  static List<int> _u32(int value) => [..._u16(value & 0xFFFF), ..._u16(value >> 16 & 0xFFFF)];
}
