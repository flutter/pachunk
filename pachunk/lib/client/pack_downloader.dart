import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:http2/http2.dart' as h2;
import 'package:path/path.dart' as p;

import '../ci/flutter_precacher.dart';
import '../common/component_filter.dart';
import '../common/manifest_flatbuffer.dart';
import '../common/off_heap_arena.dart';
import '../common/packfile.dart';
import '../common/project_profile.dart';
import '../common/schema.dart';
import '../common/sharded_manifest_codec.dart';
import '../common/telemetry.dart';
import '../common/tracing.dart';
import '../common/worker_pool.dart';
import '../manifest_model.dart';
import '../src/ffi/crypto_ffi.dart';
import '../src/ffi/libdeflate_ffi.dart';
import '../tri_path_dispatcher.dart';
import 'client_cas_db.dart';

typedef H2ConnectionFactory = Future<h2.ClientTransportConnection?> Function(
  Uri uri,
);

typedef BadCertificateHandler = bool Function(
  X509Certificate cert,
  String host,
  int port,
);

/// A verified chunk extracted from an HTTP Range response.
///
/// [wireLength] is the number of response bytes attributed to this chunk:
/// its compressed payload plus [gapBytes], the unneeded bytes between the
/// previous entry of the same coalesced Range and this one. Summing
/// [wireLength] over all chunks of a Range therefore yields exactly the bytes
/// transferred for that Range.
typedef _DownloadedChunk = ({
  Uint8List hashBlob,
  String hashHex,
  int wireLength,
  int gapBytes,
  Uint8List data,
  OffHeapChunkRef? offHeapRef,
});

typedef _DecodedManifestPayload = ({
  ReleaseManifest manifest,
  Uint8List rawBytes,
  Uint8List decompressedBytes,
  bool isZstd,
  bool isJson,
});

class _NonRetryableHttpException extends HttpException {
  _NonRetryableHttpException(super.message, {super.uri});
}

/// Exception thrown when a downloaded release manifest fails cryptographic
/// SHA-256 verification against `releases_<platform>.json` or an explicit
/// expected digest.
class ManifestVerificationException extends StateError
    implements FormatException {
  @override
  final String source;

  @override
  final int? offset;

  ManifestVerificationException(super.message, {this.source = '', this.offset});
}

/// Exception thrown when an HTTP Range downloaded manifest index or shard frame
/// fails cryptographic SHA-256 verification or integrity checks.
class PackDownloadIntegrityException extends ManifestVerificationException {
  final Uri? uri;

  PackDownloadIntegrityException(
    super.message, {
    super.source,
    super.offset,
    this.uri,
  });

  @override
  String toString() => 'PackDownloadIntegrityException: $message';
}

/// Statistics recorded during an HTTP packfile chunk download pass.
class PackDownloadStats {
  final int totalChunks;
  final int totalBytes;

  /// Exact chunk payload bytes received over HTTP Range responses, including
  /// [coalescedGapBytes].
  final int totalWireBytes;
  final int httpRequests;

  /// Unneeded bytes downloaded and discarded because coalescing bridged the
  /// gap between two missing chunks into one Range request.
  final int coalescedGapBytes;

  /// Number of bridged gaps contributing to [coalescedGapBytes].
  final int coalescedGapCount;
  final Duration duration;
  final DownloadCategoryStats deltaChunks;
  final DownloadCategoryStats pointerTables;
  final DownloadCategoryStats debugBlobs;
  final MetadataDownloadStats metadata;

  PackDownloadStats({
    required this.totalChunks,
    required this.totalBytes,
    this.totalWireBytes = 0,
    required this.httpRequests,
    this.coalescedGapBytes = 0,
    this.coalescedGapCount = 0,
    required this.duration,
    this.deltaChunks = const DownloadCategoryStats(),
    this.pointerTables = const DownloadCategoryStats(),
    this.debugBlobs = const DownloadCategoryStats(),
    this.metadata = const MetadataDownloadStats(),
  });

  @override
  String toString() =>
      'PackDownloadStats(chunks: $totalChunks, '
      'bytes: ${(totalBytes / (1024 * 1024)).toStringAsFixed(2)} MB, '
      'wire: ${(totalWireBytes / (1024 * 1024)).toStringAsFixed(2)} MB, '
      'requests: $httpRequests, '
      'gaps: $coalescedGapCount (${(coalescedGapBytes / 1024).toStringAsFixed(1)} KB), '
      'time: ${duration.inMilliseconds} ms)';
}

/// Manages HTTP communication, Table of Contents inspection, coalesced HTTP Range downloads,
/// hash verification, and local CAS insertion for release updates.
class PackDownloader {
  /// Maximum buffered response size for `releases_*.json` index files (16 MiB).
  static const int kMaxReleasesJsonBytes = 16 * 1024 * 1024;

  /// Maximum buffered response size for a release manifest payload (128 MiB).
  static const int kMaxManifestBytes = 128 * 1024 * 1024;

  /// Maximum buffered response size for a packfile header and TOC.
  static const int kMaxPackHeaderBytes =
      kPackHeaderFixedSize + kMaxPackHeaderSectionBytes * 2;

  /// Default HTTP/2 per-stream flow-control window size (64 MiB).
  static const int kDefaultH2StreamWindowSize = 64 * 1024 * 1024;

  /// Default HTTP/2 connection-level flow-control window size (64 MiB).
  static const int kDefaultH2ConnectionWindowSize = 64 * 1024 * 1024;

  /// Default HTTP/2 maximum inbound frame payload size (1 MiB).
  static const int kDefaultH2MaxFrameSize = 1024 * 1024;

  /// Default maximum byte gap bridged when coalescing two missing pack
  /// entries into one HTTP Range request.
  ///
  /// Ranges are multiplexed over a single HTTP/2 connection, where an extra
  /// request costs roughly 65 bytes of HPACK-compressed headers. Bridging a
  /// larger gap downloads and discards more unchanged bytes than a separate
  /// request costs, so only strictly adjacent entries and tiny gaps of up to
  /// 64 bytes are merged.
  static const int kDefaultCoalesceGapThreshold = 64;

  /// Default number of concurrent HTTP Range requests issued over multiplexed
  /// HTTP/2 (or pooled HTTP/1.1 connections).
  ///
  /// With fine-grained coalescing ([kDefaultCoalesceGapThreshold] = 64 B), a
  /// minor SDK upgrade issues ~3,000 small Range requests. Multiplexing 64
  /// concurrent HTTP/2 streams hides WAN round-trip latency (~8x fewer RTT
  /// waves than 8 streams) at zero additional wire-byte cost.
  static const int kDefaultMaxConcurrentRequests = 64;

  /// Default HTTP/2 client settings for high-BDP multiplexed range transport.
  static const h2.ClientSettings defaultH2ClientSettings = h2.ClientSettings(
    streamWindowSize: kDefaultH2StreamWindowSize,
    connectionWindowSize: kDefaultH2ConnectionWindowSize,
    maxFrameSize: kDefaultH2MaxFrameSize,
  );

  final HttpClient httpClient;
  final TraceRecorder? tracer;
  final WorkerPool workerPool;
  final bool allowCrossOriginPackUrl;
  final int maxRetries;
  final SecurityContext? securityContext;
  final BadCertificateHandler? onBadCertificate;
  final H2ConnectionFactory? h2ConnectionFactory;
  final Duration connectionTimeout;

  /// Maximum byte gap bridged by range coalescing when a download call does
  /// not pass an explicit `coalesceGapThreshold`.
  ///
  /// Two entries are merged into one Range request when the number of bytes
  /// between them is at most this value: `0` merges only strictly adjacent
  /// entries and a negative value disables coalescing of distinct entries.
  final int defaultCoalesceGapThreshold;

  /// Maximum concurrent HTTP Range requests used when a download call does not
  /// pass an explicit `maxConcurrentRequests`.
  final int defaultMaxConcurrentRequests;
  final Map<String, _PooledH2Connection> _h2Pool = {};
  final Map<String, Future<_PooledH2Connection?>> _h2Connecting = {};
  final Set<String> _h1FallbackOrigins = {};
  final Set<String> _h2ConfirmedOrigins = {};
  bool _isClosed = false;
  int lastManifestWireBytes = 0;

  /// Exact HTTP bytes spent fetching the packfile header and TOC during the
  /// most recent header fetch, or `0` when the last download used Zero-TOC
  /// manifest offsets.
  int lastTocWireBytes = 0;
  List<SourcePackageEntry> lastPackHeaderSourcePackages = const [];
  Map<String, String> lastPackHeaderInfoBlock = const {};

  PackDownloader({
    HttpClient? httpClient,
    this.tracer,
    WorkerPool? workerPool,
    this.allowCrossOriginPackUrl = false,
    this.maxRetries = 3,
    this.securityContext,
    this.onBadCertificate,
    this.h2ConnectionFactory,
    this.connectionTimeout = const Duration(seconds: 30),
    this.defaultCoalesceGapThreshold = kDefaultCoalesceGapThreshold,
    this.defaultMaxConcurrentRequests = kDefaultMaxConcurrentRequests,
  }) : httpClient =
           httpClient ??
           _createDefaultHttpClient(
             securityContext: securityContext,
             onBadCertificate: onBadCertificate,
             connectionTimeout: connectionTimeout,
           ),
       workerPool = workerPool ?? WorkerPool();

  static HttpClient _createDefaultHttpClient({
    SecurityContext? securityContext,
    BadCertificateHandler? onBadCertificate,
    Duration connectionTimeout = const Duration(seconds: 30),
  }) {
    final client = HttpClient(context: securityContext)
      ..maxConnectionsPerHost = 64
      ..connectionTimeout = connectionTimeout
      ..idleTimeout = const Duration(seconds: 15);
    if (onBadCertificate != null) {
      client.badCertificateCallback = onBadCertificate;
    }
    return client;
  }

  /// Closes underlying HTTP client and pooled HTTP/2 transport resources.
  void close() {
    _isClosed = true;
    final pooledConnections = _h2Pool.values.toList();
    _h2Pool.clear();
    _h2Connecting.clear();
    _h1FallbackOrigins.clear();
    _h2ConfirmedOrigins.clear();
    for (final pooled in pooledConnections) {
      pooled.dispose();
    }
    httpClient.close(force: true);
  }

  /// Returns `true` if [uri]'s origin fell back to HTTP/1.1 after rejecting
  /// HTTP/2 negotiation.
  bool isOriginFallbackHttp1(Uri uri) =>
      _h1FallbackOrigins.contains(_originKey(uri));

  /// Returns `true` if [uri]'s origin completed an HTTP/2 `SETTINGS` handshake.
  bool isOriginConfirmedHttp2(Uri uri) =>
      _h2ConfirmedOrigins.contains(_originKey(uri));

  static const int _kMaxRedirects = 5;
  static const Duration _kH2cPrefaceTimeout = Duration(seconds: 2);

  static String _originKey(Uri uri) =>
      '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}:${uri.port}';

  bool _shouldAttemptH2(Uri uri) =>
      !_isClosed &&
      (h2ConnectionFactory != null ||
          uri.isScheme('https') ||
          uri.isScheme('http'));

  Future<_PooledH2Connection?> _getOrConnectH2(Uri uri) async {
    if (!_shouldAttemptH2(uri)) return null;
    final key = _originKey(uri);
    if (_h1FallbackOrigins.contains(key)) return null;

    final existing = _h2Pool[key];
    if (existing != null) {
      if (!existing.isDead) return existing;
      _evictH2Connection(key, existing);
    }

    final pending = _h2Connecting[key];
    if (pending != null) {
      return _awaitPendingH2(pending);
    }

    final connectFuture = _h2Connecting[key] = _establishH2Connection(key, uri);
    try {
      return await connectFuture;
    } finally {
      if (identical(_h2Connecting[key], connectFuture)) {
        unawaited(_h2Connecting.remove(key));
      }
    }
  }

  static Future<_PooledH2Connection?> _awaitPendingH2(
    Future<_PooledH2Connection?> pending,
  ) async {
    final joined = await pending;
    return (joined != null && !joined.isDead) ? joined : null;
  }

  Future<_PooledH2Connection?> _establishH2Connection(
    String key,
    Uri uri,
  ) async {
    if (_isClosed) return null;
    if (h2ConnectionFactory != null) {
      return _establishFactoryH2Connection(key, uri);
    }
    if (uri.scheme.toLowerCase() == 'http') {
      return _establishCleartextH2Connection(key, uri);
    }
    return _establishTlsH2Connection(key, uri);
  }

  Future<_PooledH2Connection?> _establishCleartextH2Connection(
    String key,
    Uri uri,
  ) async {
    final socket = await Socket.connect(
      uri.host,
      uri.port,
      timeout: connectionTimeout,
    );
    if (_isClosed) {
      _PooledH2Connection.destroySocketQuietly(socket);
      return null;
    }
    _configureTcpNoDelay(socket);
    return _negotiateCleartextH2Socket(key, socket);
  }

  Future<_PooledH2Connection?> _negotiateCleartextH2Socket(
    String key,
    Socket socket,
  ) async {
    final conn = h2.ClientTransportConnection.viaSocket(
      socket,
      settings: defaultH2ClientSettings,
    );
    try {
      await _verifyCleartextH2Preface(conn);
      _h2ConfirmedOrigins.add(key);
      final pooled = _PooledH2Connection(connection: conn, socket: socket);
      return _registerEstablishedH2Connection(key, pooled);
    } catch (_) {
      unawaited(conn.terminate().catchError((_) {}));
      _PooledH2Connection.destroySocketQuietly(socket);
      if (_h2ConfirmedOrigins.contains(key)) rethrow;
      if (!_isClosed) _h1FallbackOrigins.add(key);
      return null;
    }
  }

  static Future<void> _verifyCleartextH2Preface(
    h2.ClientTransportConnection conn,
  ) async {
    final pingFuture = conn.ping();
    pingFuture.ignore();
    await Future.any<void>([conn.onInitialPeerSettingsReceived, pingFuture])
        .timeout(_kH2cPrefaceTimeout);
  }

  Future<_PooledH2Connection?> _establishFactoryH2Connection(
    String key,
    Uri uri,
  ) async {
    final conn = await h2ConnectionFactory!(uri);
    if (conn == null) {
      if (!_isClosed) _h1FallbackOrigins.add(key);
      return null;
    }
    final pooled = _PooledH2Connection(connection: conn, socket: null);
    return _registerEstablishedH2Connection(key, pooled);
  }

  Future<_PooledH2Connection?> _establishTlsH2Connection(
    String key,
    Uri uri,
  ) async {
    SecureSocket? socket;
    try {
      socket = await SecureSocket.connect(
        uri.host,
        uri.port,
        context: securityContext,
        supportedProtocols: const ['h2', 'http/1.1'],
        onBadCertificate: onBadCertificate != null
            ? (cert) => onBadCertificate!(cert, uri.host, uri.port)
            : null,
        timeout: connectionTimeout,
      );
      if (_isClosed || socket.selectedProtocol != 'h2') {
        if (!_isClosed) _h1FallbackOrigins.add(key);
        _PooledH2Connection.destroySocketQuietly(socket);
        return null;
      }
      _configureTcpNoDelay(socket);
      final conn = h2.ClientTransportConnection.viaSocket(
        socket,
        settings: defaultH2ClientSettings,
      );
      final pooled = _PooledH2Connection(connection: conn, socket: socket);
      return _registerEstablishedH2Connection(key, pooled);
    } on TlsException {
      return _fallbackToH1OnConnectError(key, socket);
    } on SocketException {
      return _fallbackToH1OnConnectError(key, socket);
    } catch (_) {
      _PooledH2Connection.destroySocketQuietly(socket);
      rethrow;
    }
  }

  _PooledH2Connection? _fallbackToH1OnConnectError(String key, Socket? socket) {
    _PooledH2Connection.destroySocketQuietly(socket);
    if (!_isClosed) _h1FallbackOrigins.add(key);
    return null;
  }

  static void _configureTcpNoDelay(Socket socket) {
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
  }

  _PooledH2Connection? _registerEstablishedH2Connection(
    String key,
    _PooledH2Connection candidate,
  ) {
    if (_isClosed || _h1FallbackOrigins.contains(key)) {
      candidate.dispose();
      return null;
    }
    final existing = _h2Pool[key];
    if (existing != null && !existing.isDead) {
      if (!identical(existing, candidate)) {
        candidate.dispose();
      }
      return existing;
    }
    if (existing != null && !identical(existing, candidate)) {
      existing.dispose();
    }
    _h2Pool[key] = candidate;
    return candidate;
  }

  void _evictH2Connection(String key, _PooledH2Connection pooled) {
    if (identical(_h2Pool[key], pooled)) {
      _h2Pool.remove(key);
    }
    pooled.dispose();
  }

  static bool _isRedirectStatus(int statusCode) =>
      statusCode == HttpStatus.movedPermanently ||
      statusCode == HttpStatus.found ||
      statusCode == HttpStatus.seeOther ||
      statusCode == HttpStatus.temporaryRedirect ||
      statusCode == HttpStatus.permanentRedirect;

  Future<_HttpStreamResponse> _openGetStream(
    Uri uri, {
    String? rangeHeader,
  }) async {
    var currentUri = uri;
    for (int redirects = 0; redirects <= _kMaxRedirects; redirects++) {
      final res = await _openSingleGetStream(
        currentUri,
        rangeHeader: rangeHeader,
      );
      final loc = res.location;
      if (!_isRedirectStatus(res.statusCode) || loc == null || loc.isEmpty) {
        return res;
      }
      await res.abort();
      if (redirects == _kMaxRedirects) {
        throw RedirectException(
          'Redirect limit exceeded ($_kMaxRedirects)',
          const [],
        );
      }
      currentUri = currentUri.resolve(loc);
    }
    throw StateError('Unreachable');
  }

  Future<_HttpStreamResponse> _openSingleGetStream(
    Uri uri, {
    String? rangeHeader,
  }) async {
    final headers = _H2StreamExchange.buildRequestHeaders(
      uri,
      rangeHeader: rangeHeader,
    );
    var pooled = await _getOrConnectH2(uri);
    if (pooled == null) {
      return _openH1GetStream(uri, rangeHeader: rangeHeader);
    }
    var stream = await _acquireH2StreamOrEvict(uri, pooled, headers);
    if (stream == null) {
      pooled = await _getOrConnectH2(uri);
      if (pooled == null) {
        return _openH1GetStream(uri, rangeHeader: rangeHeader);
      }
      stream = await _acquireH2StreamOrEvict(uri, pooled, headers);
      if (stream == null) {
        throw h2.TransportException(
          'HTTP/2 connection to ${_originKey(uri)} is not open',
        );
      }
    }
    final activePooled = pooled;
    final key = _originKey(uri);
    final exchange = _H2StreamExchange(
      uri: uri,
      stream: stream,
      pooled: activePooled,
      onTransportError: () => _evictH2Connection(key, activePooled),
    );
    return exchange.openAndReadHeaders();
  }

  Future<h2.ClientTransportStream?> _acquireH2StreamOrEvict(
    Uri uri,
    _PooledH2Connection pooled,
    List<h2.Header> headers,
  ) async {
    final key = _originKey(uri);
    try {
      final stream = await pooled.acquireStream(headers, endStream: true);
      if (stream == null) {
        _evictH2Connection(key, pooled);
      }
      return stream;
    } catch (_) {
      _evictH2Connection(key, pooled);
      rethrow;
    }
  }

  Future<_HttpStreamResponse> _openH1GetStream(
    Uri uri, {
    String? rangeHeader,
  }) async {
    final req = await httpClient.getUrl(uri);
    if (rangeHeader != null) {
      req.headers.set(HttpHeaders.rangeHeader, rangeHeader);
    }
    final res = await req.close();
    return _HttpStreamResponse(
      statusCode: res.statusCode,
      contentLength: res.contentLength,
      body: res,
      abort: () async {
        try {
          await res.drain<void>();
        } on StateError {
          // Response stream was already listened to.
        }
      },
    );
  }

  /// Extracts the expected `manifest_sha256` (or manifest `sha256`) for any of
  /// [candidateVersions] from a parsed `releases_<platform>.json` document.
  static String? extractManifestSha256FromReleasesJson(
    Map<String, dynamic> releasesJson,
    Iterable<String> candidateVersions,
  ) {
    final candidates = candidateVersions
        .map((v) => v.trim())
        .where((v) => v.isNotEmpty)
        .toSet();
    final releases = releasesJson['releases'];
    if (releases is! List) return null;
    for (final item in releases.whereType<Map<dynamic, dynamic>>()) {
      final sha = _extractMatchingReleaseManifestSha(item, candidates);
      if (sha != null) return sha;
    }
    return null;
  }

  /// Extracts the expected `manifest_index_sha256` for any of
  /// [candidateVersions] from a parsed `releases_<platform>.json` document.
  static String? extractManifestIndexSha256FromReleasesJson(
    Map<String, dynamic> releasesJson,
    Iterable<String> candidateVersions,
  ) {
    final candidates = candidateVersions
        .map((v) => v.trim())
        .where((v) => v.isNotEmpty)
        .toSet();
    final releases = releasesJson['releases'];
    if (releases is! List) return null;
    for (final item in releases.whereType<Map<dynamic, dynamic>>()) {
      final sha = _extractMatchingReleaseManifestIndexSha(item, candidates);
      if (sha != null) return sha;
    }
    return null;
  }

  static String? _extractMatchingReleaseManifestIndexSha(
    Map<dynamic, dynamic> item,
    Set<String> candidates,
  ) {
    final ver = item['version']?.toString().trim();
    final hash = item['hash']?.toString().trim();
    if (!candidates.contains(ver) && !candidates.contains(hash)) {
      return null;
    }
    final indexSha =
        item['manifest_index_sha256']?.toString().trim() ??
        item['manifestIndexSha256']?.toString().trim();
    if (indexSha != null && indexSha.isNotEmpty) {
      return cleanHashPrefix(indexSha).toLowerCase();
    }
    return null;
  }

  static String? _extractMatchingReleaseManifestSha(
    Map<dynamic, dynamic> item,
    Set<String> candidates,
  ) {
    final ver = item['version']?.toString().trim();
    final hash = item['hash']?.toString().trim();
    if (!candidates.contains(ver) && !candidates.contains(hash)) {
      return null;
    }
    final manifestSha =
        item['manifest_sha256']?.toString().trim() ??
        item['manifestSha256']?.toString().trim();
    if (manifestSha != null && manifestSha.isNotEmpty) {
      return cleanHashPrefix(manifestSha).toLowerCase();
    }
    final archive = item['archive']?.toString().toLowerCase() ?? '';
    final sha = item['sha256']?.toString().trim();
    if (sha != null && sha.isNotEmpty && _isManifestArchivePath(archive)) {
      return cleanHashPrefix(sha).toLowerCase();
    }
    return null;
  }

  static bool _isManifestArchivePath(String archive) =>
      archive.isEmpty ||
      archive.endsWith('.fb.zst') ||
      archive.endsWith('.fb') ||
      archive.endsWith('.json');

  /// Fetches a release manifest from the server into [destinationFile].
  /// Prioritizes pre-compressed .fb.zst over raw .fb and legacy .db formats.
  /// Supports resolving via primary [version], [engineContentSha], and [fallbackVersions].
  ///
  /// Cryptographically verifies the SHA-256 digest of the downloaded manifest
  /// against [expectedSha256], [releasesJson], or `releases_<platform>.json`
  /// on [serverUrl] before decompressing or deserializing it.
  Future<File> fetchManifest({
    required Uri serverUrl,
    required String version,
    required File destinationFile,
    String? engineContentSha,
    List<String>? fallbackVersions,
    String? expectedSha256,
    String? expectedIndexSha256,
    Map<String, dynamic>? releasesJson,
    bool requireManifestSha256 = false,
    ComponentFilter? filter,
  }) async {
    final trace = tracer ?? TraceRecorder.instance;
    return trace.traceAsync('fetch_manifest', () async {
      if (!destinationFile.parent.existsSync()) {
        destinationFile.parent.createSync(recursive: true);
      }

      final versionsToTry = _buildVersionsToTry(
        version,
        engineContentSha: engineContentSha,
        fallbackVersions: fallbackVersions,
      );
      final resolvedExpectedSha = await _resolveExpectedManifestSha(
        serverUrl,
        versionsToTry,
        expectedSha256: expectedSha256,
        releasesJson: releasesJson,
      );
      final resolvedExpectedIndexSha =
          (expectedIndexSha256 != null && expectedIndexSha256.trim().isNotEmpty)
          ? cleanHashPrefix(expectedIndexSha256.trim()).toLowerCase()
          : ((expectedSha256 != null && expectedSha256.trim().isNotEmpty)
                ? null
                : await _resolveExpectedManifestIndexSha(
                    serverUrl,
                    versionsToTry,
                    releasesJson: releasesJson,
                  ));
      _checkRequireManifestSha256(
        requireManifestSha256: requireManifestSha256,
        resolvedExpectedSha: resolvedExpectedSha,
        version: version,
        serverUrl: serverUrl,
      );

      final candidateUris = _buildCandidateManifestUris(
        serverUrl,
        versionsToTry,
      );

      if (filter != null) {
        final rangeFile = await _attemptShardedRangeFetch(
          candidateUris: candidateUris,
          destinationFile: destinationFile,
          filter: filter,
          expectedSha256: resolvedExpectedSha,
          expectedIndexSha: resolvedExpectedIndexSha,
        );
        if (rangeFile != null) {
          return destinationFile;
        }
      }

      final (
        rawDownloadedBytes,
        matchedUri,
      ) = await _downloadFirstCandidateManifest(
        serverUrl,
        version,
        candidateUris,
      );
      lastManifestWireBytes = rawDownloadedBytes.length;

      _verifyManifestDigest(
        version: version,
        rawBytes: rawDownloadedBytes,
        matchedUri: matchedUri,
        destinationFile: destinationFile,
        resolvedExpectedSha: resolvedExpectedSha,
      );

      final decoded = _decodeManifestPayload(
        rawDownloadedBytes,
        matchedUri,
        filter: filter,
      );
      _writeConvertedManifest(destinationFile, decoded);
      return destinationFile;
    }, category: 'http');
  }

  static void _checkRequireManifestSha256({
    required bool requireManifestSha256,
    required String? resolvedExpectedSha,
    required String version,
    required Uri serverUrl,
  }) {
    if (!requireManifestSha256) return;
    if (resolvedExpectedSha == null || resolvedExpectedSha.isEmpty) {
      throw ManifestVerificationException(
        'Manifest SHA-256 verification required for $version from $serverUrl, '
        'but no expected SHA-256 digest was provided or found in releases.json',
        source: serverUrl.toString(),
      );
    }
  }

  Future<File?> _attemptShardedRangeFetch({
    required List<Uri> candidateUris,
    required File destinationFile,
    required ComponentFilter filter,
    required String? expectedSha256,
    required String? expectedIndexSha,
  }) async {
    for (final candidateUri in candidateUris) {
      if (!candidateUri.path.endsWith('.fb.zst')) {
        continue;
      }
      try {
        final rangeResult = await _tryFetchShardedManifestViaRange(
          uri: candidateUri,
          destinationFile: destinationFile,
          filter: filter,
          expectedSha256: expectedSha256,
          expectedIndexSha: expectedIndexSha,
        );
        if (rangeResult != null) {
          return destinationFile;
        }
      } on ManifestVerificationException {
        rethrow;
      } catch (_) {
        // Range probe failed; continue to fallback
      }
    }
    return null;
  }

  static List<String> _buildVersionsToTry(
    String version, {
    String? engineContentSha,
    List<String>? fallbackVersions,
  }) {
    final trimmedSha = engineContentSha?.trim();
    return <String>[
      version,
      if (trimmedSha != null && trimmedSha.isNotEmpty && trimmedSha != version)
        trimmedSha,
      if (fallbackVersions != null) ...fallbackVersions,
    ];
  }

  Future<String?> _resolveExpectedManifestSha(
    Uri serverUrl,
    List<String> versionsToTry, {
    String? expectedSha256,
    Map<String, dynamic>? releasesJson,
  }) async {
    if (expectedSha256 != null && expectedSha256.trim().isNotEmpty) {
      return cleanHashPrefix(expectedSha256.trim()).toLowerCase();
    }
    if (releasesJson != null) {
      return extractManifestSha256FromReleasesJson(releasesJson, versionsToTry);
    }
    return _probeReleasesJsonForSha(serverUrl, versionsToTry);
  }

  Future<String?> _probeReleasesJsonForSha(
    Uri serverUrl,
    List<String> versionsToTry,
  ) async {
    final currentPlatform = Platform.isMacOS
        ? 'macos'
        : (Platform.isWindows ? 'windows' : 'linux');
    final releaseJsonPaths = <String>{
      '/releases_$currentPlatform.json',
      '/releases_linux.json',
      '/releases_macos.json',
      '/releases_windows.json',
      '/releases.json',
    };
    for (final relPath in releaseJsonPaths) {
      final sha = await _tryFetchReleasesJsonSha(
        serverUrl.resolve(relPath),
        versionsToTry,
      );
      if (sha != null) return sha;
    }
    return null;
  }

  Future<String?> _tryFetchReleasesJsonSha(
    Uri uri,
    List<String> versionsToTry,
  ) async {
    try {
      final res = await _openGetStream(uri);
      if (res.statusCode != HttpStatus.ok) {
        await res.abort();
        return null;
      }
      final bytes = await _readResponseBytesBounded(
        res,
        kMaxReleasesJsonBytes,
        'releases.json',
      );
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, dynamic>) {
        return extractManifestSha256FromReleasesJson(decoded, versionsToTry);
      }
    } catch (_) {}
    return null;
  }

  Future<String?> _resolveExpectedManifestIndexSha(
    Uri serverUrl,
    List<String> versionsToTry, {
    Map<String, dynamic>? releasesJson,
  }) async {
    if (releasesJson != null) {
      return extractManifestIndexSha256FromReleasesJson(
        releasesJson,
        versionsToTry,
      );
    }
    return _probeReleasesJsonForIndexSha(serverUrl, versionsToTry);
  }

  Future<String?> _probeReleasesJsonForIndexSha(
    Uri serverUrl,
    List<String> versionsToTry,
  ) async {
    final currentPlatform = Platform.isMacOS
        ? 'macos'
        : (Platform.isWindows ? 'windows' : 'linux');
    final releaseJsonPaths = <String>{
      '/releases_$currentPlatform.json',
      '/releases_linux.json',
      '/releases_macos.json',
      '/releases_windows.json',
      '/releases.json',
    };
    for (final relPath in releaseJsonPaths) {
      final sha = await _tryFetchReleasesJsonIndexSha(
        serverUrl.resolve(relPath),
        versionsToTry,
      );
      if (sha != null) return sha;
    }
    return null;
  }

  Future<String?> _tryFetchReleasesJsonIndexSha(
    Uri uri,
    List<String> versionsToTry,
  ) async {
    try {
      final res = await _openGetStream(uri);
      if (res.statusCode != HttpStatus.ok) {
        await res.abort();
        return null;
      }
      final bytes = await _readResponseBytesBounded(
        res,
        kMaxReleasesJsonBytes,
        'releases.json',
      );
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, dynamic>) {
        return extractManifestIndexSha256FromReleasesJson(
          decoded,
          versionsToTry,
        );
      }
    } catch (_) {}
    return null;
  }

  static List<Uri> _buildCandidateManifestUris(
    Uri serverUrl,
    List<String> versionsToTry,
  ) {
    final candidateUris = <Uri>[];
    const suffixes = <String>['.fb.zst', '.fb', '.json', '.db'];
    for (final v in versionsToTry) {
      final enc = Uri.encodeComponent(v);
      for (final ext in suffixes) {
        candidateUris.add(serverUrl.resolve('/manifests/manifest_$enc$ext'));
        candidateUris.add(serverUrl.resolve('/manifests/$enc$ext'));
        candidateUris.add(serverUrl.resolve('/manifest_$enc$ext'));
        candidateUris.add(serverUrl.resolve('/$enc$ext'));
      }
    }
    return candidateUris;
  }

  Future<(Uint8List, Uri)> _downloadFirstCandidateManifest(
    Uri serverUrl,
    String version,
    List<Uri> candidateUris,
  ) async {
    for (final uri in candidateUris) {
      try {
        final res = await _openGetStream(uri);
        if (res.statusCode == HttpStatus.ok) {
          final bytes = await _readResponseBytesBounded(
            res,
            kMaxManifestBytes,
            'Manifest',
          );
          return (bytes, uri);
        }
        await res.abort();
      } on StateError {
        rethrow;
      } catch (_) {}
    }
    throw HttpException(
      'Failed to download manifest for version $version from $serverUrl (HTTP 404 on candidate URLs)',
      uri: serverUrl,
    );
  }

  static void _verifyManifestDigest({
    required String version,
    required Uint8List rawBytes,
    required Uri matchedUri,
    required File destinationFile,
    required String? resolvedExpectedSha,
  }) {
    if (resolvedExpectedSha == null || resolvedExpectedSha.isEmpty) return;
    final actualRawSha = cleanHashPrefix(CryptoFfi.computeSha256(rawBytes))
        .toLowerCase();
    if (actualRawSha == resolvedExpectedSha) return;

    if (destinationFile.existsSync()) {
      try {
        destinationFile.deleteSync();
      } catch (_) {}
    }
    throw ManifestVerificationException(
      'Manifest SHA-256 verification failed for $version from $matchedUri: '
      'expected $resolvedExpectedSha, got $actualRawSha',
      source: matchedUri.toString(),
    );
  }

  static _DecodedManifestPayload _decodeManifestPayload(
    Uint8List rawDownloadedBytes,
    Uri matchedUri, {
    ComponentFilter? filter,
    ProjectProfile? profile,
  }) {
    if (ShardedManifestCodec.isSkippablePmsiFrame(rawDownloadedBytes)) {
      final manifest = ShardedManifestCodec.decode(
        rawDownloadedBytes,
        filter: filter,
        profile: profile,
      );
      return (
        manifest: manifest,
        rawBytes: rawDownloadedBytes,
        decompressedBytes: rawDownloadedBytes,
        isZstd: true,
        isJson: false,
      );
    }
    final isZstd =
        matchedUri.path.endsWith('.zst') || _hasZstdMagic(rawDownloadedBytes);
    final decompressedBytes = isZstd
        ? TriPathDispatcher.decompressZstd(rawDownloadedBytes)
        : rawDownloadedBytes;
    final isJson =
        matchedUri.path.endsWith('.json') ||
        (decompressedBytes.isNotEmpty && decompressedBytes[0] == 0x7B);
    final ReleaseManifest unparsedManifest = isJson
        ? ReleaseManifest.fromJson(
            jsonDecode(utf8.decode(decompressedBytes)) as Map<String, dynamic>,
          )
        : ManifestFlatBuffer.deserialize(decompressedBytes);
    final manifest = filter != null
        ? (profile ?? ProjectProfile.detectForManifest(unparsedManifest))
              .clientHooks
              .normalizeManifestForFilter(unparsedManifest, filter)
        : unparsedManifest;
    return (
      manifest: manifest,
      rawBytes: rawDownloadedBytes,
      decompressedBytes: decompressedBytes,
      isZstd: isZstd,
      isJson: isJson,
    );
  }

  static bool _hasZstdMagic(Uint8List bytes) {
    if (bytes.length < 4) return false;
    final isStandard =
        bytes[0] == 0x28 &&
        bytes[1] == 0xB5 &&
        bytes[2] == 0x2F &&
        bytes[3] == 0xFD;
    if (isStandard) return true;
    return ShardedManifestCodec.isSkippablePmsiFrame(bytes);
  }

  static const int kMaxPmsiIndexFrameBytes = 64 * 1024;

  Future<File?> _tryFetchShardedManifestViaRange({
    required Uri uri,
    required File destinationFile,
    required ComponentFilter filter,
    String? expectedSha256,
    String? expectedIndexSha,
  }) async {
    final probeRes = await _openGetStream(uri, rangeHeader: 'bytes=0-4095');

    if (probeRes.statusCode == HttpStatus.ok) {
      return _handleFullGetResponse(
        probeRes: probeRes,
        uri: uri,
        destinationFile: destinationFile,
        filter: filter,
        expectedSha256: expectedSha256,
      );
    }

    if (probeRes.statusCode != HttpStatus.partialContent) {
      await probeRes.abort();
      return null;
    }

    final probeBytes = await _readResponseBytesBounded(
      probeRes,
      kMaxManifestBytes,
      'Manifest probe',
    );

    if (!ShardedManifestCodec.isSkippablePmsiFrame(probeBytes)) {
      return null;
    }

    final indexBytes = await _loadIndexBytes(uri, probeBytes);
    if (indexBytes == null) return null;

    final PmsiDirectory dir;
    try {
      dir = ShardedManifestCodec.parseDirectory(indexBytes);
    } on FormatException catch (e) {
      throw PackDownloadIntegrityException(
        'Failed to verify PMSI shard directory: ${e.message}',
        source: uri.toString(),
        uri: uri,
      );
    }

    final selected = dir.selectShards(filter);
    final allShardsSelected = selected.length == dir.shards.length;

    final indexDigest = sha256.convert(indexBytes).toString().toLowerCase();

    if (expectedIndexSha != null && indexDigest != expectedIndexSha) {
      throw PackDownloadIntegrityException(
        'PMSI shard index SHA-256 mismatch for $uri: expected $expectedIndexSha, got $indexDigest',
        source: uri.toString(),
        uri: uri,
      );
    }

    if (!allShardsSelected) {
      final indexMatchesPinned =
          (expectedIndexSha != null && indexDigest == expectedIndexSha) ||
          (expectedSha256 != null && indexDigest == expectedSha256);
      if (!indexMatchesPinned && expectedSha256 != null) {
        return null;
      }
    }

    final coalescedRanges = dir.coalesceRanges(
      selected,
      maxGapBytes: defaultCoalesceGapThreshold,
    );

    final (:wireBytes, :framesByIndex) = await _fetchShardFrames(
      uri: uri,
      indexBytesLength: indexBytes.length,
      coalescedRanges: coalescedRanges,
    );

    lastManifestWireBytes = wireBytes;

    if (allShardsSelected) {
      final fullBytes = _assembleFullManifestFile(
        dir,
        indexBytes,
        framesByIndex,
      );
      _verifyManifestDigest(
        version: uri.path,
        rawBytes: fullBytes,
        matchedUri: uri,
        destinationFile: destinationFile,
        resolvedExpectedSha: expectedSha256,
      );
      _writeRangeFetchedManifest(destinationFile, fullBytes, filter);
      return destinationFile;
    }

    final subsetFileBytes = ShardedManifestCodec.reconstructSubsetFile(
      originalDirectory: dir,
      selectedShards: selected,
      compressedFramesByShardIndex: framesByIndex,
    );
    _writeRangeFetchedManifest(destinationFile, subsetFileBytes, filter);
    return destinationFile;
  }

  Future<File> _handleFullGetResponse({
    required _HttpStreamResponse probeRes,
    required Uri uri,
    required File destinationFile,
    required ComponentFilter filter,
    String? expectedSha256,
  }) async {
    final fullBytes = await _readResponseBytesBounded(
      probeRes,
      kMaxManifestBytes,
      'Manifest',
    );
    if (!_hasZstdMagic(fullBytes)) {
      throw const FormatException(
        'Downloaded manifest is not Zstandard compressed',
      );
    }
    _verifyManifestDigest(
      version: uri.path,
      rawBytes: fullBytes,
      matchedUri: uri,
      destinationFile: destinationFile,
      resolvedExpectedSha: expectedSha256,
    );
    final decoded = _decodeManifestPayload(fullBytes, uri, filter: filter);
    _writeConvertedManifest(destinationFile, decoded);
    lastManifestWireBytes = fullBytes.length;
    return destinationFile;
  }

  Future<Uint8List?> _loadIndexBytes(Uri uri, Uint8List probeBytes) async {
    final payloadSize = ByteData.sublistView(probeBytes)
        .getUint32(4, Endian.little);
    if (payloadSize > kMaxPmsiIndexFrameBytes - 8) {
      return null;
    }
    final indexFrameBytes = 8 + payloadSize;
    if (probeBytes.length >= indexFrameBytes) return probeBytes;

    final extraRes = await _openGetStream(
      uri,
      rangeHeader: 'bytes=${probeBytes.length}-${indexFrameBytes - 1}',
    );
    if (extraRes.statusCode != HttpStatus.partialContent) {
      await extraRes.abort();
      return null;
    }
    final extraBytes = await _readResponseBytesBounded(
      extraRes,
      kMaxPmsiIndexFrameBytes,
      'Manifest header extension',
    );
    if (extraBytes.length != indexFrameBytes - probeBytes.length) {
      return null;
    }
    final combined = Uint8List(indexFrameBytes);
    combined.setRange(0, probeBytes.length, probeBytes);
    combined.setRange(probeBytes.length, indexFrameBytes, extraBytes);
    return combined;
  }

  Future<({int wireBytes, Map<int, Uint8List> framesByIndex})>
  _fetchShardFrames({
    required Uri uri,
    required int indexBytesLength,
    required List<CoalescedByteRange> coalescedRanges,
  }) async {
    var totalWire = indexBytesLength;
    final frames = <int, Uint8List>{};

    for (final range in coalescedRanges) {
      final rangeRes = await _openGetStream(
        uri,
        rangeHeader: 'bytes=${range.start}-${range.endInclusive}',
      );
      if (rangeRes.statusCode != HttpStatus.partialContent) {
        await rangeRes.abort();
        throw HttpException(
          'HTTP Range request failed with status ${rangeRes.statusCode}',
          uri: uri,
        );
      }
      final rangeBytes = await _readResponseBytesBounded(
        rangeRes,
        kMaxManifestBytes,
        'Manifest range',
      );
      final expectedLength = range.endInclusive - range.start + 1;
      if (rangeBytes.length != expectedLength) {
        throw PackDownloadIntegrityException(
          'HTTP Range length mismatch: expected $expectedLength, got ${rangeBytes.length}',
          source: uri.toString(),
          uri: uri,
        );
      }
      totalWire += rangeBytes.length;

      _extractAndVerifyShardFrames(
        uri: uri,
        range: range,
        rangeBytes: rangeBytes,
        outFrames: frames,
      );
    }

    return (wireBytes: totalWire, framesByIndex: frames);
  }

  static void _extractAndVerifyShardFrames({
    required Uri uri,
    required CoalescedByteRange range,
    required Uint8List rangeBytes,
    required Map<int, Uint8List> outFrames,
  }) {
    for (final s in range.shards) {
      final startInChunk = s.byteOffset - range.start;
      final endInChunk = startInChunk + s.byteLength;
      if (startInChunk < 0 || endInChunk > rangeBytes.length) {
        throw PackDownloadIntegrityException(
          'Shard frame bounds invalid in range response',
          source: uri.toString(),
          uri: uri,
        );
      }
      final frameBytes = Uint8List.sublistView(
        rangeBytes,
        startInChunk,
        endInChunk,
      );
      final computedSha = sha256.convert(frameBytes).bytes;
      for (var i = 0; i < 32; i++) {
        if (computedSha[i] != s.frameSha256[i]) {
          throw PackDownloadIntegrityException(
            'Shard ${s.index} frame SHA-256 digest mismatch from $uri',
            source: uri.toString(),
            uri: uri,
          );
        }
      }
      outFrames[s.index] = Uint8List.fromList(frameBytes);
    }
  }

  static Uint8List _assembleFullManifestFile(
    PmsiDirectory dir,
    Uint8List indexBytes,
    Map<int, Uint8List> framesByIndex,
  ) {
    if (dir.totalFileBytes > kMaxManifestBytes) {
      throw const FormatException(
        'PMSI total file bytes exceeds maximum manifest size',
      );
    }
    final fullBytes = Uint8List(dir.totalFileBytes);
    fullBytes.setRange(0, dir.indexFrameBytes, indexBytes);
    for (final s in dir.shards) {
      final frame = framesByIndex[s.index]!;
      fullBytes.setRange(s.byteOffset, s.byteOffset + s.byteLength, frame);
    }
    return fullBytes;
  }

  static void _writeRangeFetchedManifest(
    File destinationFile,
    Uint8List pmsiBytes,
    ComponentFilter filter,
  ) {
    final destLower = destinationFile.path.toLowerCase();
    if (destLower.endsWith('.json') ||
        destLower.endsWith('.fb') ||
        destLower.endsWith('.fbs')) {
      final manifest = ShardedManifestCodec.decode(pmsiBytes, filter: filter);
      if (destLower.endsWith('.json')) {
        destinationFile.writeAsStringSync(manifest.toPrettyJson());
      } else {
        destinationFile.writeAsBytesSync(
          ManifestFlatBuffer.serialize(manifest),
        );
      }
      return;
    }
    destinationFile.writeAsBytesSync(pmsiBytes);
  }

  static void _writeConvertedManifest(
    File destinationFile,
    _DecodedManifestPayload payload,
  ) {
    final destLower = destinationFile.path.toLowerCase();
    if (destLower.endsWith('.json')) {
      destinationFile.writeAsStringSync(payload.manifest.toPrettyJson());
      return;
    }
    if (destLower.endsWith('.fb') || destLower.endsWith('.fbs')) {
      destinationFile.writeAsBytesSync(_manifestFlatBufferBytes(payload));
      return;
    }
    if (destLower.endsWith('.fb.zst') || destLower.endsWith('.zst')) {
      final zstBytes = (payload.isZstd && !payload.isJson)
          ? payload.rawBytes
          : TriPathDispatcher.compressZstd(_manifestFlatBufferBytes(payload));
      destinationFile.writeAsBytesSync(zstBytes);
      return;
    }
    destinationFile.writeAsBytesSync(payload.rawBytes);
  }

  static Uint8List _manifestFlatBufferBytes(_DecodedManifestPayload payload) =>
      payload.isJson ||
          ShardedManifestCodec.isSkippablePmsiFrame(payload.decompressedBytes)
      ? ManifestFlatBuffer.serialize(payload.manifest)
      : payload.decompressedBytes;

  static Future<Uint8List> _readResponseBytesBounded(
    _HttpStreamResponse response,
    int maxBytes,
    String label,
  ) async {
    if (response.contentLength > maxBytes) {
      await response.abort();
      throw StateError(
        '$label response content-length (${response.contentLength}) exceeds maximum allowed $maxBytes bytes',
      );
    }
    final bb = BytesBuilder(copy: false);
    int total = 0;
    await for (final chunk in response.body) {
      total += chunk.length;
      if (total > maxBytes) {
        await response.abort();
        throw StateError(
          '$label response stream exceeded maximum allowed $maxBytes bytes',
        );
      }
      bb.add(chunk);
    }
    return bb.takeBytes();
  }

  /// Fetches and parses the [PackfileHeader] and TOC from the server using HTTP Range requests.
  Future<PackfileHeader> fetchPackHeader({
    required Uri serverUrl,
    required String version,
    String? packUrl,
    String? engineContentSha,
    bool? allowCrossOriginPackUrl,
  }) async {
    final (header, _, _) = await _fetchPackHeaderWithUri(
      serverUrl: serverUrl,
      version: version,
      targetUris: _buildCandidatePackUris(
        serverUrl,
        version,
        packUrl: packUrl,
        engineContentSha: engineContentSha,
        allowCrossOriginPackUrl: allowCrossOriginPackUrl,
      ),
    );
    return header;
  }

  /// Fetches the [PackfileHeader] from the first responsive candidate in
  /// [targetUris], returning the header together with the URI that served it
  /// and the number of TOC wire bytes transferred.
  Future<(PackfileHeader, Uri, int)> _fetchPackHeaderWithUri({
    required Uri serverUrl,
    required String version,
    required List<Uri> targetUris,
  }) async {
    final trace = tracer ?? TraceRecorder.instance;
    return trace.traceAsync('fetch_pack_header', () async {
      final (initialBytes, matchedUri) = await _fetchInitialPackHeaderPrefix(
        version,
        serverUrl,
        targetUris,
      );
      final expectedHeaderSize = _parseExpectedPackHeaderSize(
        initialBytes,
        matchedUri,
      );
      if (expectedHeaderSize == kPackHeaderFixedSize) {
        final tocWireBytes = initialBytes.length;
        lastTocWireBytes = tocWireBytes;
        return (
          PackfileReader.parseHeader(
            initialBytes.sublist(0, kPackHeaderFixedSize),
          ),
          matchedUri,
          tocWireBytes,
        );
      }

      final needsRemainder = initialBytes.length < expectedHeaderSize;
      final fullHeaderBytes = needsRemainder
          ? await _fetchRemainingPackHeaderBytes(
              matchedUri,
              initialBytes,
              expectedHeaderSize,
            )
          : Uint8List.sublistView(initialBytes, 0, expectedHeaderSize);
      // The initial prefix request may return more than the header; every
      // byte of both responses crossed the wire.
      final tocWireBytes = needsRemainder
          ? fullHeaderBytes.length
          : initialBytes.length;
      lastTocWireBytes = tocWireBytes;

      final parsed = PackfileReader.parseHeader(fullHeaderBytes);
      _recordParsedPackHeaderMetadata(parsed);
      return (parsed, matchedUri, tocWireBytes);
    }, category: 'http');
  }

  static int _parseExpectedPackHeaderSize(
    Uint8List initialBytes,
    Uri matchedUri,
  ) {
    if (initialBytes.length < kPackHeaderFixedSize) {
      throw FormatException('Truncated packfile header from $matchedUri');
    }
    final bd = ByteData.sublistView(initialBytes);
    final entryCount = bd.getUint32(8, Endian.little);
    final metadataSize = bd.getUint32(12, Endian.little);
    final compressedTocSize = bd.getUint32(16, Endian.little);
    if (entryCount == 0 && metadataSize == 0) {
      return kPackHeaderFixedSize;
    }
    if (metadataSize > kMaxPackHeaderSectionBytes ||
        compressedTocSize > kMaxPackHeaderSectionBytes) {
      throw FormatException(
        'Packfile header section size exceeds maximum allowed ($kMaxPackHeaderSectionBytes bytes)',
      );
    }
    final expectedHeaderSize =
        kPackHeaderFixedSize + metadataSize + compressedTocSize;
    if (expectedHeaderSize > kMaxPackHeaderBytes) {
      throw FormatException(
        'Packfile header size $expectedHeaderSize exceeds maximum allowed $kMaxPackHeaderBytes bytes',
      );
    }
    return expectedHeaderSize;
  }

  List<Uri> _buildCandidatePackUris(
    Uri serverUrl,
    String version, {
    String? packUrl,
    String? engineContentSha,
    bool? allowCrossOriginPackUrl,
  }) {
    final effectiveAllowCrossOrigin =
        allowCrossOriginPackUrl ?? this.allowCrossOriginPackUrl;
    final targetUris = <Uri>[];
    if (packUrl != null && packUrl.isNotEmpty) {
      targetUris.add(
        _resolveAndValidatePackUrl(
          serverUrl,
          packUrl,
          allowCrossOriginPackUrl: effectiveAllowCrossOrigin,
        ),
      );
    }
    final encodedVer = Uri.encodeComponent(version);
    targetUris.add(serverUrl.resolve('/packs/$encodedVer.pack'));
    targetUris.add(serverUrl.resolve('/$encodedVer.pack'));
    final trimmedSha = engineContentSha?.trim();
    if (trimmedSha != null && trimmedSha.isNotEmpty && trimmedSha != version) {
      final encodedSha = Uri.encodeComponent(trimmedSha);
      targetUris.add(serverUrl.resolve('/packs/$encodedSha.pack'));
      targetUris.add(serverUrl.resolve('/$encodedSha.pack'));
    }
    return targetUris;
  }

  static Uri _resolveAndValidatePackUrl(
    Uri serverUrl,
    String packUrl, {
    required bool allowCrossOriginPackUrl,
  }) {
    final isAbsoluteHttp =
        packUrl.startsWith('http://') || packUrl.startsWith('https://');
    final resolved = isAbsoluteHttp
        ? Uri.parse(packUrl)
        : serverUrl.resolve(packUrl);
    if (!allowCrossOriginPackUrl && !_hasSameOrigin(serverUrl, resolved)) {
      throw ArgumentError.value(
        packUrl,
        'packUrl',
        'Cross-origin packUrl "$resolved" does not match serverUrl "$serverUrl"',
      );
    }
    return resolved;
  }

  static bool _hasSameOrigin(Uri serverUrl, Uri candidate) {
    if (serverUrl.scheme.toLowerCase() != candidate.scheme.toLowerCase()) {
      return false;
    }
    if (serverUrl.host.toLowerCase() != candidate.host.toLowerCase()) {
      return false;
    }
    return serverUrl.port == candidate.port;
  }

  Future<(Uint8List, Uri)> _fetchInitialPackHeaderPrefix(
    String version,
    Uri serverUrl,
    List<Uri> targetUris,
  ) async {
    for (final uri in targetUris) {
      try {
        final res = await _openGetStream(uri, rangeHeader: 'bytes=0-65535');
        if (res.statusCode == HttpStatus.partialContent ||
            res.statusCode == HttpStatus.ok) {
          final bytes = await _readResponseBytesBounded(
            res,
            kMaxPackHeaderBytes,
            'Packfile header',
          );
          return (bytes, uri);
        }
        await res.abort();
      } on StateError {
        rethrow;
      } catch (_) {}
    }
    throw HttpException(
      'Failed to fetch packfile header for $version from $serverUrl (HTTP 404 on candidate pack URLs)',
      uri: targetUris.first,
    );
  }

  Future<Uint8List> _fetchRemainingPackHeaderBytes(
    Uri matchedUri,
    Uint8List initialBytes,
    int expectedHeaderSize,
  ) async {
    if (expectedHeaderSize > kMaxPackHeaderBytes) {
      throw StateError(
        'Packfile header size $expectedHeaderSize exceeds maximum allowed $kMaxPackHeaderBytes bytes',
      );
    }
    final res2 = await _openGetStream(
      matchedUri,
      rangeHeader: 'bytes=${initialBytes.length}-${expectedHeaderSize - 1}',
    );

    if (res2.statusCode == HttpStatus.ok) {
      await res2.abort();
      throw StateError(
        'Server returned HTTP 200 OK instead of 206 Partial Content for non-zero pack header range [${initialBytes.length}..${expectedHeaderSize - 1}] from $matchedUri',
      );
    }
    if (res2.statusCode != HttpStatus.partialContent) {
      await res2.abort();
      throw HttpException(
        'Failed to fetch packfile TOC from $matchedUri (HTTP ${res2.statusCode})',
        uri: matchedUri,
      );
    }

    final remainingNeeded = expectedHeaderSize - initialBytes.length;
    final remBytes = await _readResponseBytesBounded(
      res2,
      remainingNeeded,
      'Packfile TOC remainder',
    );
    final fullHeaderBytes = Uint8List(initialBytes.length + remBytes.length);
    fullHeaderBytes.setRange(0, initialBytes.length, initialBytes);
    fullHeaderBytes.setRange(
      initialBytes.length,
      fullHeaderBytes.length,
      remBytes,
    );
    return fullHeaderBytes;
  }

  void _recordParsedPackHeaderMetadata(PackfileHeader parsed) {
    if (parsed.sourcePackages.isNotEmpty) {
      lastPackHeaderSourcePackages = parsed.sourcePackages;
    }
    if (parsed.infoBlock.isNotEmpty) {
      lastPackHeaderInfoBlock = parsed.infoBlock;
    }
  }

  /// Downloads all [missingChunks] from the packfile on the server and stores them in [clientDb].
  /// Utilizes range coalescing and concurrent requests for high network throughput.
  /// When [chunkEntries] is provided with direct pack offsets (Zero-TOC), TOC download is eliminated.
  Future<PackDownloadStats> downloadMissingChunks({
    required Uri serverUrl,
    required String version,
    required List<MissingChunk> missingChunks,
    required ClientCasDb clientDb,
    String? packUrl,
    String? engineContentSha,
    Map<String, PackEntry>? chunkEntries,
    int? maxConcurrentRequests,
    int? coalesceGapThreshold,
    bool? allowCrossOriginPackUrl,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    if (missingChunks.isEmpty) {
      return PackDownloadStats(
        totalChunks: 0,
        totalBytes: 0,
        httpRequests: 0,
        duration: Duration.zero,
      );
    }

    final stopwatch = clock.stopwatch()..start();
    final trace = tracer ?? TraceRecorder.instance;
    final totalExpected = missingChunks.length;
    final canonicalEntries = chunkEntries != null
        ? CanonicalHashMap<PackEntry>(chunkEntries)
        : null;

    return trace.traceAsync('download_missing_chunks', () async {
      final relInfo = clientDb.getReleaseInfo(version);
      final dictHashBlob = relInfo?.dictHash;
      final canUseZeroToc = _canUseZeroTocForMissingChunks(
        missingChunks,
        canonicalEntries,
        dictHashBlob: dictHashBlob,
        clientDb: clientDb,
      );
      final (:header, :pack, :tocWireBytes) = await _resolvePackHeaderAndUri(
        serverUrl: serverUrl,
        version: version,
        canUseZeroToc: canUseZeroToc,
        packUrl: packUrl,
        engineContentSha: engineContentSha,
        allowCrossOriginPackUrl: allowCrossOriginPackUrl,
      );

      final sink = _DbChunkAccumulator(
        clientDb: clientDb,
        totalExpected: totalExpected,
        onProgress: onProgress,
      );
      final zdict = await _resolveDbZdict(
        pack: pack,
        dictHashBlob: dictHashBlob,
        clientDb: clientDb,
        chunkEntries: canonicalEntries,
        header: header,
        sink: sink,
      );

      final entriesToFetch = _resolveMissingChunkEntriesForDb(
        version: version,
        missingChunks: missingChunks,
        dictHashBlob: dictHashBlob,
        clientDb: clientDb,
        chunkEntries: canonicalEntries,
        header: header,
      );
      final groups = _coalescePackEntries(
        entriesToFetch,
        coalesceGapThreshold ?? defaultCoalesceGapThreshold,
      );
      sink.httpRequests += await _runBoundedRangePool(
        pack: pack,
        groups: groups,
        zdict: zdict,
        maxConcurrentRequests:
            maxConcurrentRequests ?? defaultMaxConcurrentRequests,
        returnOffHeap: false,
        onGroupCompleted: sink.record,
      );

      stopwatch.stop();
      return sink.toStats(stopwatch.elapsed, tocWireBytes: tocWireBytes);
    }, category: 'http');
  }

  /// Whether every missing chunk, and the release's Zstd dictionary unless it
  /// is already stored locally, has Zero-TOC pack coordinates.
  static bool _canUseZeroTocForMissingChunks(
    List<MissingChunk> missingChunks,
    CanonicalHashMap<PackEntry>? canonicalEntries, {
    required Uint8List? dictHashBlob,
    required ClientCasDb clientDb,
  }) {
    if (canonicalEntries == null) return false;
    if (dictHashBlob != null &&
        dictHashBlob.isNotEmpty &&
        !clientDb.hasChunk(dictHashBlob) &&
        !canonicalEntries.containsCanonical(bytesToHex(dictHashBlob))) {
      return false;
    }
    return missingChunks.every(
      (mc) =>
          canonicalEntries.containsCanonical(bytesToHex(mc.hashBlob)) ||
          canonicalEntries.containsCanonical(mc.hashHex),
    );
  }

  Future<Uint8List?> _resolveDbZdict({
    required _PackUriSelector pack,
    required Uint8List? dictHashBlob,
    required ClientCasDb clientDb,
    required CanonicalHashMap<PackEntry>? chunkEntries,
    required PackfileHeader? header,
    required _DbChunkAccumulator sink,
  }) async {
    if (dictHashBlob == null || dictHashBlob.isEmpty) return null;
    if (clientDb.hasChunk(dictHashBlob)) {
      return clientDb.getChunk(dictHashBlob);
    }
    final dictFetched = await _fetchZstdDictionary(
      pack: pack,
      dictHash: bytesToHex(dictHashBlob),
      chunkEntries: chunkEntries,
      header: header,
    );
    sink.httpRequests += dictFetched.requests;
    sink.record(dictFetched.chunks);
    return dictFetched.zdict;
  }

  static List<PackEntry> _resolveMissingChunkEntriesForDb({
    required String version,
    required List<MissingChunk> missingChunks,
    required Uint8List? dictHashBlob,
    required ClientCasDb clientDb,
    required CanonicalHashMap<PackEntry>? chunkEntries,
    required PackfileHeader? header,
  }) {
    final dictHex = dictHashBlob != null ? bytesToHex(dictHashBlob) : null;
    final entriesToFetch = <PackEntry>[];
    final seenHashes = <String>{};
    for (final mc in missingChunks) {
      final mcHex = bytesToHex(mc.hashBlob);
      if (dictHex != null &&
          mcHex == dictHex &&
          clientDb.hasChunk(dictHashBlob!)) {
        continue;
      }
      final entry =
          _lookupPackEntry(mc.hashHex, chunkEntries, header) ??
          _lookupPackEntry(mcHex, chunkEntries, header);
      if (entry == null) {
        throw StateError(
          'Missing chunk ${mc.hashHex} not found in packfile TOC for version $version',
        );
      }
      if (seenHashes.add(entry.hashHex.toLowerCase())) {
        entriesToFetch.add(entry);
      }
    }
    return entriesToFetch;
  }

  /// Downloads [missingHashes] directly into memory.
  /// When [chunkEntries] is provided with direct pack offsets (Zero-TOC), TOC download is eliminated.
  /// When [offHeapChunksOut] is provided, decompressed chunks are kept in off-heap native memory
  /// allocated by worker isolates instead of copying onto the main isolate's Dart GC heap.
  Future<Map<String, Uint8List>> downloadMissingChunksToMemory({
    required Uri serverUrl,
    required String version,
    required Set<String> missingHashes,
    String? packUrl,
    String? engineContentSha,
    String? dictHash,
    Map<String, PackEntry>? chunkEntries,
    Map<String, OffHeapChunkRef>? offHeapChunksOut,
    int? maxConcurrentRequests,
    int? coalesceGapThreshold,
    bool freeOffHeapOnError = false,
    bool? allowCrossOriginPackUrl,
    void Function(int downloaded, int total)? onProgress,
    void Function(String hash, int wireBytes, int uncompressedBytes)?
    onChunkDownloaded,
  }) async {
    final memoryChunks = CanonicalHashMap<Uint8List>.empty();
    if (missingHashes.isEmpty) return memoryChunks;

    final canonicalEntries = chunkEntries != null
        ? CanonicalHashMap<PackEntry>(chunkEntries)
        : null;
    final canonicalOffHeap = offHeapChunksOut != null
        ? CanonicalHashMap<OffHeapChunkRef>(offHeapChunksOut)
        : null;

    // The dictionary must be locatable too: without a TOC, an unknown
    // dictionary entry would leave dictionary-compressed chunks undecodable.
    final canUseZeroToc =
        canonicalEntries != null &&
        missingHashes.every(canonicalEntries.containsCanonical) &&
        (dictHash == null ||
            dictHash.isEmpty ||
            canonicalEntries.containsCanonical(dictHash));
    final (:header, :pack, tocWireBytes: _) = await _resolvePackHeaderAndUri(
      serverUrl: serverUrl,
      version: version,
      canUseZeroToc: canUseZeroToc,
      packUrl: packUrl,
      engineContentSha: engineContentSha,
      allowCrossOriginPackUrl: allowCrossOriginPackUrl,
    );

    final dictFetched = await _fetchZstdDictionary(
      pack: pack,
      dictHash: dictHash,
      chunkEntries: canonicalEntries,
      header: header,
      swallowErrors: true,
    );
    final zdict = dictFetched.zdict;
    if (zdict != null && dictFetched.chunks.isNotEmpty) {
      final first = dictFetched.chunks.first;
      memoryChunks.putCanonical(first.hashHex, zdict);
      onChunkDownloaded?.call(first.hashHex, first.wireLength, zdict.length);
    }

    final entriesToFetch = _resolveMissingHashEntriesForMemory(
      version: version,
      missingHashes: missingHashes,
      memoryChunks: memoryChunks,
      offHeapChunksOut: canonicalOffHeap,
      chunkEntries: canonicalEntries,
      header: header,
    );
    if (entriesToFetch.isEmpty) return memoryChunks;

    final groups = _coalescePackEntries(
      entriesToFetch,
      coalesceGapThreshold ?? defaultCoalesceGapThreshold,
    );
    await _downloadGroupsToMemoryOrOffHeap(
      pack: pack,
      groups: groups,
      zdict: zdict,
      totalExpected: entriesToFetch.length,
      maxConcurrentRequests:
          maxConcurrentRequests ?? defaultMaxConcurrentRequests,
      memoryChunks: memoryChunks,
      offHeapChunksOut: canonicalOffHeap,
      freeOffHeapOnError: freeOffHeapOnError,
      onProgress: onProgress,
      onChunkDownloaded: onChunkDownloaded,
    );
    return memoryChunks;
  }

  static List<PackEntry> _resolveMissingHashEntriesForMemory({
    required String version,
    required Set<String> missingHashes,
    required CanonicalHashMap<Uint8List> memoryChunks,
    required CanonicalHashMap<OffHeapChunkRef>? offHeapChunksOut,
    required CanonicalHashMap<PackEntry>? chunkEntries,
    required PackfileHeader? header,
  }) {
    final entriesToFetch = <PackEntry>[];
    final seenCleanHashes = <String>{};
    for (final h in missingHashes) {
      if (memoryChunks.containsCanonical(h) ||
          (offHeapChunksOut != null && offHeapChunksOut.containsCanonical(h))) {
        continue;
      }
      final entry = _lookupPackEntry(h, chunkEntries, header);
      if (entry == null) {
        throw StateError(
          'Missing chunk $h not found in packfile TOC for version $version',
        );
      }
      if (seenCleanHashes.add(entry.hashHex.toLowerCase())) {
        entriesToFetch.add(entry);
      }
    }
    return entriesToFetch;
  }

  Future<void> _downloadGroupsToMemoryOrOffHeap({
    required _PackUriSelector pack,
    required List<_CoalescedRange> groups,
    required Uint8List? zdict,
    required int totalExpected,
    required int maxConcurrentRequests,
    required CanonicalHashMap<Uint8List> memoryChunks,
    required CanonicalHashMap<OffHeapChunkRef>? offHeapChunksOut,
    required bool freeOffHeapOnError,
    required void Function(int downloaded, int total)? onProgress,
    required void Function(String hash, int wireBytes, int uncompressedBytes)?
    onChunkDownloaded,
  }) async {
    int downloadedCount = 0;
    final useOffHeap = offHeapChunksOut != null;
    final newlyInsertedAddresses = <int>{};
    final newlyInsertedHashes = <String>[];

    try {
      await _runBoundedRangePool(
        pack: pack,
        groups: groups,
        zdict: zdict,
        maxConcurrentRequests: maxConcurrentRequests,
        returnOffHeap: useOffHeap,
        onGroupCompleted: (chunks) {
          for (var i = 0; i < chunks.length; i++) {
            try {
              _storeDownloadedMemoryChunk(
                chunk: chunks[i],
                memoryChunks: memoryChunks,
                offHeapChunksOut: offHeapChunksOut,
                newlyInsertedAddresses: newlyInsertedAddresses,
                newlyInsertedHashes: newlyInsertedHashes,
                onChunkDownloaded: onChunkDownloaded,
              );
              downloadedCount++;
            } catch (_) {
              if (useOffHeap) {
                for (var j = i; j < chunks.length; j++) {
                  final ref = chunks[j].offHeapRef;
                  if (ref != null &&
                      !newlyInsertedAddresses.contains(ref.address)) {
                    ref.free();
                  }
                }
              }
              rethrow;
            }
          }
          onProgress?.call(downloadedCount, totalExpected);
        },
      );
    } catch (_) {
      if (freeOffHeapOnError && offHeapChunksOut != null) {
        _rollbackNewlyInsertedOffHeap(
          offHeapChunksOut,
          newlyInsertedHashes,
          newlyInsertedAddresses,
        );
      }
      rethrow;
    }
  }

  static void _storeDownloadedMemoryChunk({
    required _DownloadedChunk chunk,
    required CanonicalHashMap<Uint8List> memoryChunks,
    required CanonicalHashMap<OffHeapChunkRef>? offHeapChunksOut,
    required Set<int> newlyInsertedAddresses,
    required List<String> newlyInsertedHashes,
    required void Function(String hash, int wireBytes, int uncompressedBytes)?
    onChunkDownloaded,
  }) {
    final hex = bytesToHex(chunk.hashBlob);
    if (offHeapChunksOut != null && chunk.offHeapRef != null) {
      final ref = chunk.offHeapRef!;
      if (offHeapChunksOut.putOffHeap(hex, ref)) {
        if (ref.address != 0) newlyInsertedAddresses.add(ref.address);
        newlyInsertedHashes.add(hex);
      }
      onChunkDownloaded?.call(chunk.hashHex, chunk.wireLength, ref.length);
    } else {
      memoryChunks.putCanonical(hex, chunk.data);
      onChunkDownloaded?.call(
        chunk.hashHex,
        chunk.wireLength,
        chunk.data.length,
      );
    }
  }

  static void _rollbackNewlyInsertedOffHeap(
    CanonicalHashMap<OffHeapChunkRef> offHeapChunksOut,
    List<String> newlyInsertedHashes,
    Set<int> newlyInsertedAddresses,
  ) {
    for (final hex in newlyInsertedHashes) {
      offHeapChunksOut.removeCanonical(hex);
    }
    for (final addr in newlyInsertedAddresses) {
      OffHeapBuffer.freeAddress(addr);
    }
  }

  /// Resolves the packfile header (unless Zero-TOC offsets make it
  /// unnecessary) and the candidate pack URIs to download ranges from.
  ///
  /// No dedicated `bytes=0-0` probe is issued: when the TOC is fetched, the
  /// URI that served it is reused; in Zero-TOC mode the first real Range
  /// request probes the candidates in order (see [_PackUriSelector]).
  Future<({PackfileHeader? header, _PackUriSelector pack, int tocWireBytes})>
  _resolvePackHeaderAndUri({
    required Uri serverUrl,
    required String version,
    required bool canUseZeroToc,
    String? packUrl,
    String? engineContentSha,
    bool? allowCrossOriginPackUrl,
  }) async {
    final targetUris = _buildCandidatePackUris(
      serverUrl,
      version,
      packUrl: packUrl,
      engineContentSha: engineContentSha,
      allowCrossOriginPackUrl: allowCrossOriginPackUrl,
    );
    if (canUseZeroToc) {
      lastTocWireBytes = 0;
      return (
        header: null,
        pack: _PackUriSelector(targetUris),
        tocWireBytes: 0,
      );
    }
    final (header, matchedUri, tocWireBytes) = await _fetchPackHeaderWithUri(
      serverUrl: serverUrl,
      version: version,
      targetUris: targetUris,
    );
    return (
      header: header,
      pack: _PackUriSelector.resolved(matchedUri),
      tocWireBytes: tocWireBytes,
    );
  }

  /// Downloads [group] from the pack served by [pack], probing candidate URIs
  /// with this real Range request until one responds.
  Future<List<_DownloadedChunk>> _downloadPackRange(
    _PackUriSelector pack,
    _CoalescedRange group,
    Uint8List? zdict, {
    OffHeapBuffer? dictOffHeap,
    DecompressSession? decompressSession,
    bool returnOffHeap = false,
  }) {
    return pack.run(
      (uri) => _downloadRange(
        uri,
        group,
        zdict,
        dictOffHeap: dictOffHeap,
        decompressSession: decompressSession,
        returnOffHeap: returnOffHeap,
      ),
    );
  }

  static PackEntry? _lookupPackEntry(
    String hash,
    CanonicalHashMap<PackEntry>? chunkEntries,
    PackfileHeader? header,
  ) {
    final fromIndex = chunkEntries?.getCanonical(hash);
    if (fromIndex != null) return fromIndex;
    if (header == null) return null;
    final clean = cleanHashPrefix(hash);
    return header.getEntry(hash) ?? header.getEntry(clean);
  }

  Future<({Uint8List? zdict, List<_DownloadedChunk> chunks, int requests})>
  _fetchZstdDictionary({
    required _PackUriSelector pack,
    required String? dictHash,
    required CanonicalHashMap<PackEntry>? chunkEntries,
    required PackfileHeader? header,
    bool swallowErrors = false,
  }) async {
    final dictEntry = _resolveDictionaryEntry(dictHash, chunkEntries, header);
    if (dictEntry == null) {
      return (zdict: null, chunks: const <_DownloadedChunk>[], requests: 0);
    }
    if (dictEntry.offset < 0 || dictEntry.length <= 0) {
      if (swallowErrors) {
        return (zdict: null, chunks: const <_DownloadedChunk>[], requests: 0);
      }
      throw StateError(
        'Invalid dictionary PackEntry range: offset=${dictEntry.offset}, length=${dictEntry.length}',
      );
    }
    try {
      final dictChunks = await _downloadPackRange(
        pack,
        _CoalescedRange(
          start: dictEntry.offset,
          end: dictEntry.offset + dictEntry.length - 1,
          entries: [dictEntry],
        ),
        null,
      );
      final zdict = dictChunks.isNotEmpty ? dictChunks.first.data : null;
      return (zdict: zdict, chunks: dictChunks, requests: 1);
    } catch (_) {
      if (swallowErrors) {
        // A swallowed dictionary failure must not fail later chunk ranges
        // fast; let them probe the candidates again.
        pack.clearFailure();
        return (zdict: null, chunks: const <_DownloadedChunk>[], requests: 1);
      }
      rethrow;
    }
  }

  static PackEntry? _resolveDictionaryEntry(
    String? dictHash,
    CanonicalHashMap<PackEntry>? chunkEntries,
    PackfileHeader? header,
  ) {
    if (dictHash != null && dictHash.isNotEmpty) {
      final found = _lookupPackEntry(dictHash, chunkEntries, header);
      if (found != null) return found;
    }
    if (header != null && header.hasZdict && header.entries.isNotEmpty) {
      return header.entries.first;
    }
    return null;
  }

  /// Sorts [entriesToFetch] by offset and merges entries into Range groups
  /// when the byte gap between them is at most [coalesceGapThreshold].
  ///
  /// Group ends are inclusive, so the gap before an entry is
  /// `entry.offset - (group.end + 1)`: `0` for back-to-back entries and
  /// negative for overlapping ones.
  static List<_CoalescedRange> _coalescePackEntries(
    List<PackEntry> entriesToFetch,
    int coalesceGapThreshold,
  ) {
    if (entriesToFetch.isEmpty) return const <_CoalescedRange>[];
    _validatePackEntriesBounds(entriesToFetch);
    entriesToFetch.sort((a, b) => a.offset.compareTo(b.offset));

    final groups = <_CoalescedRange>[];
    for (final entry in entriesToFetch) {
      final nextStart = entry.offset;
      final nextEnd = entry.offset + entry.length - 1;
      if (groups.isNotEmpty &&
          coalesceGapThreshold >= 0 &&
          nextStart - (groups.last.end + 1) <= coalesceGapThreshold) {
        groups.last.end = math.max(groups.last.end, nextEnd);
        groups.last.entries.add(entry);
      } else {
        groups.add(
          _CoalescedRange(start: nextStart, end: nextEnd, entries: [entry]),
        );
      }
    }
    return groups;
  }

  static void _validatePackEntriesBounds(List<PackEntry> entries) {
    for (final entry in entries) {
      if (entry.offset < 0 || entry.length <= 0) {
        throw StateError(
          'Invalid PackEntry range for ${entry.hashHex}: offset=${entry.offset}, length=${entry.length}',
        );
      }
    }
  }

  Future<int> _runBoundedRangePool({
    required _PackUriSelector pack,
    required List<_CoalescedRange> groups,
    required Uint8List? zdict,
    required int maxConcurrentRequests,
    required bool returnOffHeap,
    required void Function(List<_DownloadedChunk> chunks) onGroupCompleted,
  }) async {
    if (groups.isEmpty) return 0;
    final state = _RangePoolState(groups);
    final workerCount = math.min(
      math.min(math.max(1, maxConcurrentRequests), 256),
      groups.length,
    );

    final dictOffHeap = (zdict != null && zdict.isNotEmpty)
        ? OffHeapBuffer.fromBytes(zdict)
        : null;
    var totalChunks = 0;
    var totalCompressedBytes = 0;
    for (final g in groups) {
      totalChunks += g.entries.length;
      for (final e in g.entries) {
        totalCompressedBytes += e.length;
      }
    }
    final useMultiIsolate =
        workerPool.concurrency > 1 &&
        (totalChunks > 4 || totalCompressedBytes > 64 * 1024);
    final decompressSession = workerPool.createDecompressSession(
      maxWorkers: useMultiIsolate ? math.min(workerPool.concurrency, 8) : 1,
    );
    if (useMultiIsolate) {
      decompressSession.warmUp();
    }

    try {
      await Future.wait(
        List.generate(
          workerCount,
          (_) => _runRangePoolWorker(
            state: state,
            pack: pack,
            zdict: zdict,
            dictOffHeap: dictOffHeap,
            decompressSession: decompressSession,
            returnOffHeap: returnOffHeap,
            onGroupCompleted: onGroupCompleted,
          ),
        ),
      );
      return state.httpRequestCount;
    } finally {
      try {
        final allExited = await decompressSession.close();
        if (allExited) {
          dictOffHeap?.free();
        }
      } catch (_) {
        if (!decompressSession.hasUncleanWorkerExit) {
          dictOffHeap?.free();
        }
        rethrow;
      }
    }
  }

  Future<void> _runRangePoolWorker({
    required _RangePoolState state,
    required _PackUriSelector pack,
    required Uint8List? zdict,
    required OffHeapBuffer? dictOffHeap,
    required DecompressSession decompressSession,
    required bool returnOffHeap,
    required void Function(List<_DownloadedChunk> chunks) onGroupCompleted,
  }) async {
    while (!state.aborted && state.groupIndex < state.groups.length) {
      final g = state.groups[state.groupIndex++];
      state.httpRequestCount++;
      try {
        final chunks = await _downloadPackRange(
          pack,
          g,
          zdict,
          dictOffHeap: dictOffHeap,
          decompressSession: decompressSession,
          returnOffHeap: returnOffHeap,
        );
        if (state.aborted) {
          if (returnOffHeap) _freeDownloadedOffHeapChunks(chunks);
          return;
        }
        onGroupCompleted(chunks);
      } catch (_) {
        state.aborted = true;
        rethrow;
      }
    }
  }

  static void _freeDownloadedOffHeapChunks(List<_DownloadedChunk> chunks) {
    final freed = <int>{};
    for (final c in chunks) {
      final addr = c.offHeapRef?.address ?? 0;
      if (addr != 0 && freed.add(addr)) {
        OffHeapBuffer.freeAddress(addr);
      }
    }
  }

  Future<List<_DownloadedChunk>> _downloadRange(
    Uri targetUri,
    _CoalescedRange group,
    Uint8List? zdict, {
    OffHeapBuffer? dictOffHeap,
    DecompressSession? decompressSession,
    bool returnOffHeap = false,
    int? maxRetries,
  }) async {
    final effectiveMaxRetries = maxRetries ?? this.maxRetries;
    int attempt = 0;
    while (true) {
      try {
        return await _downloadRangeOnce(
          targetUri,
          group,
          zdict,
          dictOffHeap: dictOffHeap,
          decompressSession: decompressSession,
          returnOffHeap: returnOffHeap,
        );
      } catch (e) {
        if (!_isRetryableRangeError(e) || attempt >= effectiveMaxRetries) {
          rethrow;
        }
        attempt++;
        await Future<void>.delayed(Duration(milliseconds: 20 * (1 << attempt)));
      }
    }
  }

  static bool _isRetryableRangeError(Object error) {
    if (error is StateError ||
        error is FormatException ||
        error is ArgumentError ||
        error is _NonRetryableHttpException) {
      return false;
    }
    return error is SocketException ||
        error is TimeoutException ||
        error is HandshakeException ||
        error is HttpException ||
        error is h2.TransportException;
  }

  Future<List<_DownloadedChunk>> _downloadRangeOnce(
    Uri targetUri,
    _CoalescedRange group,
    Uint8List? zdict, {
    OffHeapBuffer? dictOffHeap,
    DecompressSession? decompressSession,
    required bool returnOffHeap,
  }) async {
    if (group.start < 0 || group.end < group.start) {
      throw StateError('Invalid byte range [${group.start}..${group.end}]');
    }
    final expectedRangeLen = group.end - group.start + 1;
    final res = await _openGetStream(
      targetUri,
      rangeHeader: 'bytes=${group.start}-${group.end}',
    );
    await _validateRangeResponseStatus(res, targetUri, group);

    final (rangeOffHeap, rangeBytesLen) = await _readRangeIntoOffHeap(
      res,
      targetUri,
      expectedRangeLen,
    );
    final ownedDictOffHeap =
        dictOffHeap == null && zdict != null && zdict.isNotEmpty
        ? OffHeapBuffer.fromBytes(zdict)
        : null;
    final effectiveDictOffHeap = dictOffHeap ?? ownedDictOffHeap;

    try {
      final baseOffset = res.statusCode == HttpStatus.ok ? 0 : group.start;
      final jobs = _buildRangeDecompressJobs(
        group: group,
        baseOffset: baseOffset,
        rangeOffHeap: rangeOffHeap,
        rangeBytesLen: rangeBytesLen,
        dictOffHeap: effectiveDictOffHeap,
        returnOffHeap: returnOffHeap,
      );
      final decompressed = decompressSession != null
          ? await decompressSession.decompress(jobs)
          : await workerPool.decompressChunksParallel(jobs);
      return _collectDecompressedRangeResults(group, decompressed);
    } finally {
      if (decompressSession == null ||
          !decompressSession.hasUncleanWorkerExit) {
        rangeOffHeap.free();
        ownedDictOffHeap?.free();
      }
    }
  }

  static Future<void> _validateRangeResponseStatus(
    _HttpStreamResponse res,
    Uri targetUri,
    _CoalescedRange group,
  ) async {
    if (res.statusCode == HttpStatus.ok && group.start > 0) {
      await res.abort();
      throw StateError(
        'Server returned HTTP 200 OK instead of 206 Partial Content for non-zero range [${group.start}..${group.end}]',
      );
    }
    if (res.statusCode == HttpStatus.partialContent ||
        res.statusCode == HttpStatus.ok) {
      return;
    }
    final status = res.statusCode;
    await res.abort();
    final msg =
        'Failed range request [${group.start}..${group.end}] from $targetUri (HTTP $status)';
    if (status >= 400 && status < 500 && status != 408 && status != 429) {
      throw _NonRetryableHttpException(msg, uri: targetUri);
    }
    throw HttpException(msg, uri: targetUri);
  }

  static Future<(OffHeapBuffer, int)> _readRangeIntoOffHeap(
    _HttpStreamResponse res,
    Uri targetUri,
    int expectedRangeLen,
  ) async {
    final isPartial = res.statusCode == HttpStatus.partialContent;
    if (isPartial && res.contentLength > expectedRangeLen) {
      await res.abort();
      throw StateError(
        'Range response content-length (${res.contentLength}) exceeded requested range length $expectedRangeLen from $targetUri',
      );
    }
    final initialCapacity =
        (res.contentLength > 0 && res.contentLength <= expectedRangeLen)
        ? res.contentLength
        : expectedRangeLen;
    var rangeOffHeap = OffHeapBuffer(initialCapacity, zeroMemory: false);
    int rangeBytesLen = 0;

    try {
      await for (final chunk in res.body) {
        if (isPartial && rangeBytesLen + chunk.length > expectedRangeLen) {
          await res.abort();
          throw StateError(
            'Streamed bytes exceeded expected range length $expectedRangeLen from $targetUri',
          );
        }
        final remaining = expectedRangeLen - rangeBytesLen;
        if (remaining <= 0) {
          await res.abort();
          break;
        }
        final copyLen = math.min(chunk.length, remaining);
        rangeOffHeap = _ensureOffHeapCapacity(
          rangeOffHeap,
          rangeBytesLen,
          rangeBytesLen + copyLen,
          expectedRangeLen,
        );
        rangeOffHeap.asTypedList().setRange(
          rangeBytesLen,
          rangeBytesLen + copyLen,
          chunk,
        );
        rangeBytesLen += copyLen;
        if (!isPartial && rangeBytesLen >= expectedRangeLen) {
          await res.abort();
          break;
        }
      }
      return (rangeOffHeap, rangeBytesLen);
    } catch (_) {
      rangeOffHeap.free();
      rethrow;
    }
  }

  static OffHeapBuffer _ensureOffHeapCapacity(
    OffHeapBuffer buffer,
    int currentLen,
    int neededLen,
    int maxCapacity,
  ) {
    if (neededLen <= buffer.length) return buffer;
    final doubled = math.min(buffer.length * 2, maxCapacity);
    final newCap = math.max(neededLen, doubled);
    final grown = OffHeapBuffer(newCap, zeroMemory: false);
    if (currentLen > 0) {
      grown.asTypedList().setRange(0, currentLen, buffer.asTypedList());
    }
    buffer.free();
    return grown;
  }

  static List<ChunkDecompressJob> _buildRangeDecompressJobs({
    required _CoalescedRange group,
    required int baseOffset,
    required OffHeapBuffer rangeOffHeap,
    required int rangeBytesLen,
    required OffHeapBuffer? dictOffHeap,
    required bool returnOffHeap,
  }) {
    final jobs = <ChunkDecompressJob>[];
    for (final entry in group.entries) {
      final relOffset = entry.offset - baseOffset;
      if (relOffset < 0 || relOffset + entry.length > rangeBytesLen) {
        throw StateError(
          'Extracted chunk slice [${entry.offset}..${entry.offset + entry.length}] out of range in response buffer [${group.start}..${group.end}]',
        );
      }
      jobs.add(
        ChunkDecompressJob(
          compressedData: Uint8List(0),
          dict: null,
          expectedHash: entry.hashHex,
          offHeapAddress: rangeOffHeap.address + relOffset,
          offHeapLength: entry.length,
          dictOffHeapAddress: dictOffHeap?.address,
          dictOffHeapLength: dictOffHeap?.length,
          returnOffHeap: returnOffHeap,
        ),
      );
    }
    return jobs;
  }

  static List<_DownloadedChunk> _collectDecompressedRangeResults(
    _CoalescedRange group,
    List<ChunkDecompressResult> decompressed,
  ) {
    final results = <_DownloadedChunk>[];
    // Inclusive end of the response bytes already attributed to earlier
    // entries; entries are sorted by offset within a group.
    var coveredEnd = group.start - 1;
    for (int i = 0; i < group.entries.length; i++) {
      final entry = group.entries[i];
      final resChunk = decompressed[i];
      if (!resChunk.success) {
        final freed = <int>{};
        for (final item in decompressed) {
          final addr = item.offHeapRef?.address ?? 0;
          if (addr != 0 && freed.add(addr)) {
            OffHeapBuffer.freeAddress(addr);
          }
        }
        throw StateError(
          resChunk.error ?? 'Hash mismatch for chunk ${entry.hashHex}',
        );
      }
      final entryEnd = entry.offset + entry.length - 1;
      final int gapBytes = math.max(0, entry.offset - coveredEnd - 1);
      final int payloadBytes = math.max(
        0,
        entryEnd - math.max(coveredEnd, entry.offset - 1),
      );
      coveredEnd = math.max(coveredEnd, entryEnd);
      results.add((
        hashBlob: entry.hashBlob,
        hashHex: entry.hashHex,
        wireLength: gapBytes + payloadBytes,
        gapBytes: gapBytes,
        data: resChunk.data,
        offHeapRef: resChunk.offHeapRef,
      ));
    }
    return results;
  }

  /// High-level release download, delta chunk fetch, and reconstruction workflow.
  Future<ClientReconstructionReport> downloadRelease({
    required Uri serverUrl,
    required String version,
    required ClientCasDb clientDb,
    required Directory outputDir,
    String? engineContentSha,
    ComponentFilter? filter,
    Directory? tempDir,
    bool allowArchiveSizeMismatch = false,
    String? expectedManifestSha256,
    Map<String, dynamic>? releasesJson,
    bool requireManifestSha256 = false,
    bool? allowCrossOriginPackUrl,
    void Function(String step, dynamic details)? onStatus,
  }) async {
    final safeVersion = ClientCasDb.sanitizeVersionFilenameSegment(version);
    final sw = clock.stopwatch()..start();
    final tDir =
        tempDir ?? Directory.systemTemp.createTempSync('patch_download_');
    try {
      onStatus?.call(
        'manifest_download',
        'Downloading manifest for $version...',
      );
      final manifestFile = File(
        p.join(tDir.path, 'manifest_$safeVersion.fb.zst'),
      );
      final downloadedManifest = await fetchManifest(
        serverUrl: serverUrl,
        version: version,
        engineContentSha: engineContentSha,
        destinationFile: manifestFile,
        expectedSha256: expectedManifestSha256,
        releasesJson: releasesJson,
        requireManifestSha256: requireManifestSha256,
        filter: filter,
      );

      onStatus?.call(
        'manifest_import',
        'Importing manifest into local cas.db...',
      );
      final importedManifest = clientDb.importManifest(
        downloadedManifest.path,
        aliasVersion: version,
      );
      final targetVersion = importedManifest.releaseId.isNotEmpty
          ? importedManifest.releaseId
          : version;

      final missingChunks = clientDb.getMissingChunks(
        targetVersion,
        filter: filter,
      );
      onStatus?.call(
        'missing_query',
        '${missingChunks.length} missing chunks identified',
      );

      final downloadStats = await _downloadReleaseMissingChunksIfNeeded(
        serverUrl: serverUrl,
        targetVersion: targetVersion,
        engineContentSha: engineContentSha,
        missingChunks: missingChunks,
        clientDb: clientDb,
        importedManifest: importedManifest,
        allowCrossOriginPackUrl: allowCrossOriginPackUrl,
        onStatus: onStatus,
      );

      onStatus?.call(
        'reconstruction',
        'Reconstructing release $targetVersion to ${outputDir.path}...',
      );
      final report = await clientDb.reconstructVersion(
        targetVersion,
        outputDir,
        allowArchiveSizeMismatch: _shouldAllowArchiveMismatch(
          allowArchiveSizeMismatch,
          importedManifest,
        ),
        filter: filter,
      );
      onStatus?.call('reconstruction_complete', report);
      sw.stop();

      final telemetry = await _buildReleaseSessionTelemetry(
        version: version,
        targetVersion: targetVersion,
        clientDb: clientDb,
        outputDir: outputDir,
        filter: filter,
        downloadedManifest: downloadedManifest,
        downloadStats: downloadStats,
        report: report,
        elapsed: sw.elapsed,
      );

      return ClientReconstructionReport(
        version: report.version,
        totalArtifacts: report.totalArtifacts,
        succeeded: report.succeeded,
        failed: report.failed,
        totalBytesWritten: report.totalBytesWritten,
        errors: report.errors,
        telemetry: telemetry,
      );
    } finally {
      if (tempDir == null && tDir.existsSync()) {
        try {
          tDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<PackDownloadStats?> _downloadReleaseMissingChunksIfNeeded({
    required Uri serverUrl,
    required String targetVersion,
    required String? engineContentSha,
    required List<MissingChunk> missingChunks,
    required ClientCasDb clientDb,
    required ReleaseManifest importedManifest,
    required bool? allowCrossOriginPackUrl,
    required void Function(String step, dynamic details)? onStatus,
  }) async {
    if (missingChunks.isEmpty) return null;
    final relInfo = clientDb.getReleaseInfo(targetVersion);
    final manifestChunkEntries = importedManifest.buildPackEntryIndex();
    onStatus?.call(
      'chunks_download',
      'Fetching ${missingChunks.length} chunks over HTTP Range requests...',
    );
    final stats = await downloadMissingChunks(
      serverUrl: serverUrl,
      version: targetVersion,
      engineContentSha: engineContentSha,
      missingChunks: missingChunks,
      clientDb: clientDb,
      packUrl: relInfo?.packUrl,
      chunkEntries: manifestChunkEntries,
      allowCrossOriginPackUrl: allowCrossOriginPackUrl,
      onProgress: (done, total) {
        onStatus?.call('progress', {'done': done, 'total': total});
      },
    );
    onStatus?.call('chunks_download_complete', stats);
    return stats;
  }

  bool _shouldAllowArchiveMismatch(
    bool allowArchiveSizeMismatch,
    ReleaseManifest importedManifest,
  ) {
    if (allowArchiveSizeMismatch || !LibdeflateFfi.isAvailable) {
      return true;
    }
    final manifestLibdeflateVer =
        importedManifest.infoBlock[BuildInfoBlock.kLibdeflateVersion] ??
        lastPackHeaderInfoBlock[BuildInfoBlock.kLibdeflateVersion];
    return manifestLibdeflateVer != null &&
        manifestLibdeflateVer.isNotEmpty &&
        manifestLibdeflateVer != LibdeflateFfi.version;
  }

  Future<SessionTelemetry> _buildReleaseSessionTelemetry({
    required String version,
    required String targetVersion,
    required ClientCasDb clientDb,
    required Directory outputDir,
    required ComponentFilter? filter,
    required File downloadedManifest,
    required PackDownloadStats? downloadStats,
    required ClientReconstructionReport report,
    required Duration elapsed,
  }) async {
    final manifestWireBytes = lastManifestWireBytes > 0
        ? lastManifestWireBytes
        : (downloadedManifest.existsSync()
              ? downloadedManifest.lengthSync()
              : 0);
    final manifest = clientDb.getManifest(targetVersion);
    final matchingArtifacts = filter != null
        ? manifest?.artifacts.where(filter.matches)
        : manifest?.artifacts;
    final targetSdkTotalChunks =
        matchingArtifacts?.fold<int>(
          0,
          (sum, a) => sum + (a.chunks?.length ?? 0),
        ) ??
        (downloadStats?.totalChunks ?? 0);

    final downloadedChunksCount = downloadStats?.totalChunks ?? 0;
    final downloadedUncompressedBytes = downloadStats?.totalBytes ?? 0;
    final localSlicesReusedCount = math.max(
      0,
      targetSdkTotalChunks - downloadedChunksCount,
    );
    final localSlicesReusedBytes = math.max(
      0,
      report.totalBytesWritten - downloadedUncompressedBytes,
    );

    final targetEngineRev =
        manifest?.engineRevision ??
        FlutterPrecacher.readEngineRevision(outputDir);
    final upstreamComparison = manifest != null
        ? await UpstreamArtifactSizer.computeComparison(
            targetManifest: manifest,
            targetEngineRevision: targetEngineRev,
            targetDir: outputDir,
            filter: filter,
            allowNetworkProbe: true,
            httpClient: httpClient,
          )
        : null;

    return SessionTelemetry(
      targetRelease: version,
      targetSdkTotalSize: report.totalBytesWritten,
      targetSdkTotalFiles: report.totalArtifacts,
      targetSdkTotalChunks: targetSdkTotalChunks,
      preservedFilesCount: 0,
      preservedFilesBytes: 0,
      localSlicesReusedCount: localSlicesReusedCount,
      localSlicesReusedBytes: localSlicesReusedBytes,
      deltaChunks:
          downloadStats?.deltaChunks ??
          DownloadCategoryStats(
            count: downloadedChunksCount,
            wireBytes: downloadStats?.totalWireBytes ?? 0,
            uncompressedBytes: downloadedUncompressedBytes,
          ),
      pointerTables:
          downloadStats?.pointerTables ?? const DownloadCategoryStats(),
      debugBlobs: downloadStats?.debugBlobs ?? const DownloadCategoryStats(),
      metadata: MetadataDownloadStats(
        manifestWireBytes: manifestWireBytes,
        tocWireBytes: downloadStats?.metadata.tocWireBytes ?? 0,
      ),
      updatedFilesCount: report.succeeded,
      deletedFilesCount: 0,
      totalBytesWritten: report.totalBytesWritten,
      duration: elapsed,
      upstreamComparison: upstreamComparison,
    );
  }
}

class _CoalescedRange {
  int start;
  int end;
  final List<PackEntry> entries;

  _CoalescedRange({
    required this.start,
    required this.end,
    required this.entries,
  });
}

/// Candidate pack URIs for a download session, resolved lazily by the first
/// real Range request instead of a dedicated `bytes=0-0` probe.
///
/// The first caller tries each candidate in order; concurrent callers wait for
/// it and then reuse the resolved URI. A candidate is skipped only on
/// transport or HTTP status failures; integrity errors ([StateError],
/// [FormatException]) come from a responsive server and are rethrown as-is.
/// When every candidate fails, the failure is cached so concurrent range
/// workers fail fast instead of re-probing.
class _PackUriSelector {
  final List<Uri> candidates;
  Uri? _resolved;
  Completer<void>? _probing;
  (Object, StackTrace)? _failure;

  _PackUriSelector(this.candidates)
    : _resolved = candidates.length == 1 ? candidates.first : null {
    if (candidates.isEmpty) {
      throw StateError('No candidate pack URIs configured');
    }
  }

  _PackUriSelector.resolved(Uri uri) : candidates = [uri], _resolved = uri;

  /// Forgets a cached all-candidates failure so the next [run] probes again.
  void clearFailure() => _failure = null;

  static bool _isCandidateFailure(Object error) =>
      error is Exception && error is! FormatException;

  Future<T> run<T>(Future<T> Function(Uri uri) action) async {
    while (true) {
      final resolved = _resolved;
      if (resolved != null) return action(resolved);
      final failure = _failure;
      if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
      final pending = _probing;
      if (pending == null) break;
      await pending.future;
    }

    final probing = _probing = Completer<void>();
    (Object, StackTrace)? firstError;
    try {
      for (final uri in candidates) {
        try {
          final result = await action(uri);
          _resolved = uri;
          return result;
        } catch (e, st) {
          if (!_isCandidateFailure(e)) {
            _resolved = uri;
            rethrow;
          }
          firstError ??= (e, st);
        }
      }
      _failure = firstError;
      Error.throwWithStackTrace(firstError!.$1, firstError.$2);
    } finally {
      _probing = null;
      probing.complete();
    }
  }
}

class _RangePoolState {
  final List<_CoalescedRange> groups;
  int groupIndex = 0;
  int httpRequestCount = 0;
  bool aborted = false;

  _RangePoolState(this.groups);
}

class _DbChunkAccumulator {
  final ClientCasDb clientDb;
  final int totalExpected;
  final void Function(int downloaded, int total)? onProgress;
  int totalChunks = 0;
  int totalBytes = 0;
  int totalWireBytes = 0;
  int httpRequests = 0;
  int coalescedGapBytes = 0;
  int coalescedGapCount = 0;

  _DbChunkAccumulator({
    required this.clientDb,
    required this.totalExpected,
    required this.onProgress,
  });

  void record(List<_DownloadedChunk> chunks) {
    if (chunks.isEmpty) return;
    clientDb.putChunksBatch(
      chunks.map((c) => (hashBlob: c.hashBlob, data: c.data)).toList(),
    );
    totalChunks += chunks.length;
    for (final c in chunks) {
      totalBytes += c.data.length;
      totalWireBytes += c.wireLength;
      if (c.gapBytes > 0) {
        coalescedGapBytes += c.gapBytes;
        coalescedGapCount++;
      }
    }
    onProgress?.call(totalChunks, totalExpected);
  }

  PackDownloadStats toStats(Duration duration, {required int tocWireBytes}) {
    return PackDownloadStats(
      totalChunks: totalChunks,
      totalBytes: totalBytes,
      totalWireBytes: totalWireBytes,
      httpRequests: httpRequests,
      coalescedGapBytes: coalescedGapBytes,
      coalescedGapCount: coalescedGapCount,
      duration: duration,
      deltaChunks: DownloadCategoryStats(
        count: totalChunks,
        wireBytes: totalWireBytes,
        uncompressedBytes: totalBytes,
      ),
      metadata: MetadataDownloadStats(tocWireBytes: tocWireBytes),
    );
  }
}

class _HttpStreamResponse {
  final int statusCode;
  final int contentLength;
  final String? location;
  final Stream<List<int>> body;
  final Future<void> Function() abort;

  _HttpStreamResponse({
    required this.statusCode,
    required this.contentLength,
    this.location,
    required this.body,
    required this.abort,
  });
}

class _PooledH2Connection {
  final h2.ClientTransportConnection connection;
  final Socket? socket;
  final List<Completer<void>> _streamSlotWaiters = [];
  int activeStreams = 0;
  bool isEvicted = false;

  _PooledH2Connection({required this.connection, required this.socket});

  bool get isDead => isEvicted || (!connection.isOpen && activeStreams <= 0);

  Future<h2.ClientTransportStream?> acquireStream(
    List<h2.Header> headers, {
    bool endStream = true,
  }) async {
    while (!isEvicted && !isDead) {
      if (connection.isOpen) {
        return _makeStreamWithReservedSlot(headers, endStream: endStream);
      }
      final waiter = Completer<void>();
      _streamSlotWaiters.add(waiter);
      await waiter.future;
    }
    return null;
  }

  h2.ClientTransportStream _makeStreamWithReservedSlot(
    List<h2.Header> headers, {
    required bool endStream,
  }) {
    activeStreams++;
    try {
      final stream = connection.makeRequest(headers, endStream: endStream);
      if (connection.isOpen && _streamSlotWaiters.isNotEmpty) {
        _wakeOneWaiter();
      }
      return stream;
    } catch (e) {
      if (activeStreams > 0) activeStreams--;
      if (isDead || isEvicted) {
        _wakeAllWaiters();
      }
      if (e is StateError) {
        throw h2.TransportException(e.message);
      }
      rethrow;
    }
  }

  void _wakeOneWaiter() {
    while (_streamSlotWaiters.isNotEmpty) {
      final next = _streamSlotWaiters.removeAt(0);
      if (!next.isCompleted) {
        next.complete();
        return;
      }
    }
  }

  void _wakeAllWaiters() {
    while (_streamSlotWaiters.isNotEmpty) {
      final next = _streamSlotWaiters.removeAt(0);
      if (!next.isCompleted) {
        next.complete();
      }
    }
  }

  void releaseStreamSlot() {
    if (activeStreams > 0) {
      activeStreams--;
    }
    if (isDead || isEvicted) {
      _wakeAllWaiters();
    } else if (connection.isOpen && _streamSlotWaiters.isNotEmpty) {
      scheduleMicrotask(_wakeAfterRelease);
    }
  }

  void _wakeAfterRelease() {
    if (isDead || isEvicted) {
      _wakeAllWaiters();
    } else if (connection.isOpen) {
      _wakeOneWaiter();
    }
  }

  void dispose() {
    if (isEvicted) return;
    isEvicted = true;
    _wakeAllWaiters();
    final closeFuture = activeStreams == 0
        ? connection.finish()
        : connection.terminate();
    unawaited(
      closeFuture.catchError((_) {}).whenComplete(() {
        destroySocketQuietly(socket);
      }),
    );
  }

  static void destroySocketQuietly(Socket? socket) {
    if (socket == null) return;
    try {
      socket.destroy();
    } catch (_) {}
  }
}

class _H2StreamExchange {
  final Uri uri;
  final h2.ClientTransportStream stream;
  final _PooledH2Connection pooled;
  final void Function() onTransportError;

  final Completer<({int statusCode, int contentLength, String? location})>
  _headersCompleter =
      Completer<({int statusCode, int contentLength, String? location})>();
  late final StreamController<List<int>> _bodyController =
      StreamController<List<int>>(
        onPause: () => _subscription?.pause(),
        onResume: () => _subscription?.resume(),
        onCancel: _abort,
      );
  StreamSubscription<h2.StreamMessage>? _subscription;
  bool _cleanedUp = false;

  _H2StreamExchange({
    required this.uri,
    required this.stream,
    required this.pooled,
    required this.onTransportError,
  });

  Future<_HttpStreamResponse> openAndReadHeaders() async {
    try {
      _subscription = stream.incomingMessages.listen(
        _onMessage,
        onError: _onError,
        onDone: _onDone,
        cancelOnError: true,
      );
      final parsed = await _headersCompleter.future;
      return _HttpStreamResponse(
        statusCode: parsed.statusCode,
        contentLength: parsed.contentLength,
        location: parsed.location,
        body: _bodyController.stream,
        abort: _abort,
      );
    } catch (e) {
      await _cleanup(terminateStream: true);
      if (!pooled.connection.isOpen || e is! h2.StreamTransportException) {
        onTransportError();
      }
      if (e is StateError) {
        throw h2.TransportException(e.message);
      }
      rethrow;
    }
  }

  void _onMessage(h2.StreamMessage msg) {
    if (msg is h2.HeadersStreamMessage) {
      if (_headersCompleter.isCompleted) return;
      final extracted = _extractStatusAndLength(msg.headers);
      final status = extracted.statusCode;
      if (status != null && (status < 100 || status >= 200)) {
        _headersCompleter.complete((
          statusCode: status,
          contentLength: extracted.contentLength,
          location: extracted.location,
        ));
      }
    } else if (msg is h2.DataStreamMessage) {
      if (msg.bytes.isNotEmpty && !_bodyController.isClosed) {
        _bodyController.add(msg.bytes);
      }
    }
  }

  void _onError(Object error, StackTrace stackTrace) {
    if (!pooled.connection.isOpen || error is! h2.StreamTransportException) {
      onTransportError();
    }
    final wrapped = error is StateError
        ? h2.TransportException(error.message)
        : error;
    if (!_headersCompleter.isCompleted) {
      _headersCompleter.completeError(wrapped, stackTrace);
    } else if (!_bodyController.isClosed) {
      _bodyController.addError(wrapped, stackTrace);
    }
    unawaited(_cleanup(terminateStream: false));
  }

  void _onDone() {
    if (!_headersCompleter.isCompleted) {
      onTransportError();
      _headersCompleter.completeError(
        h2.TransportException(
          'HTTP/2 stream closed without response status headers from $uri',
        ),
      );
    }
    unawaited(_cleanup(terminateStream: false));
  }

  Future<void> _abort() => _cleanup(terminateStream: true);

  Future<void> _cleanup({required bool terminateStream}) async {
    if (_cleanedUp) return;
    _cleanedUp = true;
    if (terminateStream) {
      _terminateStreamQuietly(stream);
    }
    final sub = _subscription;
    _subscription = null;
    if (!_bodyController.isClosed) {
      unawaited(_bodyController.close());
    }
    pooled.releaseStreamSlot();
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
  }

  static void _terminateStreamQuietly(h2.ClientTransportStream? stream) {
    if (stream == null) return;
    try {
      stream.terminate();
    } catch (_) {}
  }

  static List<h2.Header> buildRequestHeaders(
    Uri targetUri, {
    String? rangeHeader,
  }) {
    final path = targetUri.path.isEmpty ? '/' : targetUri.path;
    final pathWithQuery = targetUri.hasQuery
        ? '$path?${targetUri.query}'
        : path;
    final authority = targetUri.authority.isNotEmpty
        ? targetUri.authority
        : targetUri.host;
    return <h2.Header>[
      h2.Header.ascii(':method', 'GET'),
      h2.Header.ascii(':path', pathWithQuery),
      h2.Header.ascii(':scheme', targetUri.scheme.toLowerCase()),
      h2.Header.ascii(':authority', authority),
      if (rangeHeader != null) h2.Header.ascii('range', rangeHeader),
      h2.Header.ascii('accept-encoding', 'identity'),
    ];
  }

  static ({int? statusCode, int contentLength, String? location})
  _extractStatusAndLength(List<h2.Header> headers) {
    int? statusCode;
    int contentLength = -1;
    String? location;
    for (final header in headers) {
      final name = ascii.decode(header.name, allowInvalid: true).toLowerCase();
      final value = ascii.decode(header.value, allowInvalid: true).trim();
      if (name == ':status') {
        statusCode = int.tryParse(value);
      } else if (name == 'content-length') {
        contentLength = int.tryParse(value) ?? -1;
      } else if (name == 'location' && value.isNotEmpty) {
        location = value;
      }
    }
    return (
      statusCode: statusCode,
      contentLength: contentLength,
      location: location,
    );
  }
}
