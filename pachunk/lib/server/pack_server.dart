import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

/// Embedded lightweight HTTP server supporting static manifest / packfile distribution
/// and RFC 7233 / RFC 9110 HTTP Range & Multi-Range byte streaming.
class PackServer {
  /// Maximum number of ranges allowed in a single `Range:` header to prevent
  /// multi-range amplification denial-of-service attacks.
  static const int kMaxMultiRanges = 64;

  static final RegExp _digitsOnly = RegExp(r'^\d+$');
  static final RegExp _windowsDrivePrefix = RegExp(r'^[a-zA-Z]:');

  final Directory rootDir;
  final String host;
  final int requestedPort;

  HttpServer? _server;
  StreamSubscription<HttpRequest>? _subscription;
  int _requestsServed = 0;
  int _bytesServed = 0;
  int _rangeRequestsServed = 0;

  PackServer({
    required this.rootDir,
    this.host = '127.0.0.1',
    this.requestedPort = 0,
  });

  /// The active bound port of the server.
  int get port => _server?.port ?? requestedPort;

  /// The base URL to access this server instance.
  Uri get url => Uri.parse('http://$host:$port');

  /// Starts the HTTP server.
  Future<void> start() async {
    if (_server != null) return;
    _server = await HttpServer.bind(host, requestedPort);
    _subscription = _server!.listen(_handleRequest);
  }

  /// Stops the HTTP server and frees the socket.
  Future<void> stop() async {
    await _subscription?.cancel();
    _subscription = null;
    await _server?.close(force: true);
    _server = null;
  }

  /// Factory helper to create and start a [PackServer] instance in one step.
  static Future<PackServer> startServer({
    required Directory rootDir,
    String host = '127.0.0.1',
    int port = 0,
  }) async {
    final server = PackServer(
      rootDir: rootDir,
      host: host,
      requestedPort: port,
    );
    await server.start();
    return server;
  }

  void _setCorsHeaders(HttpHeaders headers) {
    headers.set('Access-Control-Allow-Origin', '*');
    headers.set('Access-Control-Allow-Methods', 'GET, HEAD, OPTIONS');
    headers.set(
      'Access-Control-Allow-Headers',
      'Range, Content-Type, Accept, Authorization',
    );
    headers.set(
      'Access-Control-Expose-Headers',
      'Content-Range, Content-Length, Accept-Ranges',
    );
  }

  Future<void> _serveStatus(HttpRequest request) async {
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode({
        'status': 'ok',
        'host': host,
        'port': port,
        'requestsServed': _requestsServed,
        'bytesServed': _bytesServed,
        'rangeRequestsServed': _rangeRequestsServed,
      }),
    );
    await request.response.close();
  }

  Future<void> _serveFullFile(
    HttpRequest request,
    File file,
    int fileLength,
    String mimeType,
  ) async {
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.set(HttpHeaders.contentTypeHeader, mimeType);
    request.response.headers.set(HttpHeaders.contentLengthHeader, fileLength);

    if (request.method == 'GET') {
      await request.response.addStream(file.openRead());
      _bytesServed += fileLength;
    }
    await request.response.close();
  }

  Future<void> _serveSingleRange(
    HttpRequest request,
    File file,
    int fileLength,
    String mimeType,
    ByteRange range,
  ) async {
    _rangeRequestsServed++;
    request.response.statusCode = HttpStatus.partialContent;
    request.response.headers.set(HttpHeaders.contentTypeHeader, mimeType);
    request.response.headers.set(
      HttpHeaders.contentRangeHeader,
      'bytes ${range.start}-${range.end}/$fileLength',
    );
    request.response.headers.set(HttpHeaders.contentLengthHeader, range.length);

    if (request.method == 'GET') {
      await request.response.addStream(
        file.openRead(range.start, range.end + 1),
      );
      _bytesServed += range.length;
    }
    await request.response.close();
  }

  Future<void> _serveMultiRange(
    HttpRequest request,
    File file,
    int fileLength,
    String mimeType,
    List<ByteRange> ranges,
  ) async {
    _rangeRequestsServed++;
    final boundary =
        'FlutterPackServer_${DateTime.now().microsecondsSinceEpoch}';
    request.response.statusCode = HttpStatus.partialContent;
    request.response.headers.set(
      HttpHeaders.contentTypeHeader,
      'multipart/byteranges; boundary=$boundary',
    );

    if (request.method == 'GET') {
      for (final range in ranges) {
        final partHeader =
            '--$boundary\r\n'
            'Content-Type: $mimeType\r\n'
            'Content-Range: bytes ${range.start}-${range.end}/$fileLength\r\n\r\n';
        request.response.add(utf8.encode(partHeader));
        await request.response.addStream(
          file.openRead(range.start, range.end + 1),
        );
        request.response.add(utf8.encode('\r\n'));
        _bytesServed += range.length;
      }
      request.response.add(utf8.encode('--$boundary--\r\n'));
    }
    await request.response.close();
  }

  Future<void> _serveFileOrRange(HttpRequest request, File file) async {
    final fileLength = file.lengthSync();
    final mimeType = _resolveContentType(file.path);
    request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');

    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    // Per RFC 9110 §14.2, ignore Range headers with unknown units (not starting with 'bytes=').
    if (rangeHeader == null || !rangeHeader.startsWith('bytes=')) {
      await _serveFullFile(request, file, fileLength, mimeType);
      return;
    }

    final ranges = _parseRangeHeader(rangeHeader, fileLength);
    if (ranges == null || ranges.isEmpty) {
      request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */$fileLength',
      );
      await request.response.close();
      return;
    }

    if (ranges.length == 1) {
      await _serveSingleRange(
        request,
        file,
        fileLength,
        mimeType,
        ranges.first,
      );
    } else {
      await _serveMultiRange(request, file, fileLength, mimeType, ranges);
    }
  }

  void _handleRequest(HttpRequest request) async {
    try {
      _setCorsHeaders(request.response.headers);

      if (request.method == 'OPTIONS') {
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
        return;
      }

      if (request.method != 'GET' && request.method != 'HEAD') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        request.response.write('Method Not Allowed');
        await request.response.close();
        return;
      }

      _requestsServed++;
      final uriPath = request.uri.path;

      if (uriPath == '/status' || uriPath == '/health') {
        await _serveStatus(request);
        return;
      }

      final file = _resolveFile(uriPath);
      if (file == null || !file.existsSync()) {
        request.response.statusCode = HttpStatus.notFound;
        request.response.headers.contentType = ContentType.text;
        request.response.write('404 Not Found: $uriPath');
        await request.response.close();
        return;
      }

      await _serveFileOrRange(request, file);
    } catch (_) {
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        request.response.write('Internal Server Error');
        await request.response.close();
      } catch (_) {}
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
