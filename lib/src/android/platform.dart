import 'dart:io';

import 'package:flutter/services.dart';

import '../adapters.dart';
import '../batch_model.dart';
import '../chapter_packager.dart';
import '../compression.dart';
import '../failures.dart';
import '../library/library_folders.dart';
import '../publication.dart';
import '../random_id.dart';
import '../scheduling.dart';

const _platform = MethodChannel('panelist/platform');
const _adapter = MethodChannel('panelist/adapter');

typedef PlatformInfo = ({
  int sdkInt,
  String batchRoot,
  String libraryPath,
  String cacheRoot,
  String? userAgent,
  int totalMem,
  bool isLowRamDevice,
  int memoryClass,
  String appVersion,
});
typedef PickedFolder = ({String uri, String name});
typedef PickedImage = ({String uri, String name, String? mime});

/// Calls into the Kotlin bridge. Native errors surface as [IoFailure].
Future<T?> _call<T>(String method, [Map<String, Object?>? arguments]) async {
  try {
    return await _platform.invokeMethod<T>(method, arguments);
  } on PlatformException catch (failure) {
    final message = failure.message ?? failure.code;
    if (failure.code == 'folder-access') throw FolderAccessException(message);
    throw IoFailure(message, failure);
  }
}

Future<PlatformInfo> platformInfo() async {
  final info = (await _call<Map<Object?, Object?>>('info'))!;
  return (
    sdkInt: info['sdkInt'] as int,
    batchRoot: info['batchRoot'] as String,
    libraryPath: info['libraryPath'] as String,
    cacheRoot: info['cacheRoot'] as String,
    userAgent: info['userAgent'] as String?,
    totalMem: info['totalMem'] as int? ?? 0,
    isLowRamDevice: info['isLowRamDevice'] as bool? ?? false,
    memoryClass: info['memoryClass'] as int? ?? 0,
    appVersion: info['appVersion'] as String? ?? '0.2.12 (23)',
  );
}

Future<PickedFolder?> pickFolder() async {
  final folder = await _call<Map<Object?, Object?>>('pickFolder');
  return folder == null
      ? null
      : (uri: folder['uri'] as String, name: folder['name'] as String);
}

Future<PickedImage?> pickImage() async {
  final image = await _call<Map<Object?, Object?>>('pickImage');
  return image == null
      ? null
      : (
          uri: image['uri'] as String,
          name: image['name'] as String,
          mime: image['mime'] as String?,
        );
}

/// Saves a cover image into the device's Downloads folder and returns its location.
Future<String> saveCoverToDownloads(String sourcePath, String fileName) async {
  final saved = await _call<String>('saveCover', {
    'path': sourcePath,
    'name': fileName,
  });
  if (saved == null || saved.isEmpty)
    throw const IoFailure('The cover could not be saved.');
  return saved;
}

/// True when notifications may be shown.
Future<bool> requestNotificationPermission() async =>
    await _call<bool>('requestNotifications') ?? false;

/// Renames a document the app has write access to; returns its new uri and name.
Future<({String uri, String name})?> renameDocument(
  String uri,
  String newName,
) async {
  final document = await _call<Map<Object?, Object?>>('rename', {
    'uri': uri,
    'name': newName,
  });
  if (document == null) return null;
  return (uri: document['uri'] as String, name: document['name'] as String);
}

Future<bool> hasFolderAccess(String uri) async =>
    await _call<bool>('hasFolderAccess', {'uri': uri}) ?? false;

Future<void> reportProgress(int slot, String batchId, String text) =>
    _call<void>('notify', {'slot': slot, 'batchId': batchId, 'text': text});

Future<void> copyDocument(String uri, String path) =>
    _call<void>('copyDocument', {'uri': uri, 'path': path});

/// Reads image dimensions for a whole chapter in one platform call.
Future<List<({int width, int height})>> boundsList(List<String> paths) async {
  if (paths.isEmpty) return const [];
  final result = await _call<List<Object?>>('boundsList', {'paths': paths});
  if (result == null || result.length != paths.length) {
    return List.filled(paths.length, (width: 0, height: 0));
  }
  return [
    for (final item in result)
      () {
        final size = item! as Map<Object?, Object?>;
        return (
          width: size['width'] as int? ?? 0,
          height: size['height'] as int? ?? 0,
        );
      }(),
  ];
}

Future<List<String>> renderPdf(String path, String target) async =>
    (await _call<List<Object?>>('renderPdf', {
      'path': path,
      'target': target,
    }))!.cast<String>();

Future<void> deleteDocument(String uri) => _call<void>('delete', {'uri': uri});

/// Direct children of [documentId] inside [treeUri].
Future<List<SafDocument>> listChildren(
  String treeUri,
  String documentId,
) async => [
  for (final item in (await _call<List<Object?>>('listChildren', {
    'tree': treeUri,
    'documentId': documentId,
  }))!)
    SafDocument.fromJson(item! as Map),
];

/// Root document of a chosen Storage Access Framework tree.
Future<SafDocument?> folderRoot(String treeUri) async {
  final document = await _call<Map<Object?, Object?>>('folderRoot', {
    'tree': treeUri,
  });
  return document == null ? null : SafDocument.fromJson(document);
}

/// Renames the folder that is the root of [treeUri], returning a rebound tree.
Future<RenamedFolder?> renameRootFolder(String treeUri, String name) async {
  final folder = await _call<Map<Object?, Object?>>('renameRoot', {
    'tree': treeUri,
    'name': name,
  });
  if (folder == null) return null;
  return (
    treeUri: folder['treeUri'] as String,
    uri: folder['uri'] as String,
    id: folder['id'] as String,
    name: folder['name'] as String,
  );
}

/// Creates a child folder under [treeUri].
///
/// Returns a tree-scoped document URI covered by the parent tree's persisted
/// grant; no separate persistable permission is needed for the child.
Future<RenamedFolder?> createFolderInTree(
  String treeUri,
  String name,
) async {
  final folder = await _call<Map<Object?, Object?>>('createFolder', {
    'tree': treeUri,
    'name': name,
  });
  if (folder == null) return null;
  return (
    treeUri: folder['treeUri'] as String,
    uri: folder['uri'] as String,
    id: folder['id'] as String,
    name: folder['name'] as String,
  );
}

/// Opens a chosen tree folder in the system file manager where supported.
Future<bool> openFolderInSystem(String treeUri) async =>
    await _call<bool>('openFolder', {'tree': treeUri}) ?? false;

Future<SafDocument?> createChild(
  String treeUri,
  String parentId,
  String name,
  String mimeType,
) async {
  final document = await _call<Map<Object?, Object?>>('createChild', {
    'tree': treeUri,
    'parentId': parentId,
    'name': name,
    'mime': mimeType,
  });
  return document == null ? null : SafDocument.fromJson(document);
}

Future<void> writeDocument(String documentUri, String sourcePath) =>
    _call<void>('writeDocument', {'uri': documentUri, 'path': sourcePath});

class AndroidLibraryFolderAccess
    implements LibraryFolderAccess, LibraryFolderCreator, LibraryFolderOpener {
  const AndroidLibraryFolderAccess();

  @override
  Future<SafDocument?> root(String treeUri) => folderRoot(treeUri);

  @override
  Future<RenamedFolder?> renameRoot(String treeUri, String name) =>
      renameRootFolder(treeUri, name);

  @override
  Future<RenamedFolder?> createFolder(String parentTreeUri, String name) =>
      createFolderInTree(parentTreeUri, name);

  @override
  Future<bool> openFolder(String treeUri) => openFolderInSystem(treeUri);

  @override
  Future<List<SafDocument>> list(String treeUri, String folderId) =>
      listChildren(treeUri, folderId);

  @override
  Future<SafDocument?> create(
    String treeUri,
    String parentId,
    String name,
    String mimeType,
  ) => createChild(treeUri, parentId, name, mimeType);

  @override
  Future<void> write(String documentUri, String sourcePath) =>
      writeDocument(documentUri, sourcePath);

  @override
  Future<SafDocument?> rename(String documentUri, String name) async {
    final document = await _call<Map<Object?, Object?>>('rename', {
      'uri': documentUri,
      'name': name,
    });
    return document == null ? null : SafDocument.fromJson(document);
  }

  @override
  Future<bool> delete(String documentUri) async =>
      await _call<bool>('delete', {'uri': documentUri}) ?? false;
}

/// Routes scheduler callbacks to [adapters], then tells native code it may send them.
Future<void> serveScheduler(SchedulerAdapters adapters) async {
  _adapter.setMethodCallHandler((call) async {
    final arguments = (call.arguments as Map).cast<String, Object?>();
    final batchId = arguments['batchId'] as String;
    switch (call.method) {
      case 'runWork':
        return (await adapters.runWork(
          arguments['slot'] as int,
          batchId,
          arguments['identity'] as String,
        )).name;
      case 'runJob':
        final invocation = arguments['invocation'] as int;
        return adapters.runJob(
          arguments['slot'] as int,
          batchId,
          arguments['identity'] as String?,
          onRescheduleIfStopped: (value) => _call<void>('jobState', {
            'invocation': invocation,
            'reschedule': value,
          }),
        );
      case 'stop':
        adapters.stop(batchId);
      case 'cancel':
        await adapters.cancel(batchId);
    }
    return null;
  });
  await _call<void>('ready');
}

class AndroidSchedulingBackend implements SchedulingBackend {
  AndroidSchedulingBackend(this.sdkInt, this.slot, this._wifiOnly);

  final int slot;
  final bool Function() _wifiOnly;

  @override
  final int sdkInt;

  @override
  String newIdentity(SchedulerBranch branch, String batchId) =>
      branch == SchedulerBranch.uidt
      ? 'job:${uidtJobId + slot}:$batchId'
      : randomUuid();

  Map<String, Object?> _arguments(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) => {
    'branch': branch.wireName,
    'identity': identity,
    'batchId': batchId,
    'slot': slot,
    'wifiOnly': _wifiOnly(),
  };

  @override
  Future<bool> submit(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) async =>
      await _call<bool>('submit', _arguments(branch, identity, batchId)) ??
      false;

  @override
  Future<SchedulerObservation> query(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) async {
    final result = (await _call<Map<Object?, Object?>>(
      'query',
      _arguments(branch, identity, batchId),
    ))!;
    final detail = result['detail'] as String?;
    return switch (result['kind']) {
      'unfinished' => const ExactUnfinished(),
      'terminal' => ExactTerminal(detail!),
      'different' => DifferentIdentity(detail!),
      _ => const Absent(),
    };
  }

  @override
  Future<void> cancel(
    SchedulerBranch branch,
    String identity,
    String batchId,
  ) => _call<void>('cancelScheduled', _arguments(branch, identity, batchId));
}

/// The chosen Storage Access Framework folder.
class AndroidSafDocumentTree implements SafDocumentTree {
  AndroidSafDocumentTree(this.treeUri);

  final String treeUri;

  static SafDocument? _document(Map<Object?, Object?>? json) =>
      json == null ? null : SafDocument.fromJson(json);

  @override
  Future<List<SafDocument>> list() async => [
    for (final item in (await _call<List<Object?>>('list', {'tree': treeUri}))!)
      SafDocument.fromJson(item! as Map),
  ];

  @override
  Future<SafDocument?> create(String name, String mimeType) async => _document(
    await _call<Map<Object?, Object?>>('create', {
      'tree': treeUri,
      'name': name,
      'mime': mimeType,
    }),
  );

  @override
  Future<DocumentSink?> openWrite(SafDocument document) async {
    final handle = await _call<int>('openWrite', {'uri': document.uri});
    return handle == null ? null : _Sink(handle);
  }

  @override
  Future<Stream<List<int>>?> openRead(SafDocument document) async {
    final handle = await _call<int>('openRead', {'uri': document.uri});
    return handle == null ? null : _read(handle);
  }

  static Stream<Uint8List> _read(int handle) async* {
    try {
      while (true) {
        final chunk = await _call<Uint8List>('read', {'handle': handle});
        if (chunk == null) break;
        yield chunk;
      }
    } finally {
      await _call<void>('closeStream', {'handle': handle});
    }
  }

  @override
  Future<SafDocument?> rename(SafDocument document, String name) async =>
      _document(
        await _call<Map<Object?, Object?>>('rename', {
          'uri': document.uri,
          'name': name,
        }),
      );

  @override
  Future<bool> delete(SafDocument document) async =>
      await _call<bool>('delete', {'uri': document.uri}) ?? false;
}

class _Sink implements DocumentSink {
  _Sink(this._handle);

  final int _handle;

  @override
  Future<void> add(Uint8List bytes) =>
      _call<void>('write', {'handle': _handle, 'bytes': bytes});

  @override
  Future<void> close() => _call<void>('closeStream', {'handle': _handle});
}

/// BitmapFactory and PdfDocument.
class AndroidPackagerBackend implements ChapterPackagerBackend {
  const AndroidPackagerBackend();

  @override
  Future<ImageBounds> bounds(File file) async {
    final size = (await _call<Map<Object?, Object?>>('bounds', {
      'path': file.path,
    }))!;
    return (width: size['width'] as int, height: size['height'] as int);
  }

  @override
  Future<DecodedPage?> decode(File file, int sampleSize) async {
    final page = await _call<Map<Object?, Object?>>('decode', {
      'path': file.path,
      'sample': sampleSize,
    });
    return page == null
        ? null
        : _Page(
            page['handle'] as int,
            page['width'] as int,
            page['height'] as int,
          );
  }

  @override
  Future<PdfSink> createPdf(File output) async =>
      _Pdf((await _call<int>('createPdf', {'path': output.path}))!);
}

/// Android's Bitmap WebP encoder, matching reCBZ2's lossy WebP defaults.
class AndroidWebPImageEncoder implements WebPImageEncoder {
  const AndroidWebPImageEncoder();

  @override
  Future<WebPDimensions> encodeWebp(
    File input,
    File output, {
    int quality = webpCompressionQuality,
  }) async {
    final size = (await _call<Map<Object?, Object?>>('encodeWebp', {
      'input': input.path,
      'output': output.path,
      'quality': quality,
    }))!;
    return (width: size['width'] as int, height: size['height'] as int);
  }
}

class _Page implements DecodedPage {
  _Page(this.handle, this.width, this.height);

  final int handle;
  @override
  final int width;
  @override
  final int height;

  @override
  Future<void> recycle() => _call<void>('recycle', {'handle': handle});
}

class _Pdf implements PdfSink {
  _Pdf(this._handle);

  final int _handle;

  @override
  Future<void> addPage(DecodedPage page) =>
      _call<void>('addPage', {'pdf': _handle, 'page': (page as _Page).handle});

  @override
  Future<void> finish() => _call<void>('finishPdf', {'pdf': _handle});

  @override
  Future<void> close() => _call<void>('closePdf', {'pdf': _handle});
}
