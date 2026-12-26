import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:panelist/src/chapter_packager.dart';
import 'package:panelist/src/compression.dart';
import 'package:panelist/src/http_transport.dart';
import 'package:panelist/src/publication.dart';

/// 2x2 PNG.
final pngBytes = Uint8List.fromList([
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52, //
  0x00,
  0x00,
  0x00,
  0x02,
  0x00,
  0x00,
  0x00,
  0x02,
  0x08,
  0x02,
  0x00,
  0x00,
  0x00,
  0xFD,
  0xD4,
  0x9A,
  0x73,
  0x00,
  0x00,
  0x00,
  0x12,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0xF8,
  0xCF,
  0xC0,
  0xF0,
  0x1F,
  0x0C,
  0x80,
  0x34,
  0x10,
  0x30,
  0x00,
  0x00,
  0x47,
  0xCA,
  0x07,
  0xF9,
  0x9D,
  0x8E,
  0x7E,
  0xF5,
  0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

Future<HttpServer> serve(Future<void> Function(HttpRequest) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    try {
      await handler(request);
    } catch (_) {
      // Clients may disconnect mid-response.
    }
  });
  return server;
}

String urlOf(HttpServer server, String path) => 'http://127.0.0.1:${server.port}$path';

Future<void> respond(HttpRequest request, int status, String type, List<int> body) async {
  request.response
    ..statusCode = status
    ..headers.set('content-type', type)
    ..contentLength = body.length
    ..add(body);
  await request.response.close();
}

Uri localOnly(String value) {
  final uri = Uri.parse(value);
  if (uri.host != '127.0.0.1') throw ArgumentError('blocked target');
  return uri;
}

/// Canned exchange for hosts that must not be contacted.
class FakeConnection implements HttpConnection {
  FakeConnection(this.status, {this.headers = const {}, List<int> body = const [], this.declaredLength})
    : _body = [body];

  final int status;
  final Map<String, String> headers;
  final int? declaredLength;
  final List<List<int>> _body;
  var disconnected = false;
  final sentHeaders = <String, String>{};

  @override
  Future<int> send({
    String method = 'GET',
    Map<String, String> headers = const {},
    List<int>? body,
    Duration connectTimeout = Duration.zero,
    Duration readTimeout = Duration.zero,
  }) async {
    sentHeaders.addAll(headers);
    return status;
  }

  @override
  String? header(String name) => headers[name.toLowerCase()];

  @override
  int get contentLength => declaredLength ?? _body.fold(0, (sum, it) => sum + it.length);

  @override
  Future<Uint8List?> read() async => _body.isEmpty ? null : Uint8List.fromList(_body.removeAt(0));

  @override
  void disconnect() => disconnected = true;
}

class _Node {
  _Node(this.id, this.name, this.bytes);

  final String id;
  String name;
  Uint8List bytes;
  var hidden = false;
}

/// In-memory provider with switchable misbehaviour.
class FakeTree implements SafDocumentTree {
  final _nodes = <String, _Node>{};
  var _next = 0;
  final originalIds = <String>{};
  final touchedPreexisting = <String>{};
  var createCount = 0;
  var writeCount = 0;
  var renameCount = 0;

  var renameChangesId = false;
  var corruptOnClose = false;
  var failWrite = false;
  var failFirstPartialWrite = false;
  var failDelete = false;
  var failPartialDelete = false;
  var refuseCollisionRename = false;
  var failAfterRename = false;
  var returnPreexistingOnCreate = false;
  String? wrongRenameName;
  String? mutateOnCreate;
  Future<void> Function(String name)? onCreate;

  SafDocument seed(String name, List<int> bytes) {
    final node = _Node('id${++_next}', name, Uint8List.fromList(bytes));
    originalIds.add(node.id);
    _nodes[node.id] = node;
    return _doc(node);
  }

  SafDocument _doc(_Node node) =>
      SafDocument(uri: 'content://fake/${node.id}', id: node.id, name: node.name, size: node.bytes.length);

  List<SafDocument> get documents => [
    for (final node in _nodes.values)
      if (!node.hidden) _doc(node),
  ];

  Uint8List bytesOf(SafDocument document) => _nodes[document.id]!.bytes;

  _Node _owned(SafDocument document) {
    final node = _nodes[document.id] ?? (throw StateError('missing'));
    if (originalIds.contains(document.id)) touchedPreexisting.add(document.uri);
    return node;
  }

  @override
  Future<List<SafDocument>> list() async => documents;

  @override
  Future<SafDocument?> create(String name, String mimeType) async {
    createCount++;
    await onCreate?.call(name);
    if (returnPreexistingOnCreate) return documents.firstOrNull;
    if (mutateOnCreate == 'hide') _nodes.values.first.hidden = true;
    if (mutateOnCreate == 'replace') _nodes.values.first.name = 'mutated';
    final node = _Node('id${++_next}', name, Uint8List(0));
    _nodes[node.id] = node;
    return _doc(node);
  }

  @override
  Future<DocumentSink?> openWrite(SafDocument document) async {
    final node = _owned(document);
    writeCount++;
    if (failWrite) throw StateError('write failed');
    if (failFirstPartialWrite && document.name.endsWith('.partial')) {
      failFirstPartialWrite = false;
      throw StateError('simulated partial write failure');
    }
    return _FakeSink(this, node);
  }

  @override
  Future<Stream<List<int>>?> openRead(SafDocument document) async => Stream.value(_owned(document).bytes);

  @override
  Future<SafDocument?> rename(SafDocument document, String name) async {
    renameCount++;
    var node = _owned(document);
    final collides = _nodes.values.any((it) => it.id != node.id && it.name.toLowerCase() == name.toLowerCase());
    if (collides && refuseCollisionRename) return null;
    node.name = wrongRenameName ?? (collides ? '$name (provider)' : name);
    if (renameChangesId) {
      _nodes.remove(node.id);
      node = _Node('renamed-${++_next}', node.name, node.bytes);
      _nodes[node.id] = node;
    }
    if (failAfterRename) throw StateError('simulated crash after provider rename');
    return _doc(node);
  }

  @override
  Future<bool> delete(SafDocument document) async {
    if (failDelete || (failPartialDelete && document.name.endsWith('.partial'))) return false;
    return _nodes.remove(document.id) != null;
  }
}

class _FakeSink implements DocumentSink {
  _FakeSink(this._tree, this._node);

  final FakeTree _tree;
  final _Node _node;
  final _bytes = BytesBuilder();

  @override
  Future<void> add(Uint8List bytes) async => _bytes.add(bytes);

  @override
  Future<void> close() async {
    var bytes = _bytes.takeBytes();
    if (_tree.corruptOnClose && bytes.isNotEmpty) bytes = bytes.sublist(0, bytes.length - 1);
    _node.bytes = bytes;
  }
}

class MemoryJournal implements PublicationJournal {
  PublicationRecord? current;
  var failCreatedUriCommit = false;

  @override
  Future<void> save(PublicationRecord record) async {
    if (failCreatedUriCommit && record.createdUri != null) throw StateError('commit failed');
    current = record;
  }

  @override
  Future<PublicationRecord?> read() async => current;

  @override
  Future<void> clear(String token) async {
    if (current?.token == token) current = null;
  }
}

/// Reports every image as [width] x [height], and records what was asked of it.
class FakeBackend implements ChapterPackagerBackend {
  FakeBackend({this.sizes = const {}, this.corrupt = const {}});

  final Map<String, ImageBounds> sizes;
  final Set<String> corrupt;
  final samples = <String, int>{};
  final pdfOrder = <String>[];
  var pdfCreateCalls = 0;
  var live = 0;
  var maximumLive = 0;
  Future<void> Function(File)? beforeBounds;
  var failPdfAdd = false;

  static String _name(File file) => file.uri.pathSegments.last;

  @override
  Future<ImageBounds> bounds(File file) async {
    await beforeBounds?.call(file);
    return sizes[_name(file)] ?? (width: 2, height: 2);
  }

  @override
  Future<DecodedPage?> decode(File file, int sampleSize) async {
    final name = _name(file);
    if (corrupt.contains(name)) return null;
    samples[name] = sampleSize;
    final size = sizes[name] ?? (width: 2, height: 2);
    live++;
    if (live > maximumLive) maximumLive = live;
    return _FakePage(this, name, (size.width / sampleSize).ceil(), (size.height / sampleSize).ceil());
  }

  @override
  Future<PdfSink> createPdf(File output) async {
    pdfCreateCalls++;
    return _FakePdf(this, output);
  }
}

class _FakePage implements DecodedPage {
  _FakePage(this._backend, this.name, this.width, this.height);

  final FakeBackend _backend;
  final String name;
  @override
  final int width;
  @override
  final int height;

  @override
  Future<void> recycle() async => _backend.live--;
}

class _FakePdf implements PdfSink {
  _FakePdf(this._backend, this._output);

  final FakeBackend _backend;
  final File _output;

  @override
  Future<void> addPage(DecodedPage page) async {
    if (_backend.failPdfAdd) throw StateError('render failed');
    _backend.pdfOrder.add((page as _FakePage).name);
  }

  @override
  Future<void> finish() => _output.writeAsString(_backend.pdfOrder.join(','));

  @override
  Future<void> close() async {}
}

/// Synthesizes WebP-headed files and records conversion calls.
class FakeWebPEncoder implements WebPImageEncoder {
  FakeWebPEncoder({this.sizes = const {}, this.failOn = const {}, this.corruptOutput = false, this.beforeEncode});

  final Map<String, WebPDimensions> sizes;
  final Set<String> failOn;
  final bool corruptOutput;
  final Future<void> Function(File input, File output)? beforeEncode;
  final calls = <({String input, String output, int quality})>[];

  @override
  Future<WebPDimensions> encodeWebp(File input, File output, {int quality = webpCompressionQuality}) async {
    final name = input.uri.pathSegments.last;
    calls.add((input: name, output: output.uri.pathSegments.last, quality: quality));
    if (beforeEncode != null) await beforeEncode!(input, output);
    if (failOn.contains('*') || failOn.contains(name)) throw StateError('simulated WebP failure');
    final bytes = corruptOutput
        ? [1, 2, 3]
        : [0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50, ...utf8.encode(name)];
    await output.writeAsBytes(bytes, flush: true);
    return sizes[name] ?? (width: 2, height: 2);
  }
}
