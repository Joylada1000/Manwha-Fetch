import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/chapter_fetcher.dart';
import 'package:panelist/src/chapter_packager.dart';
import 'package:panelist/src/failures.dart';
import 'package:panelist/src/manga_dex_node_scope.dart';
import 'package:panelist/src/page_transfer.dart';
import 'package:path/path.dart' as p;

import 'support/fakes.dart';

const transfer = PageTransfer(validateUrl: localOnly);

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist'));
  tearDown(() => temp.deleteSync(recursive: true));

  Directory dir(String name) => Directory(p.join(temp.path, name));
  bool isEmptyDir(Directory d) => !d.existsSync() || d.listSync().isEmpty;

  group('page transfer', () {
    test('keeps source order with at most six requests in flight', () async {
      var inFlight = 0, maximum = 0;
      final server = await serve((request) async {
        final index = int.parse(request.uri.pathSegments.last);
        inFlight++;
        if (inFlight > maximum) maximum = inFlight;
        await Future<void>.delayed(Duration(milliseconds: index == 0 ? 120 : 20));
        inFlight--;
        await respond(request, 200, 'image/png', pngBytes);
      });
      addTearDown(() => server.close(force: true));
      final progress = <int>[];
      final files = await transfer.downloadChapter(
        [for (var i = 0; i < 9; i++) urlOf(server, '/$i')],
        dir('ordered'),
        BatchCancellation(),
        onPageComplete: (done, total) => progress.add(done),
      );
      expect(maximum, greaterThan(1));
      expect(maximum, lessThanOrEqualTo(6));
      expect(files.map((it) => p.basename(it.path)), [for (var i = 1; i <= 9; i++) 'page-0000$i.png']);
      expect(progress, [1, 2, 3, 4, 5, 6, 7, 8, 9]);
      expect(files.first.readAsBytesSync(), pngBytes);
    });

    test('rejects bad responses and leaves nothing behind', () async {
      final server = await serve((request) async {
        switch (request.uri.path) {
          case '/type':
            await respond(request, 200, 'text/html', pngBytes);
          case '/html':
            await respond(request, 200, 'image/jpeg', utf8.encode('<html>blocked</html>'));
          case '/short':
            await respond(request, 200, 'image/png', pngBytes.sublist(0, 5));
          case '/401':
            await respond(request, 401, 'text/plain', []);
        }
      });
      addTearDown(() => server.close(force: true));
      for (final path in ['/type', '/html', '/short', '/401']) {
        await expectLater(
          transfer.downloadChapter([urlOf(server, path)], dir(path.substring(1)), BatchCancellation()),
          throwsA(isA<PermanentBatchFailure>()),
          reason: path,
        );
        expect(isEmptyDir(dir(path.substring(1))), isTrue);
      }
    });

    test('retries transient failures within bounds', () async {
      final counts = <String, int>{};
      final server = await serve((request) async {
        final count = counts.update(request.uri.path, (it) => it + 1, ifAbsent: () => 1);
        final ok = request.uri.path == '/eventual' && count == 3;
        await respond(request, ok ? 200 : 503, 'image/png', ok ? pngBytes : []);
      });
      addTearDown(() => server.close(force: true));
      await transfer.downloadChapter([urlOf(server, '/eventual')], dir('a'), BatchCancellation());
      await expectLater(
        transfer.downloadChapter([urlOf(server, '/always')], dir('b'), BatchCancellation()),
        throwsA(isA<IoFailure>()),
      );
      expect(counts, {'/eventual': 3, '/always': 3});
    });

    test('validates a redirect before opening it', () async {
      final paths = <String>[];
      final server = await serve((request) async {
        paths.add(request.uri.path);
        if (request.uri.path == '/start') {
          request.response
            ..statusCode = 302
            ..headers.set('location', 'http://evil.example/never');
          await request.response.close();
        }
      });
      addTearDown(() => server.close(force: true));
      await expectLater(
        transfer.downloadChapter([urlOf(server, '/start')], dir('r'), BatchCancellation()),
        throwsArgumentError,
      );
      expect(paths, ['/start']);
    });

    test('a 429 pauses every request of the batch', () async {
      var rateCount = 0;
      final clock = Stopwatch()..start();
      var rateAt = 0, otherAt = 0;
      final limited = Completer<void>();
      final server = await serve((request) async {
        if (request.uri.path == '/rate' && ++rateCount == 1) {
          rateAt = clock.elapsedMilliseconds;
          request.response.headers.set('retry-after', '1');
          await respond(request, 429, 'text/plain', []);
          limited.complete();
          return;
        }
        if (request.uri.path == '/other') otherAt = clock.elapsedMilliseconds;
        await respond(request, 200, 'image/png', pngBytes);
      });
      addTearDown(() => server.close(force: true));
      final gate = RetryAfterGate();
      final first = transfer.downloadChapter(
        [urlOf(server, '/rate')],
        dir('rate'),
        BatchCancellation(),
        retryAfterGate: gate,
      );
      await limited.future;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await transfer.downloadChapter(
        [urlOf(server, '/other')],
        dir('other'),
        BatchCancellation(),
        retryAfterGate: gate,
      );
      await first;
      expect(otherAt - rateAt, greaterThanOrEqualTo(800));
    });

    test('cancellation aborts a streaming body promptly', () async {
      final started = Completer<void>();
      final server = await serve((request) async {
        request.response.headers.set('content-type', 'image/png');
        request.response.add(pngBytes);
        await request.response.flush();
        if (!started.isCompleted) started.complete();
        // Never completes the body.
      });
      addTearDown(() => server.close(force: true));
      final cancellation = BatchCancellation();
      final work = transfer.downloadChapter(
        [for (var i = 0; i < 8; i++) urlOf(server, '/$i')],
        dir('cancel'),
        cancellation,
      );
      final result = expectLater(work, throwsA(isA<BatchCancelledException>()));
      await started.future;
      cancellation.cancel(explicit: true);
      await result.timeout(const Duration(seconds: 3));
      expect(isEmptyDir(dir('cancel')), isTrue);
    });

    test('MangaDex node failures ask for one manifest refresh and report attempts', () async {
      final server = await serve((request) => respond(request, 403, 'text/plain', []));
      addTearDown(() => server.close(force: true));
      final reports = <MangaDexPageAttempt>[];
      Future<void> run({required bool refresh}) => transfer.downloadChapter(
        [urlOf(server, '/data/h/1.jpg')],
        dir('node$refresh'),
        BatchCancellation(),
        urlValidator: localOnly,
        onAttempt: reports.add,
        refreshNodeOnFailure: refresh,
      );
      await expectLater(run(refresh: true), throwsA(isA<MangaDexManifestRefreshRequired>()));
      expect(reports.single.success, isFalse);
    });
  });

  group('chapter fetcher', () {
    const fetcher = ChapterFetcher(validateUrl: localOnly);
    test('follows a validated redirect and retries server errors', () async {
      var attempts = 0;
      final server = await serve((request) async {
        if (request.uri.path == '/start') {
          request.response
            ..statusCode = 302
            ..headers.set('location', '/chapter');
          await request.response.close();
        } else {
          await respond(request, ++attempts < 3 ? 503 : 200, 'text/html', utf8.encode('<p>ready</p>'));
        }
      });
      addTearDown(() => server.close(force: true));
      final page = await fetcher.fetch(urlOf(server, '/start'), BatchCancellation());
      expect(page.html, '<p>ready</p>');
      expect(page.finalUrl, urlOf(server, '/chapter'));
      expect(attempts, 3);
    });

    test('bounds rate-limit retries and lets cancellation cut a backoff', () async {
      final server = await serve((request) async {
        request.response.headers.set('retry-after', request.uri.pathSegments.last);
        await respond(request, 429, 'text/plain', []);
      });
      addTearDown(() => server.close(force: true));
      Matcher failsWith(String text) => throwsA(isA<IoFailure>().having((it) => it.message, 'message', contains(text)));
      await expectLater(fetcher.fetch(urlOf(server, '/0'), BatchCancellation()), failsWith('bounded retries'));
      await expectLater(fetcher.fetch(urlOf(server, '/120'), BatchCancellation()), failsWith('60-second'));
      final cancellation = BatchCancellation();
      Timer(const Duration(milliseconds: 150), () => cancellation.cancel(explicit: true));
      await expectLater(fetcher.fetch(urlOf(server, '/60'), cancellation), throwsA(isA<BatchCancelledException>()));
    });
  });

  group('packaging', () {
    File page(String name, List<int> bytes) => File(p.join(temp.path, name))..writeAsBytesSync(bytes);
    File out(String name) => File(p.join(temp.path, 'packed', name));
    Uint8List jpeg(int w, int h, {bool gray = false}) {
      // ImageMagick: package:image always writes three components.
      final target = p.join(temp.path, 'fixture-$w-$h.jpg');
      final result = Process.runSync('magick', [
        '-size',
        '${w}x$h',
        'xc:rgb(200,40,40)',
        if (gray) ...['-colorspace', 'Gray'],
        target,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return File(target).readAsBytesSync();
    }

    Future<bool> has(String tool) async => (await Process.run('which', [tool])).exitCode == 0;

    test('CBZ keeps order, bytes and credits, within the decode budget', () async {
      final backend = FakeBackend(sizes: {'a.png': (width: 10000, height: 9000)});
      final output = await ChapterPackager(backend).packageChapter(
        [
          page('a.png', [1, 2, 3, 4]),
          page('b.jpg', [9, 8, 7]),
        ],
        ChapterOutputFormat.cbz,
        out('chapter.cbz'),
        mangaDexCredits: ['Group A & B', 'Group Two'],
      );
      final archive = ZipDecoder().decodeBytes(output.readAsBytesSync(), verify: true);
      expect(archive.files.map((it) => it.name), ['00001.png', '00002.jpg', 'ComicInfo.xml']);
      expect(archive.files[0].content, [1, 2, 3, 4]);
      expect(utf8.decode(archive.files[2].content as List<int>), contains('Group A &amp; B, Group Two'));
      expect(backend.samples['a.png'], greaterThan(1));
      expect(backend.live, 0);
      expect(backend.maximumLive, 1);
      if (await has('unzip')) expect((await Process.run('unzip', ['-t', output.path])).exitCode, 0);
    });

    test('JPEG pages are embedded as-is in a readable PDF', () async {
      final first = jpeg(40, 20);
      final second = jpeg(20, 40, gray: true);
      final backend = FakeBackend(sizes: {'a.jpg': (width: 40, height: 20), 'b.jpg': (width: 20, height: 40)});
      final output = await ChapterPackager(backend)
          .packageChapter([page('a.jpg', first), page('b.jpg', second)], ChapterOutputFormat.pdf, out('chapter.pdf'));
      final text = latin1.decode(output.readAsBytesSync());
      expect(text, contains('/Count 2'));
      expect(text, contains(latin1.decode(first)));
      expect(text, contains('/DeviceGray'));
      expect(backend.pdfCreateCalls, 0);
      expect(backend.samples, {'a.jpg': 4, 'b.jpg': 4});
      if (await has('pdfinfo')) {
        final info = await Process.run('pdfinfo', [output.path]);
        expect(info.exitCode, 0, reason: '${info.stderr}');
        expect(info.stderr, isEmpty);
        expect(info.stdout, matches(RegExp(r'Pages:\s+2')));
      }
      if (await has('pdftoppm')) {
        final render = await Process.run('pdftoppm', ['-r', '72', '-png', output.path, p.join(temp.path, 'r')]);
        expect(render.exitCode, 0);
        final rendered = img.decodePng(File(p.join(temp.path, 'r-1.png')).readAsBytesSync())!;
        expect((rendered.width, rendered.height), (40, 20));
        expect(rendered.getPixel(20, 10).r, greaterThan(150));
      }
    });

    test('oversize and extreme pages get bounded page boxes', () async {
      final backend = FakeBackend(sizes: {'w.jpg': (width: 20000, height: 10)});
      final output = await ChapterPackager(backend)
          .packageChapter([page('w.jpg', jpeg(20000, 10))], ChapterOutputFormat.pdf, out('wide.pdf'));
      final box = RegExp(r'/MediaBox \[0 0 ([0-9.]+) ([0-9.]+)\]').firstMatch(latin1.decode(output.readAsBytesSync()))!;
      expect(double.parse(box[1]!), 14400);
      expect(double.parse(box[2]!), closeTo(7.2, 1e-9));
    });

    test('other formats use the raster renderer', () async {
      final backend = FakeBackend();
      final output = await ChapterPackager(backend)
          .packageChapter([page('a.png', pngBytes), page('b.png', pngBytes)], ChapterOutputFormat.pdf, out('r.pdf'));
      expect(output.readAsStringSync(), 'a.png,b.png');
      expect(backend.pdfCreateCalls, 1);
      expect(backend.live, 0);
    });

    test('failures and cancellation leave no output', () async {
      final image = page('p.png', pngBytes);
      final cancellation = BatchCancellation();
      final cases = <Future<void> Function()>[
        () =>
            ChapterPackager(FakeBackend()..failPdfAdd = true)
                .packageChapter([image], ChapterOutputFormat.pdf, out('a.pdf')),
        () =>
            ChapterPackager(FakeBackend(corrupt: {'p.png'}))
                .packageChapter([image], ChapterOutputFormat.cbz, out('b.cbz')),
        () =>
            ChapterPackager(FakeBackend(sizes: {'p.png': (width: 0, height: 9)}))
                .packageChapter([image], ChapterOutputFormat.cbz, out('c.cbz')),
        () => ChapterPackager(
          FakeBackend(),
          beforeRename: () => cancellation.cancel(explicit: false),
        ).packageChapter([image], ChapterOutputFormat.cbz, out('d.cbz'), cancellation: cancellation),
      ];
      for (final run in cases) {
        await expectLater(run(), throwsA(anything));
      }
      expect(isEmptyDir(dir('packed')), isTrue);
    });
  });
}
