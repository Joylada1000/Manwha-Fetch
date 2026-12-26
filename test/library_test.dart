import 'dart:async';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/compression.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/manga_dex_language.dart';
import 'package:panelist/src/manga_source.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist'));
  tearDown(() => temp.deleteSync(recursive: true));

  BatchManifest finished(String uri) => BatchManifest(
    batchId: 'b',
    storyUrl: 'https://go-manga.com/story',
    storyName: 'Story',
    outputFormat: 'CBZ',
    destinationUri: 'content://d',
    state: BatchState.complete,
    ownsActiveSlot: false,
    schedulerBranch: SchedulerBranch.uidt,
    schedulerIdentity: 'i',
    scheduleAttempts: 1,
    chapters: [
      BatchChapterRecord(
        title: 'One',
        url: 'https://go-manga.com/c1',
        number: '1',
        state: ChapterRunState.complete,
        publishedUri: uri,
        publishedName: '1, Story.cbz',
        publishedLength: 1,
        publishedSha256: 'a' * 64,
      ),
    ],
  );

  test('downloads are tracked for reading but only local folders fill the shelf', () async {
    final file = File(p.join(temp.path, 'library.json'));
    final library = Library(file);
    expect(library.absorb([finished('content://d/1')]), isTrue);
    expect(library.absorb([finished('content://d/1')]), isFalse);
    expect(library.shelf, isEmpty);
    final series = library.series['https://go-manga.com/story']!;
    series.pages['https://go-manga.com/c1'] = 3;
    library.save();
    await library.flush();

    final reopened = Library(file);
    expect(reopened.shelf, isEmpty);
    expect(reopened.series['https://go-manga.com/story']!.title, 'Story');
    expect(reopened.series['https://go-manga.com/story']!.pages.values, [3]);
    await reopened.forgetDownload(reopened.series['https://go-manga.com/story']!, 'https://go-manga.com/c1');
    expect(Library(file).absorb([finished('content://d/1')]), isFalse);
    expect(Library(file).shelf, isEmpty);
  });

  test('a refresh keeps downloaded chapters the source dropped', () {
    final library = Library(File(p.join(temp.path, 'library.json')))..absorb([finished('content://d/1')]);
    final merged = library.merge(
      Series(
        url: 'https://go-manga.com/story',
        title: 'New title',
        chapters: const [MangaChapter(title: 'Two', url: 'https://go-manga.com/c2')],
      ),
    );
    expect(merged.title, 'New title');
    expect(merged.chapters.map((it) => it.title), ['Two', 'One']);
    expect(merged.neighbour('https://go-manga.com/c2', 1)!.title, 'One');
  });

  test('compression mode defaults to Original and persists across restarts', () async {
    final file = File(p.join(temp.path, 'library.json'));
    final library = Library(file);
    expect(library.compressionMode, CompressionMode.original);
    library.compressionMode = CompressionMode.webp;
    library.save();
    await library.flush();

    final reopened = Library(file);
    expect(reopened.compressionMode, CompressionMode.webp);
    expect(Library(File(p.join(temp.path, 'missing.json'))).compressionMode, CompressionMode.original);

    file.writeAsStringSync(
      file.readAsStringSync().replaceFirst('"compressionMode":"webp"', '"compressionMode":"unknown"'),
    );
    expect(Library(file).compressionMode, CompressionMode.original);
  });

  test('MangaDex language persists with saved chapters and falls back to English', () async {
    final file = File(p.join(temp.path, 'library.json'));
    final library = Library(file);
    expect(library.mangaDexLanguage, MangaDexLanguage.english);
    const url = 'https://mangadex.org/title/58e7285c-c8ea-4161-97ca-3fad43bfdc1b';
    library.series[url] = Series(
      url: url,
      title: 'Example',
      chapters: const [
        MangaChapter(
          title: 'Chapter 1',
          url: 'https://mangadex.org/chapter/11111111-1111-4111-8111-111111111111',
          mangaDexChapterId: '11111111-1111-4111-8111-111111111111',
          language: 'ja',
        ),
      ],
    );
    library.mangaDexLanguage = MangaDexLanguage.japanese;
    library.save();
    await library.flush();

    final reopened = Library(file);
    expect(reopened.mangaDexLanguage, MangaDexLanguage.japanese);
    expect(reopened.series[url]!.chapters.single.language, 'ja');

    file.writeAsStringSync(
      file.readAsStringSync().replaceFirst('"mangaDexLanguage":"ja"', '"mangaDexLanguage":"xx"'),
    );
    expect(Library(file).mangaDexLanguage, MangaDexLanguage.english);
  });

  test('pages come out of a CBZ in order without trusting entry names', () async {
    final archive = Archive()
      ..add(ArchiveFile.bytes('00002.png', [2]))
      ..add(ArchiveFile.bytes('../00001.jpg', [1]))
      ..add(ArchiveFile.bytes('ComicInfo.xml', [3]));
    final source = File(p.join(temp.path, 'source.cbz'))..writeAsBytesSync(ZipEncoder().encode(archive));
    final pages = ChapterPages(
      Directory(p.join(temp.path, 'cache')),
      copyDocument: (_, path) async => source.copySync(path),
      renderPdf: (_, _) async => [],
    );
    final result = await pages.open('content://x', 'x.cbz');
    expect(result.map(p.basename), ['00000.jpg', '00001.png']);
    expect(result.map((it) => File(it).readAsBytesSync().single), [1, 2]);
    expect(result.every((it) => p.isWithin(temp.path, it)), isTrue);
    expect(await pages.open('content://x', 'x.cbz'), result);

    File(result.first).deleteSync();
    final repaired = await pages.open('content://x', 'x.cbz');
    expect(repaired, result);
    expect(File(result.first).readAsBytesSync().single, 1);
  });

  test('CBZ pages sort naturally and case-insensitively regardless of entry paths', () async {
    final archive = Archive()
      ..add(ArchiveFile.bytes('page10.png', [10]))
      ..add(ArchiveFile.bytes('PAGE2.png', [2]))
      ..add(ArchiveFile.bytes('page1.png', [1]));
    final source = File(p.join(temp.path, 'natural.cbz'))..writeAsBytesSync(ZipEncoder().encode(archive));
    final pages = ChapterPages(
      Directory(p.join(temp.path, 'natural-cache')),
      copyDocument: (_, path) async => source.copySync(path),
      renderPdf: (_, _) async => [],
    );
    final result = await pages.open('content://natural', 'natural.cbz');
    expect(result.map(p.basename), ['00000.png', '00001.png', '00002.png']);
    expect(result.map((it) => File(it).readAsBytesSync().single), [1, 2, 10]);
    expect(comparePageNames('page2.png', 'page10.png'), lessThan(0));
    expect(comparePageNames('a.png', 'a.png'), 0);
    expect(comparePageNames('A.png', 'a.png'), lessThan(0));
  });

  test('page metadata batches missing bounds, persists sizes.txt and dedupes concurrent probes', () async {
    final directory = Directory(p.join(temp.path, 'metadata'))..createSync(recursive: true);
    final paths = [for (var i = 0; i < 3; i++) p.join(directory.path, '$i.png')];
    final batches = <List<String>>[];
    final cache = PageMetadataCache(
      boundsAll: (requested) async {
        batches.add(requested);
        return [for (var i = 0; i < requested.length; i++) (width: 100, height: 200)];
      },
    );
    final resolved = await cache.resolve(paths);
    expect(batches, [paths]);
    expect(resolved, everyElement((ratio: 0.5, sourceWidth: 100, sourceHeight: 200)));
    expect(File(p.join(directory.path, 'sizes.txt')).readAsLinesSync(), ['100 200', '100 200', '100 200']);

    // A fresh cache reads persisted dimensions without probing again.
    var probes = 0;
    final reread = PageMetadataCache(
      boundsAll: (requested) async {
        probes++;
        return [for (final _ in requested) (width: 0, height: 0)];
      },
    );
    expect(await reread.resolve(paths), resolved);
    expect(probes, 0);

    // Only the invalid middle line is probed again.
    File(p.join(directory.path, 'sizes.txt')).writeAsStringSync('100 200\nbroken\n100 200');
    final repaired = PageMetadataCache(
      boundsAll: (requested) async {
        expect(requested, [paths[1]]);
        return [(width: 300, height: 400)];
      },
    );
    final afterRepair = await repaired.resolve(paths);
    expect(afterRepair[1], (ratio: 0.75, sourceWidth: 300, sourceHeight: 400));
    expect(afterRepair[0], (ratio: 0.5, sourceWidth: 100, sourceHeight: 200));
    expect(File(p.join(directory.path, 'sizes.txt')).readAsLinesSync(), ['100 200', '300 400', '100 200']);
  });

  test('concurrent metadata lookups share one in-flight batch and failures fall back', () async {
    final directory = Directory(p.join(temp.path, 'metadata-inflight'))..createSync(recursive: true);
    final path = p.join(directory.path, '0.png');
    final gate = Completer<List<({int width, int height})>>();
    var calls = 0;
    final cache = PageMetadataCache(
      boundsAll: (requested) {
        calls++;
        return gate.future;
      },
    );
    final first = cache.resolve([path]);
    final second = cache.resolve([path]);
    await Future<void>.delayed(Duration.zero);
    expect(calls, 1);
    gate.complete([(width: 120, height: 80)]);
    expect(await first, [(ratio: 1.5, sourceWidth: 120, sourceHeight: 80)]);
    expect(await second, [(ratio: 1.5, sourceWidth: 120, sourceHeight: 80)]);

    final failingDirectory = Directory(p.join(temp.path, 'metadata-fail'))..createSync();
    final failing = PageMetadataCache(boundsAll: (_) async => throw StateError('probe failed'));
    expect(await failing.resolve([p.join(failingDirectory.path, '0.png')]), [fallbackPageMetadata]);
  });

  test('covers must come from the source itself', () {
    final base = Uri.parse('https://go-manga.com/story');
    expect(Catalog.allowedCover(MangaSource.goManga, base, '/a.jpg'), 'https://go-manga.com/a.jpg');
    expect(Catalog.allowedCover(MangaSource.goManga, base, 'https://evil.example/a.jpg'), isNull);
    expect(Catalog.allowedCover(MangaSource.goManga, base, null), isNull);
    final newBase = Uri.parse('https://www.go-mangax.com/99-wooden-stick/');
    expect(
      Catalog.allowedCover(MangaSource.goManga, newBase, '/wp-content/uploads/2025/11/cover.webp'),
      'https://www.go-mangax.com/wp-content/uploads/2025/11/cover.webp',
    );
  });
}
