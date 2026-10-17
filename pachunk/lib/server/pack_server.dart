import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http2/transport.dart' as h2;
import 'package:path/path.dart' as p;

import '../common/schema.dart';

/// Represents a parsed byte range from the HTTP `Range: bytes=start-end` header.
class ByteRange {
  final int start;
  final int end;

  const ByteRange(this.start, this.end);

  int get length => end - start + 1;

  @override
  String toString() => 'ByteRange($start-$end, len: $length)';
}

/// Embedded lightweight HTTP/2 (`h2c`) and HTTP/1.1 server supporting static
/// manifest / packfile distribution and RFC 9110 HTTP Range & Multi-Range streaming.
class PackServer {
  /// Maximum number of ranges allowed in a single `Range:` header to prevent
  /// multi-range amplification denial-of-service attacks.
  static const int kMaxMultiRanges = 64;

  /// Default HTTP/2 server settings advertising up to 256 concurrent streams
  /// per connection. Outbound flow-control windows are governed by the peer's
  /// `ClientSettings` (see `PackDownloader.defaultH2ClientSettings`).
  static const h2.ServerSettings defaultH2ServerSettings = h2.ServerSettings(
    concurrentStreamLimit: 256,
  );

  static final RegExp _digitsOnly = RegExp(r'^\d+$');
  static final RegExp _windowsDrivePrefix = RegExp(r'^[a-zA-Z]:');

  final Directory rootDir;
  final String host;
  final int requestedPort;
  final bool useHttp2;

  HttpServer? _server;
  ServerSocket? _h2ServerSocket;
  StreamSubscription<HttpRequest>? _subscription;
  StreamSubscription<Socket>? _h2SocketSubscription;
  final Set<h2.ServerTransportConnection> _h2Connections =
      <h2.ServerTransportConnection>{};
  final Set<Socket> _h2Sockets = <Socket>{};

  int _requestsServed = 0;
  int _bytesServed = 0;
  int _rangeRequestsServed = 0;
  int _h2ConnectionsCount = 0;
  int _h2StreamsServed = 0;

  PackServer({
    required this.rootDir,
    this.host = '127.0.0.1',
    this.requestedPort = 0,
    this.useHttp2 = true,
  });

  /// The active bound port of the server.
  int get port => _h2ServerSocket?.port ?? _server?.port ?? requestedPort;

  /// The base URL to access this server instance.
  Uri get url => Uri.parse('http://$host:$port');

  /// Total requests processed across HTTP/2 and HTTP/1.1.
  int get requestsServed => _requestsServed;

  /// Total payload bytes streamed across HTTP/2 and HTTP/1.1.
  int get bytesServed => _bytesServed;

  /// Total single-range and multi-range requests processed.
  int get rangeRequestsServed => _rangeRequestsServed;

  /// Total HTTP/2 (`h2c`) TCP connections accepted.
  int get h2ConnectionsCount => _h2ConnectionsCount;

  /// Total HTTP/2 streams processed.
  int get h2StreamsServed => _h2StreamsServed;

  /// Starts the HTTP server in HTTP/2 (`h2c`) or HTTP/1.1 mode.
  Future<void> start() async {
    if (_server != null || _h2ServerSocket != null) return;
    if (useHttp2) {
      _h2ServerSocket = await ServerSocket.bind(host, requestedPort);
      _h2SocketSubscription = _h2ServerSocket!.listen(
        _handleH2Socket,
        onError: (_) {},
      );
    } else {
      _server = await HttpServer.bind(host, requestedPort);
      _subscription = _server!.listen(_handleH1Request);
    }
  }

  /// Stops the HTTP server and frees all active sockets and connections.
  Future<void> stop() async {
    await _subscription?.cancel();
    _subscription = null;
    await _h2SocketSubscription?.cancel();
    _h2SocketSubscription = null;
    await _h2ServerSocket?.close();
    _h2ServerSocket = null;
    await _server?.close(force: true);
    _server = null;

    final activeConns = _h2Connections.toList();
    _h2Connections.clear();
    if (activeConns.isNotEmpty) {
      await Future.wait(
        activeConns.map((c) => c.terminate().catchError((_) {})),
      ).timeout(const Duration(seconds: 2), onTimeout: () => const []);
    }

    final activeSockets = _h2Sockets.toList();
    _h2Sockets.clear();
    for (final socket in activeSockets) {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }

  /// Factory helper to create and start a [PackServer] instance in one step.
  static Future<PackServer> startServer({
    required Directory rootDir,
    String host = '127.0.0.1',
    int port = 0,
    bool useHttp2 = true,
  }) async {
    final server = PackServer(
      rootDir: rootDir,
      host: host,
      requestedPort: port,
      useHttp2: useHttp2,
    );
    await server.start();
    return server;
  }

  void _handleH2Socket(Socket socket) {
    _h2ConnectionsCount++;
    _h2Sockets.add(socket);
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    final conn = h2.ServerTransportConnection.viaSocket(
      socket,
      settings: defaultH2ServerSettings,
    );
    _h2Connections.add(conn);
    conn.incomingStreams.listen(
      _handleH2Stream,
      onError: (_) => _cleanupH2Connection(conn, socket),
      onDone: () => _cleanupH2Connection(conn, socket),
      cancelOnError: false,
    );
  }

  void _cleanupH2Connection(h2.ServerTransportConnection conn, Socket socket) {
    _h2Connections.remove(conn);
    _h2Sockets.remove(socket);
    try {
      socket.destroy();
    } catch (_) {}
  }

  Future<void> _handleH2Stream(h2.ServerTransportStream stream) async {
    _h2StreamsServed++;
    final exchange = await _H2ServerExchange.fromStream(stream);
    if (exchange == null) {
      try {
        stream.terminate();
      } catch (_) {}
      return;
    }
    await _dispatchExchange(exchange);
  }

  Future<void> _handleH1Request(HttpRequest request) async {
    await _dispatchExchange(_H1ServerExchange(request));
  }

  void _setCorsHeaders(_ServerExchange exchange) {
    exchange.setHeader('access-control-allow-origin', '*');
    exchange.setHeader('access-control-allow-methods', 'GET, HEAD, OPTIONS');
    exchange.setHeader(
      'access-control-allow-headers',
      'Range, Content-Type, Accept, Authorization',
    );
    exchange.setHeader(
      'access-control-expose-headers',
      'Content-Range, Content-Length, Accept-Ranges',
    );
  }

  Future<void> _serveStatus(_ServerExchange exchange) async {
    exchange.setStatus(HttpStatus.ok);
    exchange.setHeader(
      HttpHeaders.contentTypeHeader,
      ContentType.json.toString(),
    );
    exchange.writeBytes(
      utf8.encode(
        jsonEncode({
          'status': 'ok',
          'host': host,
          'port': port,
          'protocol': useHttp2 ? 'h2c' : 'http/1.1',
          'requestsServed': _requestsServed,
          'bytesServed': _bytesServed,
          'rangeRequestsServed': _rangeRequestsServed,
          'h2Connections': _h2ConnectionsCount,
          'h2StreamsServed': _h2StreamsServed,
        }),
      ),
    );
    await exchange.close();
  }

  Future<void> _serveFullFile(
    _ServerExchange exchange,
    File file,
    int fileLength,
    String mimeType,
  ) async {
    exchange.setStatus(HttpStatus.ok);
    exchange.setHeader(HttpHeaders.contentTypeHeader, mimeType);
    exchange.setHeader(HttpHeaders.contentLengthHeader, '$fileLength');

    if (exchange.method == 'GET') {
      final sent = await exchange.addStream(file.openRead());
      _bytesServed += sent;
    }
    await exchange.close();
  }

  Future<void> _serveSingleRange(
    _ServerExchange exchange,
    File file,
    int fileLength,
    String mimeType,
    ByteRange range,
  ) async {
    _rangeRequestsServed++;
    exchange.setStatus(HttpStatus.partialContent);
    exchange.setHeader(HttpHeaders.contentTypeHeader, mimeType);
    exchange.setHeader(
      HttpHeaders.contentRangeHeader,
      'bytes ${range.start}-${range.end}/$fileLength',
    );
    exchange.setHeader(HttpHeaders.contentLengthHeader, '${range.length}');

    if (exchange.method == 'GET') {
      final sent = await exchange.addStream(
        file.openRead(range.start, range.end + 1),
      );
      _bytesServed += sent;
    }
    await exchange.close();
  }

  Future<void> _serveMultiRange(
    _ServerExchange exchange,
    File file,
    int fileLength,
    String mimeType,
    List<ByteRange> ranges,
  ) async {
    _rangeRequestsServed++;
    final boundary =
        'FlutterPackServer_${DateTime.now().microsecondsSinceEpoch}';
    exchange.setStatus(HttpStatus.partialContent);
    exchange.setHeader(
      HttpHeaders.contentTypeHeader,
      'multipart/byteranges; boundary=$boundary',
    );

    if (exchange.method == 'GET') {
      for (final range in ranges) {
        if (exchange.isAborted) break;
        final partHeader =
            '--$boundary\r\n'
            'Content-Type: $mimeType\r\n'
            'Content-Range: bytes ${range.start}-${range.end}/$fileLength\r\n\r\n';
        exchange.writeBytes(utf8.encode(partHeader));
        final sent = await exchange.addStream(
          file.openRead(range.start, range.end + 1),
        );
        exchange.writeBytes(utf8.encode('\r\n'));
        _bytesServed += sent;
      }
      if (!exchange.isAborted) {
        exchange.writeBytes(utf8.encode('--$boundary--\r\n'));
      }
    }
    await exchange.close();
  }

  Future<void> _serveFileOrRange(_ServerExchange exchange, File file) async {
    final fileLength = file.lengthSync();
    final mimeType = _resolveContentType(file.path);
    exchange.setHeader(HttpHeaders.acceptRangesHeader, 'bytes');

    final rangeHeader = exchange.rangeHeader;
    // Per RFC 9110 §14.2, ignore Range headers with unknown units (not starting with 'bytes=').
    if (rangeHeader == null || !rangeHeader.startsWith('bytes=')) {
      await _serveFullFile(exchange, file, fileLength, mimeType);
      return;
    }

    final ranges = _parseRangeHeader(rangeHeader, fileLength);
    if (ranges == null || ranges.isEmpty) {
      exchange.setStatus(HttpStatus.requestedRangeNotSatisfiable);
      exchange.setHeader(HttpHeaders.contentRangeHeader, 'bytes */$fileLength');
      await exchange.close();
      return;
    }

    if (ranges.length == 1) {
      await _serveSingleRange(
        exchange,
        file,
        fileLength,
        mimeType,
        ranges.first,
      );
    } else {
      await _serveMultiRange(exchange, file, fileLength, mimeType, ranges);
    }
  }

  Future<void> _dispatchExchange(_ServerExchange exchange) async {
    try {
      _setCorsHeaders(exchange);

      if (exchange.method == 'OPTIONS') {
        exchange.setStatus(HttpStatus.ok);
        await exchange.close();
        return;
      }

      if (exchange.method != 'GET' && exchange.method != 'HEAD') {
        exchange.setStatus(HttpStatus.methodNotAllowed);
        exchange.writeBytes(utf8.encode('Method Not Allowed'));
        await exchange.close();
        return;
      }

      _requestsServed++;
      final uriPath = exchange.uriPath;

      if (uriPath == '/status' || uriPath == '/health') {
        await _serveStatus(exchange);
        return;
      }

      final file = _resolveFile(uriPath);
      if (file == null || !file.existsSync()) {
        exchange.setStatus(HttpStatus.notFound);
        exchange.setHeader(
          HttpHeaders.contentTypeHeader,
          ContentType.text.toString(),
        );
        exchange.writeBytes(utf8.encode('404 Not Found: $uriPath'));
        await exchange.close();
        return;
      }

      await _serveFileOrRange(exchange, file);
    } catch (_) {
      await _handleDispatchError(exchange);
    }
  }

  Future<void> _handleDispatchError(_ServerExchange exchange) async {
    if (exchange.headersSent) {
      await exchange.abort();
      return;
    }
    try {
      exchange.setStatus(HttpStatus.internalServerError);
      exchange.writeBytes(utf8.encode('Internal Server Error'));
      await exchange.close();
    } catch (_) {
      await exchange.abort();
    }
  }

  static bool _isManifestExtension(String path) =>
      path.endsWith('.db') ||
      path.endsWith('.fb') ||
      path.endsWith('.fb.zst') ||
      path.endsWith('.zst');

  List<String> _buildCandidateRelativePaths(String clean) => [
    clean,
    if (clean.startsWith('manifests/')) clean.substring('manifests/'.length),
    if (!clean.startsWith('manifests/') && _isManifestExtension(clean))
      'manifests/$clean',
    if (clean.startsWith('packs/')) clean.substring('packs/'.length),
    if (!clean.startsWith('packs/') && clean.endsWith('.pack')) 'packs/$clean',
    if (clean.startsWith('refs/')) clean.substring('refs/'.length),
    if (clean.startsWith('blobs/')) clean.substring('blobs/'.length),
  ];

  File? _resolveContainedFile(String canonicalRoot, String relativeCandidate) {
    if (relativeCandidate.isEmpty) return null;
    try {
      final sanitized = sanitizeRelativePath(rootDir.path, relativeCandidate);
      final file = File(p.join(rootDir.path, sanitized));
      if (!file.existsSync()) return null;
      final canonicalFile = file.resolveSymbolicLinksSync();
      if (!p.isWithin(canonicalRoot, canonicalFile)) return null;
      return file;
    } on ArgumentError {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  /// Locates the file corresponding to [requestPath], checking multiple plausible relative locations.
  File? _resolveFile(String requestPath) {
    final clean = requestPath
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'^/+'), '');
    if (clean.isEmpty ||
        clean.contains('\x00') ||
        clean.contains('..') ||
        _windowsDrivePrefix.hasMatch(clean)) {
      return null;
    }

    final String canonicalRoot;
    try {
      canonicalRoot = rootDir.resolveSymbolicLinksSync();
    } on FileSystemException {
      return null;
    }

    for (final rel in _buildCandidateRelativePaths(clean)) {
      final resolved = _resolveContainedFile(canonicalRoot, rel);
      if (resolved != null) return resolved;
    }
    return null;
  }

  static ({bool validSyntax, ByteRange? range}) _parseSuffixRange(
    String endStr,
    int totalLength,
  ) {
    if (!_digitsOnly.hasMatch(endStr)) {
      return (validSyntax: false, range: null);
    }
    final suffixLen = int.tryParse(endStr);
    if (suffixLen == null || suffixLen <= 0) {
      return (validSyntax: false, range: null);
    }
    final start = (totalLength - suffixLen).clamp(0, totalLength - 1);
    return (validSyntax: true, range: ByteRange(start, totalLength - 1));
  }

  static ({bool validSyntax, ByteRange? range}) _parsePrefixRange(
    String startStr,
    int totalLength,
  ) {
    if (!_digitsOnly.hasMatch(startStr)) {
      return (validSyntax: false, range: null);
    }
    final start = int.tryParse(startStr);
    if (start == null) {
      return (validSyntax: false, range: null);
    }
    if (start >= totalLength) {
      return (validSyntax: true, range: null);
    }
    return (validSyntax: true, range: ByteRange(start, totalLength - 1));
  }

  static ({bool validSyntax, ByteRange? range}) _parseExplicitRange(
    String startStr,
    String endStr,
    int totalLength,
  ) {
    if (!_digitsOnly.hasMatch(startStr) || !_digitsOnly.hasMatch(endStr)) {
      return (validSyntax: false, range: null);
    }
    final start = int.tryParse(startStr);
    final end = int.tryParse(endStr);
    if (start == null || end == null || end < start) {
      return (validSyntax: false, range: null);
    }
    if (start >= totalLength) {
      return (validSyntax: true, range: null);
    }
    final clampedEnd = end >= totalLength ? totalLength - 1 : end;
    return (validSyntax: true, range: ByteRange(start, clampedEnd));
  }

  static ({bool validSyntax, ByteRange? range}) _parseSingleRangeSpec(
    String rangeSpec,
    int totalLength,
  ) {
    final dashIdx = rangeSpec.indexOf('-');
    if (dashIdx < 0) return (validSyntax: false, range: null);

    final startStr = rangeSpec.substring(0, dashIdx).trim();
    final endStr = rangeSpec.substring(dashIdx + 1).trim();
    if (startStr.isEmpty && endStr.isEmpty) {
      return (validSyntax: false, range: null);
    }
    if (startStr.isEmpty) return _parseSuffixRange(endStr, totalLength);
    if (endStr.isEmpty) return _parsePrefixRange(startStr, totalLength);
    return _parseExplicitRange(startStr, endStr, totalLength);
  }

  static List<ByteRange>? _collectValidRanges(
    List<String> parts,
    int totalLength,
  ) {
    final result = <ByteRange>[];
    var totalRequestedBytes = 0;

    for (final part in parts) {
      final rangeSpec = part.trim();
      if (rangeSpec.isEmpty) return null;

      final parsed = _parseSingleRangeSpec(rangeSpec, totalLength);
      if (!parsed.validSyntax) return null;
      final range = parsed.range;
      if (range != null) {
        result.add(range);
        totalRequestedBytes += range.length;
      }
    }

    if (result.length > 1 && totalRequestedBytes > totalLength * 2) return null;
    return result.isEmpty ? null : result;
  }

  /// Parses an RFC 9110 HTTP `Range: bytes=...` header value.
  List<ByteRange>? _parseRangeHeader(String rangeHeader, int totalLength) {
    if (totalLength <= 0 || !rangeHeader.startsWith('bytes=')) return null;

    final spec = rangeHeader.substring('bytes='.length).trim();
    if (spec.isEmpty) return null;

    final parts = spec.split(',');
    if (parts.length > kMaxMultiRanges) return null;

    return _collectValidRanges(parts, totalLength);
  }

  String _resolveContentType(String filePath) {
    final lower = filePath.toLowerCase();
    if (lower.endsWith('.json')) {
      return 'application/json';
    }
    if (lower.endsWith('.txt') || lower.endsWith('.md')) {
      return 'text/plain; charset=utf-8';
    }
    return 'application/octet-stream';
  }
}

abstract interface class _ServerExchange {
  String get method;
  String get uriPath;
  String? get rangeHeader;
  bool get isAborted;
  bool get headersSent;

  void setStatus(int statusCode);
  void setHeader(String name, String value);
  void writeBytes(List<int> bytes);
  Future<int> addStream(Stream<List<int>> stream);
  Future<void> close();
  Future<void> abort();
}

final class _H1ServerExchange implements _ServerExchange {
  final HttpRequest _request;
  bool _headersCommitted = false;

  _H1ServerExchange(this._request);

  @override
  String get method => _request.method;

  @override
  String get uriPath => _request.uri.path;

  @override
  String? get rangeHeader => _request.headers.value(HttpHeaders.rangeHeader);

  @override
  bool get isAborted => false;

  @override
  bool get headersSent => _headersCommitted;

  @override
  void setStatus(int statusCode) {
    _request.response.statusCode = statusCode;
  }

  @override
  void setHeader(String name, String value) {
    _request.response.headers.set(name, value);
  }

  @override
  void writeBytes(List<int> bytes) {
    _headersCommitted = true;
    _request.response.add(bytes);
  }

  @override
  Future<int> addStream(Stream<List<int>> stream) async {
    _headersCommitted = true;
    var total = 0;
    final counted = stream.map((chunk) {
      total += chunk.length;
      return chunk;
    });
    await _request.response.addStream(counted);
    return total;
  }

  @override
  Future<void> close() async {
    _headersCommitted = true;
    await _request.response.close();
  }

  @override
  Future<void> abort() async {
    try {
      final socket = await _request.response.detachSocket(writeHeaders: false);
      socket.destroy();
    } catch (_) {}
  }
}

final class _H2ServerExchange implements _ServerExchange {
  final h2.ServerTransportStream _stream;
  StreamSubscription<h2.StreamMessage>? _incomingSubscription;
  @override
  final String method;
  @override
  final String uriPath;
  @override
  final String? rangeHeader;

  int _statusCode = HttpStatus.ok;
  final Map<String, String> _headers = <String, String>{};
  bool _headersSent = false;
  bool _closed = false;
  bool _aborted = false;

  _H2ServerExchange(
    this._stream,
    this._incomingSubscription, {
    required this.method,
    required this.uriPath,
    required this.rangeHeader,
  }) {
    _stream.onTerminated = (_) {
      _aborted = true;
    };
  }

  static Future<_H2ServerExchange?> fromStream(
    h2.ServerTransportStream stream,
  ) async {
    final completer =
        Completer<({String method, String uriPath, String? rangeHeader})?>();
    late final StreamSubscription<h2.StreamMessage> sub;
    sub = stream.incomingMessages.listen(
      (msg) {
        if (msg is h2.HeadersStreamMessage && !completer.isCompleted) {
          completer.complete(_parseRequestHeaders(msg.headers));
        }
      },
      onError: (_) {
        if (!completer.isCompleted) completer.complete(null);
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(null);
      },
      cancelOnError: true,
    );
    final parsed = await completer.future;
    if (parsed == null) {
      try {
        await sub.cancel();
      } catch (_) {}
      return null;
    }
    return _H2ServerExchange(
      stream,
      sub,
      method: parsed.method,
      uriPath: parsed.uriPath,
      rangeHeader: parsed.rangeHeader,
    );
  }

  static ({String method, String uriPath, String? rangeHeader})?
  _parseRequestHeaders(List<h2.Header> headers) {
    String? method;
    String? rawPath;
    String? rangeHeader;
    for (final header in headers) {
      final name = ascii.decode(header.name, allowInvalid: true).toLowerCase();
      final value = ascii.decode(header.value, allowInvalid: true).trim();
      switch (name) {
        case ':method':
          if (value.isNotEmpty) method = value.toUpperCase();
        case ':path':
          if (value.isNotEmpty) rawPath = value;
        case 'range':
          rangeHeader = value;
      }
    }
    if (method == null || rawPath == null) return null;
    return (
      method: method,
      uriPath: _stripQuery(rawPath),
      rangeHeader: rangeHeader,
    );
  }

  static String _stripQuery(String rawPath) {
    if (rawPath.isEmpty) return '/';
    final qIdx = rawPath.indexOf('?');
    return qIdx >= 0 ? rawPath.substring(0, qIdx) : rawPath;
  }

  @override
  bool get isAborted => _aborted;

  @override
  bool get headersSent => _headersSent;

  @override
  void setStatus(int statusCode) {
    _statusCode = statusCode;
  }

  @override
  void setHeader(String name, String value) {
    _headers[name.toLowerCase()] = value;
  }

  void _ensureHeadersSent({required bool endStream}) {
    if (_headersSent || _aborted) return;
    _headersSent = true;
    final h2Headers = <h2.Header>[
      h2.Header.ascii(':status', '$_statusCode'),
      for (final entry in _headers.entries)
        h2.Header.ascii(entry.key, entry.value),
    ];
    _stream.sendHeaders(h2Headers, endStream: endStream);
  }

  @override
  void writeBytes(List<int> bytes) {
    if (_aborted || _closed || bytes.isEmpty || method == 'HEAD') return;
    _ensureHeadersSent(endStream: false);
    _stream.sendData(bytes, endStream: false);
  }

  @override
  Future<int> addStream(Stream<List<int>> stream) async {
    if (_aborted || _closed || method == 'HEAD') return 0;
    _ensureHeadersSent(endStream: false);
    var total = 0;
    final messages = stream
        .where((chunk) => chunk.isNotEmpty && !_aborted && !_closed)
        .map((chunk) {
          total += chunk.length;
          return h2.DataStreamMessage(chunk, endStream: false);
        });
    await _stream.outgoingMessages.addStream(messages);
    return total;
  }

  Future<void> _cancelIncoming() async {
    final sub = _incomingSubscription;
    _incomingSubscription = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
  }

  @override
  Future<void> close() async {
    if (_closed || _aborted) {
      await _cancelIncoming();
      return;
    }
    _closed = true;
    if (!_headersSent) {
      _ensureHeadersSent(endStream: true);
    } else {
      await _stream.outgoingMessages.close();
    }
    await _cancelIncoming();
  }

  @override
  Future<void> abort() async {
    if (_closed) return;
    _aborted = true;
    _closed = true;
    await _cancelIncoming();
    try {
      _stream.terminate();
    } catch (_) {}
  }
}
