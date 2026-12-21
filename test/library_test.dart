import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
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

  test('library keeps published chapters, progress, and deletions across restarts', () {
    final file = File(p.join(temp.path, 'library.json'));
    final library = Library(file);
    expect(library.absorb([finished('content://d/1')]), isTrue);
    expect(library.absorb([finished('content://d/1')]), isFalse);
    final series = library.shelf.single;
    series.pages['https://go-manga.com/c1'] = 3;
    library.save();

    final reopened = Library(file);
    expect(reopened.shelf.single.title, 'Story');
    expect(reopened.shelf.single.pages.values, [3]);
    reopened.forgetDownload(reopened.shelf.single, 'https://go-manga.com/c1');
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
  });

  test('covers must come from the source itself', () {
    final base = Uri.parse('https://go-manga.com/story');
    expect(Catalog.allowedCover(MangaSource.goManga, base, '/a.jpg'), 'https://go-manga.com/a.jpg');
    expect(Catalog.allowedCover(MangaSource.goManga, base, 'https://evil.example/a.jpg'), isNull);
    expect(Catalog.allowedCover(MangaSource.goManga, base, null), isNull);
  });
}
