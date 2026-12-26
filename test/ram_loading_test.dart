import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/ui/ram_pages.dart';
import 'package:panelist/src/ui/reader_images.dart';
import 'package:path/path.dart' as p;

import 'support/test_png.dart';

void main() {
  const cell = (width: 16, height: 16);
  const cost = 16 * 16 * 4;

  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist-window'));
  tearDown(() => temp.deleteSync(recursive: true));

  List<String> writePages(int count, {int corrupt = -1}) => [
    for (var index = 0; index < count; index++)
      () {
        final file = File(p.join(temp.path, '$index.png'));
        file.writeAsBytesSync(index == corrupt ? [1, 2, 3] : makeTestPng(16, 16));
        return file.path;
      }(),
  ];
  int pageOf(String path) => int.parse(p.basenameWithoutExtension(path));

  test('decodes around the current page and frees images on dispose', () async {
    final paths = writePages(10);
    final calls = <int>[];
    final decoder = PageWindowDecoder(
      paths: paths,
      sizes: List.filled(10, cell),
      maxBytes: cost * 100,
      workers: 1,
      decode: (path, width, height) {
        calls.add(pageOf(path));
        return decodePageAtSize(path, width, height);
      },
    );
    addTearDown(decoder.dispose);
    decoder.start(4, forward: true);
    await decoder.waitForPage(4);
    expect(decoder.isDecoded(4), isTrue);
    for (var index = 0; index < 10; index++) {
      await decoder.waitForPage(index);
    }
    expect(calls, [4, 5, 6, 7, 8, 3]);
    expect([for (var i = 0; i < 10; i++) if (decoder.isDecoded(i)) i], [3, 4, 5, 6, 7, 8]);
    expect(decoder.bytes, cost * 6);
    decoder.dispose();
    expect(decoder.imageCount, 0);
    expect(decoder.bytes, 0);
  });

  test('evicts the page farthest from the current one and does not retry it until moving', () async {
    final paths = writePages(6);
    final calls = <int>[];
    final decoder = PageWindowDecoder(
      paths: paths,
      sizes: List.filled(6, cell),
      maxBytes: cost * 3,
      workers: 1,
      decode: (path, width, height) {
        calls.add(pageOf(path));
        return decodePageAtSize(path, width, height);
      },
    );
    addTearDown(decoder.dispose);
    decoder.start(0);
    for (var i = 0; i < 6; i++) {
      await decoder.waitForPage(i);
    }
    // Current page 0 stays; newly decoded pages beyond the budget are evicted.
    expect(decoder.isDecoded(0), isTrue);
    expect(decoder.isDecoded(1), isTrue);
    expect(decoder.isDecoded(2), isTrue);
    expect(decoder.isDecoded(4), isFalse);
    expect(decoder.imageCount, 3);
    expect(decoder.bytes, cost * 3);
    expect(calls, [0, 1, 2, 3, 4]);

    // Evicted pages are skipped, not decoded again for the same position.
    final before = calls.length;
    decoder.moveTo(0, forward: true);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(calls.length, before);

    // Moving forward re-prioritizes the window and decodes page 4.
    decoder.moveTo(4, forward: true);
    await decoder.waitForPage(4);
    expect(decoder.isDecoded(4), isTrue);
    expect(decoder.imageCount, lessThanOrEqualTo(3));
    expect(decoder.bytes, lessThanOrEqualTo(cost * 3));
  });

  test('a corrupt page is recorded as failed without stopping later pages', () async {
    final paths = writePages(3, corrupt: 1);
    final calls = <int>[];
    final decoder = PageWindowDecoder(
      paths: paths,
      sizes: List.filled(3, cell),
      maxBytes: cost * 100,
      workers: 2,
      decode: (path, width, height) {
        calls.add(pageOf(path));
        return decodePageAtSize(path, width, height);
      },
    );
    addTearDown(decoder.dispose);
    decoder.start(0);
    await decoder.waitForPage(1);
    await decoder.waitForPage(2);
    expect(decoder.isDecoded(0), isTrue);
    expect(decoder.isFailed(1), isTrue);
    expect(decoder.isServed(1), isTrue);
    expect(decoder.isDecoded(2), isTrue);
    expect(calls.where((it) => it == 1).length, 1);
  });

  test('limits concurrent decodes to the worker count', () async {
    final paths = writePages(5);
    var active = 0;
    var peak = 0;
    final gates = [for (var i = 0; i < 5; i++) Completer<void>()];
    final decoder = PageWindowDecoder(
      paths: paths,
      sizes: List.filled(5, cell),
      maxBytes: cost * 100,
      workers: 2,
      decode: (path, width, height) async {
        active++;
        peak = peak > active ? peak : active;
        await gates[pageOf(path)].future;
        active--;
        return decodePageAtSize(path, width, height);
      },
    );
    addTearDown(decoder.dispose);
    decoder.start(0);
    await Future<void>.delayed(Duration.zero);
    expect(peak, 2);
    for (var i = 0; i < 5; i++) {
      gates[i].complete();
      await Future<void>.delayed(Duration.zero);
    }
    for (var i = 0; i < 5; i++) {
      await decoder.waitForPage(i);
    }
    expect(peak, 2);
  });

  test('a stale in-flight decode is dropped after moving away', () async {
    final paths = writePages(4);
    final gate = Completer<void>();
    final decoder = PageWindowDecoder(
      paths: paths,
      sizes: List.filled(4, cell),
      maxBytes: cost * 100,
      workers: 1,
      decode: (path, width, height) async {
        if (pageOf(path) == 0) await gate.future;
        return decodePageAtSize(path, width, height);
      },
    );
    addTearDown(decoder.dispose);
    decoder.start(0);
    await Future<void>.delayed(Duration.zero);
    decoder.moveTo(3, forward: true);
    gate.complete();
    await decoder.waitForPage(3);
    expect(decoder.isDecoded(3), isTrue);
    expect(decoder.isDecoded(0), isFalse);
  });

  test('trimToCurrent keeps only the current page and its small window', () async {
    final paths = writePages(5);
    final decoder = PageWindowDecoder(
      paths: paths,
      sizes: List.filled(5, cell),
      maxBytes: cost * 100,
      workers: 2,
      decode: decodePageAtSize,
    );
    addTearDown(decoder.dispose);
    decoder.start(0);
    for (var i = 0; i < 5; i++) {
      await decoder.waitForPage(i);
    }
    expect(decoder.imageCount, 5);
    decoder.trimToCurrent(ahead: 1, behind: 0);
    expect(decoder.isDecoded(0), isTrue);
    expect(decoder.isDecoded(1), isTrue);
    expect(decoder.imageCount, 2);
    expect(decoder.bytes, cost * 2);
  });

  test('keeps the current page even when it alone exceeds the budget', () async {
    final paths = writePages(3);
    final decoder = PageWindowDecoder(
      paths: paths,
      sizes: List.filled(3, cell),
      maxBytes: 1,
      workers: 1,
      decode: decodePageAtSize,
    );
    addTearDown(decoder.dispose);
    decoder.start(0);
    await decoder.waitForPage(0);
    expect(decoder.isDecoded(0), isTrue);
    expect(decoder.imageCount, 1);
    await decoder.waitForPage(1);
    await decoder.waitForPage(2);
    expect(decoder.isDecoded(0), isTrue);
    expect(decoder.isDecoded(1), isFalse);
    expect(decoder.isDecoded(2), isFalse);
  });

  test('budget tiers follow device memory signals', () {
    expect(
      pageWindowBudgetFor(lowRamDevice: true, totalMemoryBytes: 8 * 1024 * mib, memoryClassMb: 512),
      48 * mib,
    );
    expect(
      pageWindowBudgetFor(lowRamDevice: false, totalMemoryBytes: 4 * 1024 * mib, memoryClassMb: 256),
      96 * mib,
    );
    expect(
      pageWindowBudgetFor(lowRamDevice: false, totalMemoryBytes: 8 * 1024 * mib, memoryClassMb: 512),
      128 * mib,
    );
    expect(pageWindowBudgetFor(lowRamDevice: false, totalMemoryBytes: 0, memoryClassMb: 96), 48 * mib);
    expect(pageWindowBudgetFor(lowRamDevice: false, totalMemoryBytes: 0, memoryClassMb: 192), 96 * mib);
  });

  test('decode size clamps to source dimensions without upscaling', () async {
    final file = File(p.join(temp.path, '16.png'))..writeAsBytesSync(makeTestPng(16, 16));
    final image = await decodePageAtSize(file.path, 8, 8);
    expect(image.width, 8);
    expect(image.height, 8);
    image.dispose();

    expect(
      clampPageDecodeSize((width: 100, height: 100), sourceWidth: 10, sourceHeight: 20),
      (width: 10, height: 20),
    );
    expect(
      clampPageDecodeSize((width: 100, height: 100), sourceWidth: 0, sourceHeight: 0),
      (width: 100, height: 100),
    );
  });
}
