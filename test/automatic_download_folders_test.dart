import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:panelist/src/app_controller.dart';
import 'package:panelist/src/async_mutex.dart';
import 'package:panelist/src/batch_cancellation.dart';
import 'package:panelist/src/batch_model.dart';
import 'package:panelist/src/chapter.dart';
import 'package:panelist/src/cover_fetcher.dart';
import 'package:panelist/src/download_queue.dart';
import 'package:panelist/src/library/catalog.dart';
import 'package:panelist/src/library/chapter_pages.dart';
import 'package:panelist/src/library/library.dart';
import 'package:panelist/src/library/library_folders.dart';
import 'package:panelist/src/library/local_library.dart';
import 'package:panelist/src/library/story_folders.dart';
import 'package:panelist/src/manga_dex_language.dart';
import 'package:panelist/src/publication.dart';
import 'package:panelist/src/scheduling.dart';
import 'package:panelist/src/ui/app.dart';
import 'package:panelist/src/ui/series_screen.dart';
import 'package:panelist/src/ui/settings_screen.dart';
import 'package:path/path.dart' as p;

import 'support/fakes.dart';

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

/// In-memory SAF provider supporting persisted child trees for new folders.
class _FolderAccess
    implements LibraryFolderAccess, LibraryFolderCreator, LibraryFolderOpener {
  final nodes = <String, _Node>{};
  final trees = <String, String>{};
  var _sequence = 0;
  var openedTree = '';

  String _newId() => 'doc-${++_sequence}';
  String uriOf(String id) => 'content://docs/$id';
  String treeOfRoot(String id) => 'content://tree/$id';
  String rootId(String treeUri) => trees[treeUri]!;

  List<_Node> children(String parent) =>
      nodes.values.where((it) => it.parent == parent).toList();

  List<_Node> childFolders(String treeUri) =>
      children(rootId(treeUri)).where((it) => it.isDir).toList();

  _Node? childNamed(String treeUri, String name) =>
      children(rootId(treeUri)).where((it) => it.name == name).firstOrNull;

  SafDocument _doc(_Node node) => SafDocument(
    uri: uriOf(node.id),
    id: node.id,
    name: node.name,
    size: node.bytes?.length,
    metadata: {
      'mime_type': node.isDir
          ? storyFolderMimeType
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

  String addFolder(String treeUri, String parent, String name) {
    final node = _Node(_newId(), name, isDir: true, parent: parent);
    nodes[node.id] = node;
    final tree = treeOfRoot(node.id);
    trees[tree] = node.id;
    return tree;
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

  @override
  Future<SafDocument?> root(String treeUri) async {
    final id = trees[treeUri];
    return id == null ? null : _doc(nodes[id]!);
  }

  @override
  Future<List<SafDocument>> list(String treeUri, String folderId) async {
    if (!trees.containsKey(treeUri) || !nodes.containsKey(folderId)) {
      return const [];
    }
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
    final parent = node.parent!;
    if (children(parent).any(
      (it) => it.id != node.id && it.name.toLowerCase() == name.toLowerCase(),
    )) {
      return null;
    }
    _rekey(node, name);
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
        if (removed.contains(child.parent) && removed.add(child.id)) {
          grew = true;
        }
      }
    }
    nodes.removeWhere((id, _) => removed.contains(id));
    return true;
  }

  @override
  Future<RenamedFolder?> createFolder(
    String parentTreeUri,
    String name,
  ) async {
    final parentId = trees[parentTreeUri];
    if (parentId == null) return null;
    if (children(parentId).any(
      (it) => it.name.trim().toLowerCase() == name.trim().toLowerCase(),
    )) {
      return null;
    }
    final node = _Node(
      _newId(),
      name,
      isDir: true,
      parent: parentId,
    );
    nodes[node.id] = node;
    final tree = treeOfRoot(node.id);
    trees[tree] = node.id;
    return (
      treeUri: tree,
      uri: uriOf(node.id),
      id: node.id,
      name: node.name,
    );
  }

  @override
  Future<RenamedFolder?> renameRoot(String treeUri, String name) async {
    final id = trees[treeUri];
    if (id == null) return null;
    final root = nodes[id]!;
    if (root.parent != null &&
        children(root.parent!).any(
          (it) => it.id != root.id && it.name.toLowerCase() == name.toLowerCase(),
        )) {
      return null;
    }
    _rekey(root, name);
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
  Future<bool> openFolder(String treeUri) async {
    openedTree = treeUri;
    return true;
  }
}

class _FakeCatalog extends Catalog {
  _FakeCatalog(this.series);

  final Series series;

  @override
  Future<Series> fetch(
    String url, {
    MangaDexLanguage language = MangaDexLanguage.english,
  }) async => series;
}

AppController _controller(
  Directory temp,
  Library library,
  _FolderAccess access, {
  Future<({String uri, String name})?> Function()? pickFolder,
  CoverFetcher coverFetcher = const CoverFetcher(),
  Catalog? catalog,
  Future<bool> Function(String uri)? hasFolderAccess,
  bool includeFolderAccess = true,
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
  folderAccess: includeFolderAccess ? access : null,
  library: library,
  catalog: catalog ?? Catalog(),
  pages: ChapterPages(
    Directory(p.join(temp.path, 'reader')),
    copyDocument: (_, _) async {},
    renderPdf: (_, _) async => [],
  ),
  localLibrary: LocalLibrary(
    list: (tree, folder) async =>
        access.list(tree, folder ?? access.rootId(tree)),
    copyDocument: (_, _) async {},
    coverCache: Directory(p.join(temp.path, 'local-covers')),
  ),
  hasFolderAccess:
      hasFolderAccess ?? (uri) async => access.trees.containsKey(uri),
  pickFolder: pickFolder ?? () async => null,
  pickImage: () async => null,
  coverDirectory: Directory(p.join(temp.path, 'covers')),
  coverFetcher: coverFetcher,
  saveCoverToDownloads: (_, _) async => 'Downloads/cover.jpg',
  imageBounds: (_) async => (width: 2, height: 2),
  requestNotifications: () async => true,
  renameDocument: (_, _) async => null,
  deleteDocument: (_) async {},
  pageSizes: (paths) async => [
    for (final _ in paths) (ratio: 0.5, sourceWidth: 0, sourceHeight: 0),
  ],
);

final _validPng = Uint8List.fromList(
  img.encodePng(img.Image(width: 2, height: 2)),
);

CoverFetcher _jpegCover() => CoverFetcher(
  (_) => FakeConnection(
    200,
    headers: {'content-type': 'image/png'},
    body: _validPng,
  ),
);

Library _libraryWithMain(Directory temp, _FolderAccess access) {
  final main = access.addTree('Main Downloads');
  return Library(File(p.join(temp.path, 'library.json')))
    ..destinationUri = main
    ..destinationName = 'Main Downloads';
}

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('panelist-auto-folders'));
  tearDown(() => temp.deleteSync(recursive: true));

  group('folder naming and decisions', () {
    test('sanitizes invalid title characters and avoids collisions', () {
      expect(
        sanitizeDownloadFolderName('  Bad: name / with? chars*  '),
        'Bad name with chars',
      );
      expect(sanitizeDownloadFolderName('///'), 'Story');
      expect(
        uniqueDownloadFolderName('Story', ['story', 'Story (2)']),
        'Story (3)',
      );
      expect(isValidDownloadFolderName('Story: bad'), isFalse);
      expect(isValidDownloadFolderName('Story'), isTrue);
    });

    test('new story needs a choice; create folder writes JPEG cover and persists', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      const url = 'https://go-manga.com/story-a';
      final series = Series(
        url: url,
        title: 'Story A',
        coverUrl: 'https://go-manga.com/cover.png',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
        ],
      );
      library.series[url] = series;
      final controller = _controller(
        temp,
        library,
        access,
        coverFetcher: _jpegCover(),
      );
      addTearDown(controller.dispose);

      final decision = await controller.resolveStoryDownloadFolder(series);
      expect(decision, isNotNull);
      expect(decision!.needsChoice, isTrue);
      expect(decision.destination, isNull);

      final created = await controller.createStoryFolder(series);
      expect(created, isNotNull);
      final mainTree = library.destinationUri!;
      final folder = access.childNamed(mainTree, 'Story A')!;
      expect(folder.isDir, isTrue);
      expect(created!.uri, access.treeOfRoot(folder.id));

      final cover = access.childNamed(created.uri, 'cover.jpg');
      expect(cover, isNotNull);
      expect(cover!.bytes!.sublist(0, 3), [0xFF, 0xD8, 0xFF]);

      final reopened = Library(File(p.join(temp.path, 'library.json')));
      expect(reopened.series[url]!.downloadFolderTreeUri, created.uri);
      expect(reopened.series[url]!.useMainDownloadFolder, isFalse);

      final controller2 = _controller(
        temp,
        reopened,
        access,
        coverFetcher: _jpegCover(),
      );
      addTearDown(controller2.dispose);
      final again = await controller2.resolveStoryDownloadFolder(
        reopened.series[url]!,
      );
      expect(again!.needsChoice, isFalse);
      expect(again.destination!.uri, created.uri);
      expect(access.childFolders(mainTree).length, 1);
    });

    test('identical titles get distinct folders without overwriting', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      final one = Series(
        url: 'https://go-manga.com/one',
        title: 'Same / Title?',
        coverUrl: 'https://go-manga.com/one.png',
      );
      final two = Series(
        url: 'https://go-manga.com/two',
        title: 'Same / Title?',
        coverUrl: 'https://go-manga.com/two.png',
      );
      library.series[one.url] = one;
      library.series[two.url] = two;
      final controller = _controller(
        temp,
        library,
        access,
        coverFetcher: _jpegCover(),
      );
      addTearDown(controller.dispose);

      final first = await controller.createStoryFolder(one);
      final second = await controller.createStoryFolder(two);
      expect(first, isNotNull);
      expect(second, isNotNull);
      expect(first!.uri, isNot(second!.uri));
      final mainTree = library.destinationUri!;
      expect(
        access.childFolders(mainTree).map((it) => it.name).toSet(),
        {'Same Title', 'Same Title (2)'},
      );
      expect(library.series[one.url]!.downloadFolderTreeUri, first.uri);
      expect(library.series[two.url]!.downloadFolderTreeUri, second.uri);
    });

    test('use main folder persists and subsequent resolutions go straight there', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      const url = 'https://go-manga.com/story-main';
      final series = Series(url: url, title: 'Main Story');
      library.series[url] = series;
      final controller = _controller(temp, library, access);
      addTearDown(controller.dispose);

      final chosen = await controller.useMainFolderForStory(series);
      expect(chosen!.uri, library.destinationUri);
      final reopened = Library(File(p.join(temp.path, 'library.json')));
      expect(reopened.series[url]!.useMainDownloadFolder, isTrue);
      expect(reopened.series[url]!.downloadFolderTreeUri, isNull);

      final controller2 = _controller(temp, reopened, access);
      addTearDown(controller2.dispose);
      final decision = await controller2.resolveStoryDownloadFolder(
        reopened.series[url]!,
      );
      expect(decision!.needsChoice, isFalse);
      expect(decision.destination!.uri, library.destinationUri);
      expect(access.childFolders(library.destinationUri!).length, 0);
    });

    test('existing cover.jpg is never overwritten', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      final series = Series(
        url: 'https://go-manga.com/existing-cover',
        title: 'Existing Cover',
        coverUrl: 'https://go-manga.com/cover.png',
      );
      library.series[series.url] = series;
      final controller = _controller(
        temp,
        library,
        access,
        coverFetcher: _jpegCover(),
      );
      addTearDown(controller.dispose);

      final created = await controller.createStoryFolder(series);
      final cover = access.childNamed(created!.uri, 'cover.jpg')!;
      final original = Uint8List.fromList([1, 2, 3, 4]);
      cover.bytes = original;
      await controller.createStoryFolder(series);
      expect(access.childNamed(created.uri, 'cover.jpg')!.bytes, original);
      expect(access.childNamed(created.uri, 'cover.jpg')!.id, cover.id);
    });

    test('cover failure does not block folder creation and retries later', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      final series = Series(
        url: 'https://go-manga.com/no-cover',
        title: 'No Cover Yet',
        coverUrl: 'https://go-manga.com/cover.png',
      );
      library.series[series.url] = series;
      final failing = CoverFetcher(
        (_) => FakeConnection(
          500,
          headers: {'content-type': 'text/plain'},
          body: [1, 2, 3],
        ),
      );
      final controller = _controller(
        temp,
        library,
        access,
        coverFetcher: failing,
      );
      addTearDown(controller.dispose);

      final created = await controller.createStoryFolder(series);
      expect(created, isNotNull);
      expect(access.childNamed(created!.uri, 'cover.jpg'), isNull);

      final reopened = Library(File(p.join(temp.path, 'library.json')));
      final controller2 = _controller(
        temp,
        reopened,
        access,
        coverFetcher: _jpegCover(),
      );
      addTearDown(controller2.dispose);
      await controller2.resolveStoryDownloadFolder(reopened.series[series.url]!);
      final cover = access.childNamed(created.uri, 'cover.jpg');
      expect(cover, isNotNull);
      expect(cover!.bytes!.sublist(0, 3), [0xFF, 0xD8, 0xFF]);
    });

    test('renamed story keeps its stable ID folder association', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      final series = Series(
        url: 'https://go-manga.com/rename-me',
        title: 'Original Name',
        coverUrl: 'https://go-manga.com/cover.png',
      );
      library.series[series.url] = series;
      final controller = _controller(
        temp,
        library,
        access,
        coverFetcher: _jpegCover(),
      );
      addTearDown(controller.dispose);

      final created = await controller.createStoryFolder(series);
      expect(await controller.renameSeries(series, 'New Name'), isTrue);
      expect(series.customTitle, 'New Name');
      final next = await controller.resolveStoryDownloadFolder(series);
      expect(next!.needsChoice, isFalse);
      expect(next.destination!.uri, isNot(created!.uri));
      expect(next.destination!.name, 'New Name');
      expect(
        library.series[series.url]!.downloadFolderTreeUri,
        access.treeOfRoot(access.childNamed(library.destinationUri!, 'New Name')!.id),
      );
      expect(access.childFolders(library.destinationUri!).length, 1);
    });

    test('concurrent initialization creates one folder and reuses it', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      final series = Series(
        url: 'https://go-manga.com/concurrent',
        title: 'Concurrent Story',
        coverUrl: 'https://go-manga.com/cover.png',
      );
      library.series[series.url] = series;
      final controller = _controller(
        temp,
        library,
        access,
        coverFetcher: _jpegCover(),
      );
      addTearDown(controller.dispose);

      final results = await Future.wait([
        controller.createStoryFolder(series),
        controller.createStoryFolder(series),
        controller.createStoryFolder(series),
      ]);
      expect(results.every((it) => it != null), isTrue);
      expect(results.map((it) => it!.uri).toSet().length, 1);
      expect(access.childFolders(library.destinationUri!).length, 1);
    });

    test('download with Create Folder schedules into folder and writes cover', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      final series = Series(
        url: 'https://go-manga.com/download-create',
        title: 'Download Story',
        coverUrl: 'https://go-manga.com/cover.png',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
        ],
      );
      library.series[series.url] = series;
      final controller = _controller(
        temp,
        library,
        access,
        coverFetcher: _jpegCover(),
      );
      addTearDown(controller.dispose);

      final started = await controller.download(
        series,
        series.chapters,
        chooseStoryFolder: (_) async => StoryFolderAction.createFolder,
      );
      expect(started, isTrue);
      final folder = access.childNamed(library.destinationUri!, 'Download Story')!;
      final folderTree = access.treeOfRoot(folder.id);
      expect(controller.queue.readAll().single.destinationUri, folderTree);
      expect(access.childNamed(folderTree, 'cover.jpg'), isNotNull);
      expect(library.series[series.url]!.downloadFolderTreeUri, folderTree);
    });

    test('download with Use Main Folder schedules into main and remembers choice', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      final series = Series(
        url: 'https://go-manga.com/download-main',
        title: 'Main Story',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
        ],
      );
      library.series[series.url] = series;
      final controller = _controller(temp, library, access);
      addTearDown(controller.dispose);

      final started = await controller.download(
        series,
        series.chapters,
        chooseStoryFolder: (_) async => StoryFolderAction.useMainFolder,
      );
      expect(started, isTrue);
      expect(
        controller.queue.readAll().single.destinationUri,
        library.destinationUri,
      );
      expect(library.series[series.url]!.useMainDownloadFolder, isTrue);
      expect(access.childFolders(library.destinationUri!).length, 0);
    });

    test('cancelled organization dialog starts nothing', () async {
      final access = _FolderAccess();
      final library = _libraryWithMain(temp, access);
      final series = Series(
        url: 'https://go-manga.com/cancel-dialog',
        title: 'Cancel Story',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
        ],
      );
      library.series[series.url] = series;
      final controller = _controller(temp, library, access);
      addTearDown(controller.dispose);

      final started = await controller.download(
        series,
        series.chapters,
        chooseStoryFolder: (_) async => null,
      );
      expect(started, isFalse);
      expect(controller.queue.readAll(), isEmpty);
      expect(access.childFolders(library.destinationUri!).length, 0);
      expect(controller.problem, isNull);
    });
  });

  group('onboarding and storage settings', () {
    testWidgets('first launch shows onboarding and choosing existing folder opens Home', (
      tester,
    ) async {
      final access = _FolderAccess();
      final pickedTree = access.addTree('Existing Downloads');
      final library = Library(File(p.join(temp.path, 'library.json')));
      final controller = _controller(
        temp,
        library,
        access,
        pickFolder: () async => (
          uri: pickedTree,
          name: 'Existing Downloads',
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(home: PanelistRoot(controller: controller)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('storage-onboarding')), findsOneWidget);
      expect(find.text('Set up your Main Download Folder'), findsOneWidget);
      expect(find.byKey(const ValueKey('home')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('setup-choose-folder')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('home')), findsOneWidget);
      expect(library.destinationUri, pickedTree);
      expect(library.destinationName, 'Existing Downloads');
      expect(
        Library(File(p.join(temp.path, 'library.json'))).destinationUri,
        pickedTree,
      );
    });

    testWidgets('first launch can create a new main folder in a parent', (
      tester,
    ) async {
      final access = _FolderAccess();
      final parent = access.addTree('Parent');
      final library = Library(File(p.join(temp.path, 'library.json')));
      final controller = _controller(
        temp,
        library,
        access,
        pickFolder: () async => (uri: parent, name: 'Parent'),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(home: PanelistRoot(controller: controller)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('setup-create-folder')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'My Manga');
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();

      final created = access.childNamed(parent, 'My Manga');
      expect(created, isNotNull);
      expect(library.destinationName, 'My Manga');
      expect(library.destinationUri, access.treeOfRoot(created!.id));
      expect(access.trees.containsKey(library.destinationUri), isTrue);
      expect(find.byKey(const ValueKey('home')), findsOneWidget);
    });

    testWidgets('inaccessible stored folder prompts replacement without resetting it', (
      tester,
    ) async {
      final access = _FolderAccess();
      final replacement = access.addTree('Replacement');
      final library = Library(File(p.join(temp.path, 'library.json')))
        ..destinationUri = 'content://tree/revoked'
        ..destinationName = 'Old Folder';
      final controller = _controller(
        temp,
        library,
        access,
        pickFolder: () async => (uri: replacement, name: 'Replacement'),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(home: PanelistRoot(controller: controller)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('storage-onboarding')), findsOneWidget);
      expect(find.text('Set up your Main Download Folder'), findsOneWidget);
      expect(find.text('Old Folder'), findsOneWidget);
      expect(library.destinationUri, 'content://tree/revoked');

      await tester.tap(find.byKey(const ValueKey('setup-choose-folder')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home')), findsOneWidget);
      expect(library.destinationUri, replacement);
      expect(library.destinationName, 'Replacement');
    });

    testWidgets('cancelled onboarding picker leaves setup visible and unchanged', (
      tester,
    ) async {
      final access = _FolderAccess();
      final library = Library(File(p.join(temp.path, 'library.json')));
      final controller = _controller(temp, library, access);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(home: PanelistRoot(controller: controller)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('setup-choose-folder')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('storage-onboarding')), findsOneWidget);
      expect(library.destinationUri, isNull);
      expect(controller.problem, isNull);
    });

    testWidgets('Settings shows storage controls, changes folder and never moves downloads', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(430, 2200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final access = _FolderAccess();
      final oldMain = access.addTree('Old Main');
      final newMain = access.addTree('New Main');
      final library = Library(File(p.join(temp.path, 'library.json')))
        ..destinationUri = oldMain
        ..destinationName = 'Old Main';
      final series = Series(
        url: 'https://go-manga.com/settings-story',
        title: 'Settings Story',
        coverUrl: 'https://go-manga.com/cover.png',
      );
      final dedicatedTree = access.addFolder(
        oldMain,
        access.rootId(oldMain),
        'Settings Story',
      );
      final dedicatedRoot = access.rootId(dedicatedTree);
      final coverFile = access.addFile(
        dedicatedTree,
        dedicatedRoot,
        'cover.jpg',
        [0xFF, 0xD8, 0xFF, 0x01],
      );
      series
        ..downloadFolderTreeUri = dedicatedTree
        ..folders.add(
          SeriesFolder(
            treeUri: dedicatedTree,
            id: dedicatedRoot,
            uri: access.uriOf(dedicatedRoot),
            name: 'Settings Story',
          ),
        );
      final other = Series(
        url: 'https://go-manga.com/settings-main',
        title: 'Main Story',
        useMainDownloadFolder: true,
      );
      library.series[series.url] = series;
      library.series[other.url] = other;
      final controller = _controller(
        temp,
        library,
        access,
        pickFolder: () async => (uri: newMain, name: 'New Main'),
      );
      addTearDown(controller.dispose);
      final coverBytes = coverFile.bytes;

      await tester.pumpWidget(
        MaterialApp(home: SettingsScreen(controller)),
      );
      await tester.pump();

      expect(find.text('Main Download Folder'), findsOneWidget);
      expect(find.text('Change Main Download Folder'), findsOneWidget);
      expect(find.text('Validate folder access'), findsOneWidget);
      expect(find.text('Open folder'), findsOneWidget);

      await tester.tap(find.text('Change Main Download Folder'));
      await tester.pumpAndSettle();

      expect(library.destinationUri, newMain);
      expect(library.destinationName, 'New Main');
      expect(library.series[series.url]!.downloadFolderTreeUri, dedicatedTree);
      expect(access.childNamed(dedicatedTree, 'cover.jpg')!.bytes, coverBytes);
      expect(access.childNamed(oldMain, 'Settings Story'), isNotNull);
      expect(access.childNamed(newMain, 'Settings Story'), isNull);
      expect(library.series[other.url]!.useMainDownloadFolder, isTrue);

      await tester.tap(find.text('Open folder'));
      await tester.pump();
      expect(access.openedTree, newMain);
    });

    testWidgets('Settings cancellation keeps the current main folder', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(430, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final access = _FolderAccess();
      final oldMain = access.addTree('Old Main');
      final library = Library(File(p.join(temp.path, 'library.json')))
        ..destinationUri = oldMain
        ..destinationName = 'Old Main';
      final controller = _controller(temp, library, access);
      addTearDown(controller.dispose);
      await controller.validateStorage();

      await tester.pumpWidget(
        MaterialApp(home: SettingsScreen(controller)),
      );
      await tester.pump();
      await tester.tap(find.text('Change Main Download Folder'));
      await tester.pumpAndSettle();
      expect(library.destinationUri, oldMain);
      expect(library.destinationName, 'Old Main');
    });

    test('storage lost before download fails cleanly and keeps configuration', () async {
      final access = _FolderAccess();
      final main = access.addTree('Main Downloads');
      final library = Library(File(p.join(temp.path, 'library.json')))
        ..destinationUri = main
        ..destinationName = 'Main Downloads';
      final series = Series(
        url: 'https://go-manga.com/storage-lost',
        title: 'Storage Lost',
        chapters: const [
          MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
        ],
      );
      library.series[series.url] = series;
      final controller = _controller(
        temp,
        library,
        access,
        hasFolderAccess: (_) async => false,
        pickFolder: () async => null,
      );
      addTearDown(controller.dispose);

      final started = await controller.download(
        series,
        series.chapters,
        chooseStoryFolder: (_) async => StoryFolderAction.createFolder,
      );
      expect(started, isFalse);
      expect(controller.queue.readAll(), isEmpty);
      expect(controller.problem, contains('not accessible'));
      expect(library.destinationUri, main);
      expect(library.destinationName, 'Main Downloads');
      expect(controller.storageAccessible, isFalse);
      expect(controller.storageProblem, isNotNull);
    });

    test('creating a main folder refuses duplicate names and leaves config unset', () async {
      final access = _FolderAccess();
      final parent = access.addTree('Parent');
      access.addFolder(parent, access.rootId(parent), 'Taken');
      final library = Library(File(p.join(temp.path, 'library.json')));
      final controller = _controller(temp, library, access);
      addTearDown(controller.dispose);

      final created = await controller.createMainFolderInParent(parent, 'taken');
      expect(created, isFalse);
      expect(controller.problem, contains('already exists'));
      expect(library.destinationUri, isNull);
      expect(access.childFolders(parent).length, 1);
    });

    test('changing main rejects inaccessible folder and keeps old folder', () async {
      final access = _FolderAccess();
      final oldMain = access.addTree('Old Main');
      final library = Library(File(p.join(temp.path, 'library.json')))
        ..destinationUri = oldMain
        ..destinationName = 'Old Main';
      final controller = _controller(
        temp,
        library,
        access,
        pickFolder: () async => (
          uri: 'content://tree/missing',
          name: 'Missing',
        ),
      );
      addTearDown(controller.dispose);
      await controller.validateStorage();

      expect(await controller.chooseMainFolder(), isFalse);
      expect(controller.problem, contains('not accessible'));
      expect(library.destinationUri, oldMain);
      expect(library.destinationName, 'Old Main');
    });
  });

  testWidgets('series download asks the exact organization dialog before creating', (
    tester,
  ) async {
    final access = _FolderAccess();
    final library = _libraryWithMain(temp, access);
    final series = Series(
      url: 'https://go-manga.com/ui-story',
      title: 'UI Story',
      chapters: const [
        MangaChapter(title: 'Chapter 1', url: 'https://go-manga.com/c1'),
      ],
    );
    library.series[series.url] = series;
    final controller = _controller(
      temp,
      library,
      access,
      catalog: _FakeCatalog(series),
    );
    addTearDown(controller.dispose);
    await controller.validateStorage();

    await tester.pumpWidget(
      MaterialApp(home: SeriesScreen(controller, series.url)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Chapter 1'));
    await tester.pump();
    await tester.tap(find.text('Download 1'));
    await tester.pumpAndSettle();

    expect(find.text('Organize your download?'), findsOneWidget);
    expect(
      find.text('Would you like to create a dedicated folder for this story?'),
      findsOneWidget,
    );
    expect(find.text('Create Folder'), findsOneWidget);
    expect(find.text('Use Main Folder'), findsOneWidget);
    expect(controller.queue.readAll(), isEmpty);

    await tester.tap(find.text('Create Folder'));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 400)),
    );
    await tester.pumpAndSettle();

    final folder = access.childNamed(library.destinationUri!, 'UI Story');
    expect(folder, isNotNull);
    final folderTree = access.treeOfRoot(folder!.id);
    expect(controller.queue.readAll().single.destinationUri, folderTree);
  });
}
