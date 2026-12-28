import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:panelist/src/app_controller.dart';
import 'package:panelist/src/async_mutex.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/download_queue.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/library/library_folders.dart';
import 'package:panelist/src/library/local_library.dart';
import 'package:panelist/src/publication.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:path/path.dart' as p;

class _FakeScheduler implements SchedulingBackend {
  @override
  int get sdkInt => 34;

  @override
  Future<void> cancel(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) async {}

  @override
  String newIdentity(SchedulerBranch branch, String batchId) => 'id';

  @override
  Future<SchedulerObservation> query(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) async => const Absent();

  @override
  Future<bool> submit(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) async => true;
}

class _FakeRunner extends BatchRunner {
  @override
  Future<BatchRunResult> run(
    BatchManifest manifest,
    BatchCancellation cancellation,
    BatchProgress progress,
  ) async => const BatchRunComplete();
}

class _Node {
  _Node(this.id, this.name, {this.isDir = false, this.bytes, this.parent});

  String id;
  String name;
  final bool isDir;
  Uint8List? bytes;
  String? parent;
}

/// Provider fake whose document IDs for a folder and all descendants change
/// after a folder rename, matching path-based Storage Access Framework providers.
class _FakeFolderAccess implements LibraryFolderAccess {
  final nodes = <String, _Node>{};
  final trees = <String, String>{};
  var _sequence = 0;
  String? failRenameFromPrefix;
  var autoDisambiguate = false;

  String _newId() => 'doc-${++_sequence}';
  String uriOf(String id) => 'content://docs/$id';
  String treeOfRoot(String id) => 'content://tree/$id';

  String rootId(String treeUri) => trees[treeUri]!;

  List<_Node> children(String parent) =>
      nodes.values.where((it) => it.parent == parent).toList();

  _Node nodeNamed(String parent, String name) =>
      children(parent).singleWhere((it) => it.name == name);

  SafDocument _doc(_Node node) => SafDocument(
    uri: uriOf(node.id),
    id: node.id,
    name: node.name,
    size: node.bytes?.length,
    metadata: {
      'mime_type': node.isDir
          ? 'vnd.android.document/directory'
          : 'application/octet-stream',
    },
  );

  String addTree(String name) {
    final root = _Node(_newId(), name, isDir: true);
    nodes[root.id] = root;
    final tree = treeOfRoot(root.id);
    trees[tree] = root.id;
    return tree;
  }

  _Node addFile(String treeUri, String parent, String name, List<int> bytes) {
    final node = _Node(
      _newId(),
      name,
      bytes: Uint8List.fromList(bytes),
      parent: parent,
    );
    nodes[node.id] = node;
    return node;
  }

  _Node addFolder(String treeUri, String parent, String name) {
    final node = _Node(_newId(), name, isDir: true, parent: parent);
    nodes[node.id] = node;
    return node;
  }

  void _rekey(_Node node, String name) {
    final oldId = node.id;
    final newId = _newId();
    nodes.remove(oldId);
    node
      ..id = newId
      ..name = name;
    nodes[newId] = node;
    for (final child
        in nodes.values.where((it) => it.parent == oldId).toList()) {
      child.parent = newId;
      _rekey(child, child.name);
    }
  }

  String _availableName(String? parent, _Node moving, String requested) {
    final collides = nodes.values.any(
      (it) => it.parent == parent && it.id != moving.id && it.name == requested,
    );
    if (!collides) return requested;
    if (!autoDisambiguate) return '';
    var index = 1;
    while (nodes.values.any(
      (it) => it.parent == parent && it.name == '$requested ($index)',
    )) {
      index++;
    }
    return '$requested ($index)';
  }

  @override
  Future<SafDocument?> root(String treeUri) async {
    final id = trees[treeUri];
    return id == null ? null : _doc(nodes[id]!);
  }

  @override
  Future<RenamedFolder?> renameRoot(String treeUri, String name) async {
    final id = trees[treeUri];
    if (id == null) return null;
    final root = nodes[id]!;
    final chosen = _availableName(root.parent, root, name);
    if (chosen.isEmpty) return null;
    _rekey(root, chosen);
    trees.remove(treeUri);
    final nextTree = treeOfRoot(root.id);
    trees[nextTree] = root.id;
    return (
      treeUri: nextTree,
      uri: uriOf(root.id),
      id: root.id,
      name: root.name,
    );
  }

  @override
  Future<List<SafDocument>> list(String treeUri, String folderId) async {
    if (!trees.containsKey(treeUri) || !nodes.containsKey(folderId)) return [];
    return [for (final child in children(folderId)) _doc(child)];
  }

  @override
  Future<SafDocument?> create(
    String treeUri,
    String parentId,
    String name,
    String mimeType,
  ) async {
    if (!trees.containsKey(treeUri)) return null;
    final parent = nodes[parentId];
    if (parent == null || !parent.isDir) return null;
    // Mimic Android ExternalStorageProvider: a display name whose extension
    // does not match the MIME type gets the MIME extension appended.
    final expectedExtension = switch (mimeType) {
      'image/jpeg' => 'jpg',
      'image/png' => 'png',
      _ => null,
    };
    final actualName = expectedExtension == null
        ? name
        : name.toLowerCase().endsWith('.$expectedExtension')
        ? name
        : '$name.$expectedExtension';
    if (children(parentId).any((it) => it.name == actualName)) return null;
    final node = _Node(
      _newId(),
      actualName,
      bytes: Uint8List(0),
      parent: parentId,
    );
    nodes[node.id] = node;
    return _doc(node);
  }

  @override
  Future<void> write(String documentUri, String sourcePath) async {
    final node = nodes.values.singleWhere((it) => uriOf(it.id) == documentUri);
    node.bytes = File(sourcePath).readAsBytesSync();
  }

  @override
  Future<SafDocument?> rename(String documentUri, String name) async {
    final node = nodes.values
        .where((it) => uriOf(it.id) == documentUri)
        .singleOrNull;
    if (node == null) return null;
    if (failRenameFromPrefix != null &&
        node.name.startsWith(failRenameFromPrefix!))
      return null;
    final parent = node.parent!;
    final chosen = _availableName(parent, node, name);
    if (chosen.isEmpty) return null;
    _rekey(node, chosen);
    return _doc(node);
  }

  @override
  Future<bool> delete(String documentUri) async {
    final node = nodes.values
        .where((it) => uriOf(it.id) == documentUri)
        .singleOrNull;
    if (node == null) return false;
    final removed = <String>{node.id};
    var grew = true;
    while (grew) {
      grew = false;
      for (final child in nodes.values) {
        if (removed.contains(child.parent) && removed.add(child.id))
          grew = true;
      }
    }
    nodes.removeWhere((id, _) => removed.contains(id));
    return true;
  }
}

typedef _Picked = ({String uri, String name, String? mime});

final _validPng = Uint8List.fromList(
  img.encodePng(img.Image(width: 2, height: 2)),
);

AppController _controller(
  Directory temp,
  Library library,
  _FakeFolderAccess access, {
  LocalLibrary? localLibrary,
  Future<_Picked?> Function()? pickImage,
  Future<void> Function(String uri, String path)? copyDocument,
}) => AppController(
  queue: DownloadQueue(
    Directory(p.join(temp.path, 'batches')),
    (slot, store, root) => SchedulingCoordinator(
      store,
      _FakeScheduler(),
      (_) async => true,
      _FakeRunner(),
    ),
  ),
  gate: Gate(() => 2),
  folderLock: AsyncMutex(),
  folderAccess: access,
  library: library,
  catalog: Catalog(),
  pages: ChapterPages(
    Directory(p.join(temp.path, 'reader')),
    copyDocument:
        copyDocument ??
        (_, path) async => File(path).writeAsBytesSync(_validPng),
    renderPdf: (_, _) async => [],
  ),
  localLibrary:
      localLibrary ??
      LocalLibrary(
        list: (tree, folder) async =>
            access.list(tree, folder ?? access.rootId(tree)),
        copyDocument: (_, _) async {},
        coverCache: Directory(p.join(temp.path, 'local-covers')),
      ),
  hasFolderAccess: (_) async => true,
  pickFolder: () async => null,
  pickImage: pickImage ?? () async => null,
  coverDirectory: Directory(p.join(temp.path, 'files', 'covers')),
  saveCoverToDownloads: (_, _) async => 'Downloads/cover.jpg',
  imageBounds: (_) async => (width: 2, height: 2),
  requestNotifications: () async => true,
  renameDocument: (_, _) async => null,
  deleteDocument: (_) async {},
  pageSizes: (paths) async => [
    for (final _ in paths) (ratio: 0.5, sourceWidth: 0, sourceHeight: 0),
  ],
);

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist-folders'));
  tearDown(() => temp.deleteSync(recursive: true));

  test('downloaded story rename changes the folder and relinks rekeyed chapter documents', () async {
    final access = _FakeFolderAccess();
    final tree = access.addTree('Old Folder');
    final root = access.rootId(tree);
    final one = access.addFile(tree, root, 'Chapter 001.cbz', [1, 2, 3]);
    final two = access.addFile(tree, root, 'Chapter 002.cbz', [4, 5]);
    final oldOneUri = access.uriOf(one.id);
    final oldTwoUri = access.uriOf(two.id);
    const url = 'https://go-manga.com/story';
    const c1 = 'https://go-manga.com/c1';
    const c2 = 'https://go-manga.com/c2';
    final library = Library(File(p.join(temp.path, 'library.json')));
    final series =
        Series(
            url: url,
            title: 'Old Folder',
            chapters: const [
              MangaChapter(title: 'Chapter 1', url: c1),
              MangaChapter(title: 'Chapter 2', url: c2),
            ],
            folders: [SeriesFolder(treeUri: tree)],
            downloads: {
              c1: (uri: oldOneUri, name: one.name),
              c2: (uri: oldTwoUri, name: two.name),
            },
          )
          ..pages[c1] = 7
          ..read.add(c1)
          ..lastChapterUrl = c1;
    library.series[url] = series;
    final controller = _controller(temp, library, access);
    addTearDown(controller.dispose);

    expect(
      await controller.renameSeries(series, '  New Folder  '),
      isTrue,
      reason: controller.problem,
    );
    expect(controller.problem, isNull);
    expect(
      access.nodes.values.where((it) => it.parent == null).single.name,
      'New Folder',
    );
    final newFolder = series.folders.single;
    expect(newFolder.name, 'New Folder');
    expect(newFolder.treeUri, isNot(tree));
    expect(access.root(newFolder.treeUri), completion(isNotNull));
    final newRoot = access.rootId(newFolder.treeUri);
    for (final chapter in [c1, c2]) {
      final entry = series.downloads[chapter]!;
      final node = access.nodeNamed(newRoot, entry.name);
      expect(entry.uri, access.uriOf(node.id));
    }
    expect(series.downloads[c1]!.uri, isNot(oldOneUri));
    expect(series.title, 'New Folder');
    expect(series.pages, {c1: 7});
    expect(series.read, {c1});
    expect(series.lastChapterUrl, c1);

    await library.flush();
    final reopened = Library(File(p.join(temp.path, 'library.json')));
    expect(reopened.series[url]!.folders.single.treeUri, newFolder.treeUri);
    expect(reopened.series[url]!.folders.single.name, 'New Folder');
    expect(reopened.series[url]!.downloads[c1]!.uri, series.downloads[c1]!.uri);

    // A historical completed manifest must not re-point a relinked chapter.
    final rec = BatchChapterRecord(
      title: 'Chapter 1',
      url: c1,
      state: ChapterRunState.complete,
      publishedUri: oldOneUri,
      publishedName: one.name,
      publishedLength: 3,
      publishedSha256: 'a' * 64,
    );
    final manifest = BatchManifest(
      batchId: 'old',
      storyUrl: url,
      storyName: 'Old Folder',
      outputFormat: 'CBZ',
      destinationUri: tree,
      state: BatchState.complete,
      ownsActiveSlot: false,
      schedulerBranch: SchedulerBranch.uidt,
      schedulerIdentity: 'i',
      scheduleAttempts: 1,
      chapters: [rec],
    );
    final before = series.downloads[c1]!.uri;
    library.absorb([manifest]);
    expect(series.downloads[c1]!.uri, before);
    expect(series.folders, hasLength(1));
    expect(series.folders.single.treeUri, newFolder.treeUri);
  });

  test('provider-disambiguated folder name is reverted and the rebound tree is kept', () async {
    final access = _FakeFolderAccess();
    final oldTree = access.addTree('Old Folder');
    access.addTree('Taken');
    final chapter = access.addFile(
      oldTree,
      access.rootId(oldTree),
      'Chapter 001.cbz',
      [1, 2],
    );
    final oldUri = access.uriOf(chapter.id);
    const url = 'https://go-manga.com/story';
    const c1 = 'https://go-manga.com/c1';
    final library = Library(File(p.join(temp.path, 'library.json')));
    final series = Series(
      url: url,
      title: 'Old Folder',
      chapters: const [MangaChapter(title: 'Chapter 1', url: c1)],
      folders: [SeriesFolder(treeUri: oldTree)],
      downloads: {c1: (uri: oldUri, name: chapter.name)},
    )..pages[c1] = 3;
    library.series[url] = series;
    final controller = _controller(temp, library, access);
    addTearDown(controller.dispose);
    access.autoDisambiguate = true;

    expect(await controller.renameSeries(series, 'Taken'), isFalse);
    expect(controller.problem, contains('already in use'));
    expect(series.title, 'Old Folder');
    expect(series.customTitle, isNull);
    expect(series.folders, hasLength(1));
    expect(series.folders.single.name, 'Old Folder');
    expect(series.folders.single.treeUri, isNot(oldTree));
    final newRoot = access.rootId(series.folders.single.treeUri);
    expect(access.nodes[newRoot]!.name, 'Old Folder');
    final relinked = access.nodeNamed(newRoot, 'Chapter 001.cbz');
    expect(series.downloads[c1]!.uri, access.uriOf(relinked.id));
    expect(series.downloads[c1]!.uri, isNot(oldUri));
    expect(series.pages, {c1: 3});
    expect(
      access.nodes.values
          .where((it) => it.parent == null)
          .map((it) => it.name)
          .toSet(),
      {'Old Folder', 'Taken'},
    );
  });

  test(
    'rename collision refuses the move and leaves title and folder unchanged',
    () async {
      final access = _FakeFolderAccess();
      final tree = access.addTree('Old Folder');
      access.addTree('Taken');
      final root = access.rootId(tree);
      final chapter = access.addFile(tree, root, 'Chapter 001.cbz', [1]);
      const url = 'https://go-manga.com/story';
      const c1 = 'https://go-manga.com/c1';
      final library = Library(File(p.join(temp.path, 'library.json')));
      final series = Series(
        url: url,
        title: 'Old Folder',
        chapters: const [MangaChapter(title: 'Chapter 1', url: c1)],
        folders: [SeriesFolder(treeUri: tree)],
        downloads: {c1: (uri: access.uriOf(chapter.id), name: chapter.name)},
      );
      library.series[url] = series;
      final controller = _controller(temp, library, access);
      addTearDown(controller.dispose);

      expect(await controller.renameSeries(series, 'Taken'), isFalse);
      expect(controller.problem, contains('could not be renamed'));
      expect(series.title, 'Old Folder');
      expect(series.customTitle, isNull);
      expect(series.folders.single.name, 'Old Folder');
      expect(series.folders.single.treeUri, tree);
      expect(access.nodes[access.rootId(tree)]!.name, 'Old Folder');
    },
  );

  test(
    'shared folder refuses physical rename and folder cover changes',
    () async {
      final access = _FakeFolderAccess();
      final tree = access.addTree('Shared Folder');
      final root = access.rootId(tree);
      final chapter = access.addFile(tree, root, 'Chapter 001.cbz', [1]);
      final cover = access.addFile(tree, root, 'cover.jpg', [9, 8, 7]);
      final library = Library(File(p.join(temp.path, 'library.json')));
      const firstUrl = 'https://go-manga.com/first';
      const secondUrl = 'https://go-manga.com/second';
      final first = Series(
        url: firstUrl,
        title: 'Shared Folder',
        folders: [SeriesFolder(treeUri: tree)],
        downloads: {
          'first': (uri: access.uriOf(chapter.id), name: chapter.name),
        },
      );
      final second = Series(
        url: secondUrl,
        title: 'Second Story',
        folders: [SeriesFolder(treeUri: tree)],
      );
      library.series[firstUrl] = first;
      library.series[secondUrl] = second;
      final controller = _controller(
        temp,
        library,
        access,
        pickImage: () async =>
            (uri: 'content://picker/1', name: 'new.png', mime: 'image/png'),
      );
      addTearDown(controller.dispose);

      expect(await controller.renameSeries(first, 'Moved'), isFalse);
      expect(controller.problem, contains('shared with another story'));
      expect(access.nodes[access.rootId(tree)]!.name, 'Shared Folder');
      expect(first.title, 'Shared Folder');

      expect(await controller.chooseCover(first), isFalse);
      expect(controller.problem, contains('shared with another story'));
      expect(access.nodeNamed(root, 'cover.jpg').bytes, [9, 8, 7]);
      expect(first.customCoverPath, isNull);
      expect(access.children(root).map((it) => it.name), [
        'Chapter 001.cbz',
        'cover.jpg',
      ]);
      expect(cover.bytes, [9, 8, 7]);
    },
  );

  test('local story rename changes the real folder and keeps progress across the rescan', () async {
    final access = _FakeFolderAccess();
    final tree = access.addTree('Local Library');
    final root = access.rootId(tree);
    final folder = access.addFolder(tree, root, 'Old Local');
    access.addFile(tree, folder.id, 'Chapter 001.cbz', [1, 2]);
    access.addFile(tree, folder.id, 'cover.jpg', [3, 4]);
    final library = Library(File(p.join(temp.path, 'library.json')))
      ..localFolderUri = tree
      ..localFolderName = 'Local Library';
    LocalLibrary local() => LocalLibrary(
      list: (tree, parent) async =>
          access.list(tree, parent ?? access.rootId(tree)),
      copyDocument: (_, _) async {},
      coverCache: Directory(p.join(temp.path, 'local-covers')),
    );
    await library.replaceLocalSeries(await local().scan(tree));
    final oldFolderId = folder.id;
    final initial = library.series.values.single;
    final oldChapter = initial.chapters.single.url;
    initial.pages[oldChapter] = 12;
    initial.read.add(oldChapter);
    initial.lastChapterUrl = oldChapter;
    final controller = _controller(
      temp,
      library,
      access,
      localLibrary: local(),
    );
    addTearDown(controller.dispose);

    expect(
      await controller.renameSeries(initial, 'New Local'),
      isTrue,
      reason: controller.problem,
    );
    expect(controller.problem, isNull);
    expect(library.series.values, hasLength(1));
    final renamed = library.series.values.single;
    expect(renamed.title, 'New Local');
    expect(renamed.folders.single.name, 'New Local');
    expect(renamed.folders.single.id, isNot(oldFolderId));
    expect(access.nodes[renamed.folders.single.id]!.name, 'New Local');
    final newChapter = renamed.chapters.single.url;
    expect(newChapter, isNot(oldChapter));
    expect(renamed.pages, {newChapter: 12});
    expect(renamed.read, {newChapter});
    expect(renamed.lastChapterUrl, newChapter);
    expect(
      renamed.downloads[newChapter]!.uri,
      access.uriOf(
        access.nodeNamed(renamed.folders.single.id, 'Chapter 001.cbz').id,
      ),
    );
    expect(library.localFolderAliases, isEmpty);
  });

  test(
    'folder cover writes a real JPEG cover.jpg and removes stale cover aliases',
    () async {
      final access = _FakeFolderAccess();
      final tree = access.addTree('Story Folder');
      final root = access.rootId(tree);
      final chapter = access.addFile(tree, root, 'Chapter 001.cbz', [1]);
      access.addFile(tree, root, 'cover.jpg', [1, 2, 3]);
      access.addFile(tree, root, 'cover.png', [4, 5]);
      access.addFile(tree, root, 'page.png', [
        6,
        7,
      ]); // Unrelated image must survive.
      const url = 'https://go-manga.com/story';
      const c1 = 'https://go-manga.com/c1';
      final library = Library(File(p.join(temp.path, 'library.json')));
      final series = Series(
        url: url,
        title: 'Story Folder',
        folders: [SeriesFolder(treeUri: tree)],
        downloads: {c1: (uri: access.uriOf(chapter.id), name: chapter.name)},
      );
      library.series[url] = series;
      final controller = _controller(
        temp,
        library,
        access,
        pickImage: () async =>
            (uri: 'content://picker/1', name: 'chosen.png', mime: 'image/png'),
      );
      addTearDown(controller.dispose);

      expect(
        await controller.chooseCover(series),
        isTrue,
        reason: controller.problem,
      );
      expect(controller.problem, isNull);
      final coverNode = access.nodeNamed(root, 'cover.jpg');
      final bytes = coverNode.bytes!;
      expect(bytes.take(2), [0xFF, 0xD8]);
      final decoded = img.decodeJpg(bytes);
      expect(decoded, isNotNull);
      expect(decoded!.width, 2);
      expect(decoded.height, 2);
      expect(access.children(root).map((it) => it.name).toList()..sort(), [
        'Chapter 001.cbz',
        'cover.jpg',
        'page.png',
      ]);
      expect(series.customCoverPath, endsWith('.jpg'));
      expect(File(series.customCoverPath!).readAsBytesSync(), bytes);
      expect(series.hasCustomCover, isTrue);

      await library.flush();
      expect(
        Library(File(p.join(temp.path, 'library.json')))
            .series[url]!
            .customCoverPath,
        series.customCoverPath,
      );
    },
  );

  test('failed cover.jpg replacement restores the old cover and leaves no temporary files', () async {
    final access = _FakeFolderAccess();
    final tree = access.addTree('Story Folder');
    final root = access.rootId(tree);
    final oldCover = access.addFile(tree, root, 'cover.jpg', [1, 2, 3, 4]);
    access.addFile(tree, root, 'cover.png', [5, 6]);
    const url = 'https://go-manga.com/story';
    final library = Library(File(p.join(temp.path, 'library.json')));
    final series = Series(
      url: url,
      title: 'Story Folder',
      folders: [SeriesFolder(treeUri: tree)],
    );
    library.series[url] = series;
    final controller = _controller(
      temp,
      library,
      access,
      pickImage: () async =>
          (uri: 'content://picker/1', name: 'chosen.png', mime: 'image/png'),
    );
    addTearDown(controller.dispose);
    access.failRenameFromPrefix = '.panelist-cover-tmp';

    expect(await controller.chooseCover(series), isFalse);
    expect(controller.problem, contains('cover.jpg could not be replaced'));
    expect(series.customCoverPath, isNull);
    expect(access.nodeNamed(root, 'cover.jpg').bytes, [1, 2, 3, 4]);
    expect(oldCover.bytes, [1, 2, 3, 4]);
    expect(access.nodeNamed(root, 'cover.png').bytes, [5, 6]);
    expect(access.children(root).map((it) => it.name).toList()..sort(), [
      'cover.jpg',
      'cover.png',
    ]);
    final covers = Directory(p.join(temp.path, 'files', 'covers'));
    expect(covers.existsSync() ? covers.listSync() : const [], isEmpty);
  });
}
