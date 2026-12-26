import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'failures.dart';

/// One HTTP exchange. Never follows redirects; every failure surfaces as [IoFailure].
abstract interface class HttpConnection {
  /// Sends the request and returns the status code.
  Future<int> send({
    String method = 'GET',
    Map<String, String> headers = const {},
    List<int>? body,
    Duration connectTimeout = const Duration(seconds: 15),
    Duration readTimeout = const Duration(seconds: 15),
  });

  String? header(String name);

  /// Declared body length, or -1 when it is unknown.
  int get contentLength;

  /// Next body chunk, or null at the end.
  Future<Uint8List?> read();

  /// Aborts the exchange, failing whatever is in flight. Harmless after a fully read body.
  void disconnect();
}

typedef OpenConnection = HttpConnection Function(Uri url);

/// Shared keep-alive client. [HttpClient.userAgent] may be replaced at startup.
final HttpClient sharedHttpClient = HttpClient();

HttpConnection openIoConnection(Uri url) => IoHttpConnection(sharedHttpClient, url);

class IoHttpConnection implements HttpConnection {
  IoHttpConnection(this._client, this._url) {
    _aborted.future.ignore();
  }

  final HttpClient _client;
  final Uri _url;
  final _aborted = Completer<Never>();
  HttpClientRequest? _request;
  HttpClientResponse? _response;
  StreamIterator<List<int>>? _body;
  var _readTimeout = Duration.zero;
  var _finished = false;

  @override
  Future<int> send({
    String method = 'GET',
    Map<String, String> headers = const {},
    List<int>? body,
    Duration connectTimeout = const Duration(seconds: 15),
    Duration readTimeout = const Duration(seconds: 15),
  }) => _translate(() async {
    _readTimeout = readTimeout;
    final opening = _client.openUrl(method, _url);
    // A connection that wins the race after a timeout or disconnect must not leak.
    opening.then((request) {
      if (_aborted.isCompleted) request.abort();
    }).ignore();
    final request = await _race(opening, connectTimeout);
    _request = request;
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    if (body != null) {
      request.contentLength = body.length;
      request.add(body);
    }
    final response = await _race(request.close(), readTimeout);
    _response = response;
    _body = StreamIterator(response);
    return response.statusCode;
  });

  bool get _decompressed => _response!.compressionState == HttpClientResponseCompressionState.decompressed;

  @override
  String? header(String name) {
    // The declared length describes the compressed bytes, which callers never see.
    if (name.toLowerCase() == 'content-length' && _decompressed) return null;
    return _response!.headers[name]?.last;
  }

  @override
  int get contentLength => _decompressed ? -1 : _response!.contentLength;

  @override
  Future<Uint8List?> read() => _translate(() async {
    if (_finished) return null;
    if (await _race(_body!.moveNext(), _readTimeout)) {
      final chunk = _body!.current;
      return chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    }
    _finished = true;
    return null;
  });

  @override
  void disconnect() {
    if (_finished || _aborted.isCompleted) return;
    _aborted.completeError(const IoFailure('Connection was closed'));
    final body = _body;
    if (body != null) {
      unawaited(body.cancel().then((_) {}, onError: (_) {}));
    } else {
      final request = _request;
      request?.done.ignore();
      request?.abort();
    }
  }

  Future<T> _race<T>(Future<T> work, Duration timeout) => Future.any<T>([work, _aborted.future]).timeout(timeout);

  Future<T> _translate<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on IoFailure {
      rethrow;
    } on TimeoutException catch (failure) {
      disconnect();
      throw IoFailure('Connection timed out', failure);
    } on Exception catch (failure) {
      disconnect();
      throw IoFailure(switch (failure) {
        SocketException(:final message, :final osError) => osError == null ? message : '$message (${osError.message})',
        HttpException(:final message) || TlsException(:final message) => message,
        _ => failure.toString(),
      }, failure);
    }
  }
}

bool isRedirect(int status) => const {301, 302, 303, 307, 308}.contains(status);
bool isSuccess(int status) => status >= 200 && status < 300;

/// Lowercase media type without parameters, or null.
String? mediaTypeOf(HttpConnection connection) =>
    connection.header('content-type')?.split(';').first.trim().toLowerCase();

const htmlMediaTypes = {'text/html', 'application/xhtml+xml'};

/// Reads the whole body, failing with [tooLarge] once it passes [limit] bytes.
Future<Uint8List> readBounded(
  HttpConnection connection, {
  required int limit,
  required void Function() checkActive,
  required Object Function() tooLarge,
}) async {
  if (connection.contentLength > limit) throw tooLarge();
  final output = BytesBuilder(copy: false);
  while (true) {
    checkActive();
    final chunk = await connection.read();
    if (chunk == null) break;
    if (output.length + chunk.length > limit) throw tooLarge();
    output.add(chunk);
  }
  checkActive();
  return output.takeBytes();
}

/// Decodes [bytes] with the response charset, falling back to UTF-8.
String decodeBody(HttpConnection connection, Uint8List bytes) {
  String? charset;
  for (final part in (connection.header('content-type') ?? '').split(';')) {
    final text = part.trim();
    if (text.toLowerCase().startsWith('charset=')) {
      charset = text.substring('charset='.length).trim().replaceAll(RegExp('^["\']+|["\']+\$'), '').toLowerCase();
      break;
    }
  }
  return switch (charset) {
    'iso-8859-1' || 'latin1' => latin1.decode(bytes),
    'tis-620' || 'windows-874' || 'iso-8859-11' => _decodeThai(bytes),
    _ => utf8.decode(bytes, allowMalformed: true),
  };
}

/// Thai single-byte text; Dart ships no codec for it.
String _decodeThai(Uint8List bytes) => String.fromCharCodes([
  for (final byte in bytes)
    if (byte >= 0xA1 && byte <= 0xFB) byte - 0xA0 + 0x0E00 else byte,
]);

const _unboundedMillis = 1 << 52;
final _digits = RegExp(r'^[0-9]+$');

/// Delay requested by a Retry-After header, in milliseconds. Defaults to one second.
int parseRetryAfterMillis(String? value) {
  final text = value?.trim() ?? '';
  if (_digits.hasMatch(text)) {
    final seconds = int.tryParse(text);
    return seconds == null || seconds > _unboundedMillis ~/ 1000 ? _unboundedMillis : seconds * 1000;
  }
  try {
    return max(0, HttpDate.parse(text).difference(DateTime.now()).inMilliseconds);
  } on Exception {
    return 1000;
  }
}
