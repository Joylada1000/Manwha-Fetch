import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/library/local_library.dart';
import 'package:panelist/src/publication.dart';
import 'package:path/path.dart' as p;

import 'support/fakes.dart';

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist-local'));
  tearDown(() => temp.deleteSync(recursive: true));

  SafDocument folder(String id, String name) => SafDocument(
    uri: 'content://tree/$id',
    id: id,
    name: name,
    metadata: const {'mime_type': 'vnd.android.document/directory'},
  );
  SafDocument file(String id, String name, {int? size}) => SafDocument(
    uri: 'content://tree/$id',
    id: id,
    name: name,
    size: size,
    metadata: const {'mime_type': 'application/octet-stream'},
  );

  test('scans Manga Title folders with cover and ordered chapters', () async {
    const tree = 'content://tree';
    final entries = {
      null: [folder('m1', '99 Wooden Stick'), folder('empty', 'Empty'), file('loose', 'loose.cbz')],
      'm1': [
        file('cover', 'cover.jpg', size: pngBytes.length),
        file('c10', 'Chapter 10.cbz'),
        file('c2', 'Chapter 2.cbz'),
        file('c1', 'Chapter 001.cbz'),
        file('notes', 'notes.txt'),
      ],
      'empty': [file('ecover', 'cover.jpg')],
    };
    final copied = <String, String>{};
    final library = LocalLibrary(
      list: (uri, folderId) async {
        expect(uri, tree);
        return entries[folderId] ?? const [];
      },
      copyDocument: (uri, path) async {
        copied[uri] = path;
        File(path).writeAsBytesSync(pngBytes);
      },
      coverCache: Directory(p.join(temp.path, 'covers')),
    );

    final found = await library.scan(tree);
    expect(found, hasLength(1));
    final series = found.single;
    expect(series.title, '99 Wooden Stick');
    expect(series.url, localSeriesUrl('m1'));
    expect(series.isLocal, isTrue);
    expect(series.chapters.map((it) => it.title), ['Chapter 001', 'Chapter 2', 'Chapter 10']);
    expect(series.chapters.map((it) => it.number?.toPlainString()), ['1', '2', '10']);
    expect(series.downloads, hasLength(3));
    expect(series.downloads.values.map((it) => it.uri), [
      'content://tree/c1',
      'content://tree/c2',
      'content://tree/c10',
    ]);
    expect(copied.keys, ['content://tree/cover']);
    final cover = Uri.parse(series.coverUrl!);
    expect(cover.scheme, 'file');
    expect(File.fromUri(cover).readAsBytesSync(), pngBytes);
  });

  test('local folder state persists and rescans keep progress while replacing stale entries', () async {
    final file = File(p.join(temp.path, 'library.json'));
    final library = Library(file)
      ..localFolderUri = 'content://tree'
      ..localFolderName = 'local';

    Series local(String folderId, List<String> chapterIds) => Series(
      url: localSeriesUrl(folderId),
      title: 'Title',
      chapters: [for (final id in chapterIds) MangaChapter(title: id, url: 'local://chapter/$id')],
      downloads: {for (final id in chapterIds) 'local://chapter/$id': (uri: 'content://tree/$id', name: '$id.cbz')},
    );

    library.series['https://go-manga.com/story'] = Series(
      url: 'https://go-manga.com/story',
      title: 'Remote',
      saved: true,
    );
    await library.replaceLocalSeries([
      local('m1', ['c1', 'c2']),
    ]);
    final first = library.series[localSeriesUrl('m1')]!;
    first
      ..pages['local://chapter/c1'] = 4
      ..read.add('local://chapter/c1')
      ..lastChapterUrl = 'local://chapter/c1';
    await library.save();
    await library.flush();

    final reopened = Library(file);
    expect(reopened.localFolderUri, 'content://tree');
    expect(reopened.localFolderName, 'local');
    expect(reopened.series[localSeriesUrl('m1')]!.read, {'local://chapter/c1'});

    await reopened.replaceLocalSeries([
      local('m1', ['c1', 'c2']),
    ]);
    final kept = reopened.series[localSeriesUrl('m1')]!;
    expect(kept.pages['local://chapter/c1'], 4);
    expect(kept.read, {'local://chapter/c1'});
    expect(kept.lastChapterUrl, 'local://chapter/c1');
    expect(reopened.series['https://go-manga.com/story']!.title, 'Remote');

    await reopened.replaceLocalSeries([
      local('m2', ['c3']),
    ]);
    expect(reopened.series.containsKey(localSeriesUrl('m1')), isFalse);
    expect(reopened.series.containsKey(localSeriesUrl('m2')), isTrue);
    expect(reopened.shelf.map((it) => it.url), [localSeriesUrl('m2')]);
    expect(Library(file).series.containsKey(localSeriesUrl('m1')), isFalse);
  });
}
