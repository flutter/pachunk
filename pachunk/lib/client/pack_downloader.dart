import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;

import '../ci/flutter_precacher.dart';
import '../common/component_filter.dart';
import '../common/manifest_flatbuffer.dart';
import '../common/off_heap_arena.dart';
import '../common/packfile.dart';
import '../common/schema.dart';
import '../common/telemetry.dart';
import '../common/tracing.dart';
import '../common/worker_pool.dart';
import '../manifest_model.dart';
import '../src/ffi/crypto_ffi.dart';
import '../src/ffi/libdeflate_ffi.dart';
import '../tri_path_dispatcher.dart';
import 'client_cas_db.dart';

typedef _DownloadedChunk = ({
  Uint8List hashBlob,
  String hashHex,
  int wireLength,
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

/// Statistics recorded during an HTTP packfile chunk download pass.
class PackDownloadStats {
  final int totalChunks;
  final int totalBytes;
  final int totalWireBytes;
  final int httpRequests;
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

  final HttpClient httpClient;
  final TraceRecorder? tracer;
  final WorkerPool workerPool;
  final bool allowCrossOriginPackUrl;
  final int maxRetries;
  int lastManifestWireBytes = 0;
  List<SourcePackageEntry> lastPackHeaderSourcePackages = const [];
  Map<String, String> lastPackHeaderInfoBlock = const {};

  PackDownloader({
    HttpClient? httpClient,
    this.tracer,
    WorkerPool? workerPool,
    this.allowCrossOriginPackUrl = false,
    this.maxRetries = 3,
  }) : httpClient = httpClient ?? _createDefaultHttpClient(),
       workerPool = workerPool ?? WorkerPool();

  static HttpClient _createDefaultHttpClient() => HttpClient()
    ..maxConnectionsPerHost = 64
    ..connectionTimeout = const Duration(seconds: 30)
    ..idleTimeout = const Duration(seconds: 15);

  /// Closes underlying HTTP client resources.
  void close() {
    httpClient.close(force: true);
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
    Map<String, dynamic>? releasesJson,
    bool requireManifestSha256 = false,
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
      if (requireManifestSha256 &&
          (resolvedExpectedSha == null || resolvedExpectedSha.isEmpty)) {
        throw ManifestVerificationException(
          'Manifest SHA-256 verification required for $version from $serverUrl, '
          'but no expected SHA-256 digest was provided or found in releases.json',
          source: serverUrl.toString(),
        );
      }

      final candidateUris = _buildCandidateManifestUris(
        serverUrl,
        versionsToTry,
      );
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

      final decoded = _decodeManifestPayload(rawDownloadedBytes, matchedUri);
      _writeConvertedManifest(destinationFile, decoded);
      return destinationFile;
    }, category: 'http');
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
      final req = await httpClient.getUrl(uri);
      final res = await req.close();
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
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
        final req = await httpClient.getUrl(uri);
        final res = await req.close();
        if (res.statusCode == HttpStatus.ok) {
          final bytes = await _readResponseBytesBounded(
            res,
            kMaxManifestBytes,
            'Manifest',
          );
          return (bytes, uri);
        }
        await res.drain<void>();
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
    Uri matchedUri,
  ) {
    final isZstd =
        matchedUri.path.endsWith('.zst') || _hasZstdMagic(rawDownloadedBytes);
    final decompressedBytes = isZstd
        ? TriPathDispatcher.decompressZstd(rawDownloadedBytes)
        : rawDownloadedBytes;
    final isJson =
        matchedUri.path.endsWith('.json') ||
        (decompressedBytes.isNotEmpty && decompressedBytes[0] == 0x7B);
    final manifest = isJson
        ? ReleaseManifest.fromJson(
            jsonDecode(utf8.decode(decompressedBytes)) as Map<String, dynamic>,
          )
        : ManifestFlatBuffer.deserialize(decompressedBytes);
    return (
      manifest: manifest,
      rawBytes: rawDownloadedBytes,
      decompressedBytes: decompressedBytes,
      isZstd: isZstd,
      isJson: isJson,
    );
  }

  static bool _hasZstdMagic(Uint8List bytes) =>
      bytes.length >= 4 &&
      bytes[0] == 0x28 &&
      bytes[1] == 0xB5 &&
      bytes[2] == 0x2F &&
      bytes[3] == 0xFD;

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
      payload.isJson
      ? ManifestFlatBuffer.serialize(payload.manifest)
      : payload.decompressedBytes;

  static Future<Uint8List> _readResponseBytesBounded(
    HttpClientResponse response,
    int maxBytes,
    String label,
  ) async {
    if (response.contentLength > maxBytes) {
      await response.drain<void>();
      throw StateError(
        '$label response content-length (${response.contentLength}) exceeds maximum allowed $maxBytes bytes',
      );
    }
    final bb = BytesBuilder(copy: false);
    int total = 0;
    await for (final chunk in response) {
      total += chunk.length;
      if (total > maxBytes) {
        await response.drain<void>();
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
    final trace = tracer ?? TraceRecorder.instance;
    return trace.traceAsync('fetch_pack_header', () async {
      final targetUris = _buildCandidatePackUris(
        serverUrl,
        version,
        packUrl: packUrl,
        engineContentSha: engineContentSha,
        allowCrossOriginPackUrl: allowCrossOriginPackUrl,
      );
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
        return PackfileReader.parseHeader(
          initialBytes.sublist(0, kPackHeaderFixedSize),
        );
      }

      final fullHeaderBytes = initialBytes.length >= expectedHeaderSize
          ? Uint8List.sublistView(initialBytes, 0, expectedHeaderSize)
          : await _fetchRemainingPackHeaderBytes(
              matchedUri,
              initialBytes,
              expectedHeaderSize,
            );

      final parsed = PackfileReader.parseHeader(fullHeaderBytes);
      _recordParsedPackHeaderMetadata(parsed);
      return parsed;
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
        final req = await httpClient.getUrl(uri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-65535');
        final res = await req.close();
        if (res.statusCode == HttpStatus.partialContent ||
            res.statusCode == HttpStatus.ok) {
          final bytes = await _readResponseBytesBounded(
            res,
            kMaxPackHeaderBytes,
            'Packfile header',
          );
          return (bytes, uri);
        }
        await res.drain<void>();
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
    final req2 = await httpClient.getUrl(matchedUri);
    req2.headers.set(
      HttpHeaders.rangeHeader,
      'bytes=${initialBytes.length}-${expectedHeaderSize - 1}',
    );
    final res2 = await req2.close();

    if (res2.statusCode == HttpStatus.ok) {
      await res2.drain<void>();
      throw StateError(
        'Server returned HTTP 200 OK instead of 206 Partial Content for non-zero pack header range [${initialBytes.length}..${expectedHeaderSize - 1}] from $matchedUri',
      );
    }
    if (res2.statusCode != HttpStatus.partialContent) {
      await res2.drain<void>();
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
    int maxConcurrentRequests = 8,
    int coalesceGapThreshold = 16384,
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
      final canUseZeroToc = _canUseZeroTocForMissingChunks(
        missingChunks,
        canonicalEntries,
      );
      final (:header, :targetUri) = await _resolvePackHeaderAndUri(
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
      final relInfo = clientDb.getReleaseInfo(version);
      final dictHashBlob = relInfo?.dictHash;
      final zdict = await _resolveDbZdict(
        targetUri: targetUri,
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
      final groups = _coalescePackEntries(entriesToFetch, coalesceGapThreshold);
      sink.httpRequests += await _runBoundedRangePool(
        targetUri: targetUri,
        groups: groups,
        zdict: zdict,
        maxConcurrentRequests: maxConcurrentRequests,
        returnOffHeap: false,
        onGroupCompleted: sink.record,
      );

      stopwatch.stop();
      return sink.toStats(stopwatch.elapsed, header);
    }, category: 'http');
  }

  static bool _canUseZeroTocForMissingChunks(
    List<MissingChunk> missingChunks,
    CanonicalHashMap<PackEntry>? canonicalEntries,
  ) {
    if (canonicalEntries == null) return false;
    return missingChunks.every(
      (mc) =>
          canonicalEntries.containsCanonical(bytesToHex(mc.hashBlob)) ||
          canonicalEntries.containsCanonical(mc.hashHex),
    );
  }

  Future<Uint8List?> _resolveDbZdict({
    required Uri targetUri,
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
      targetUri: targetUri,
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
    int maxConcurrentRequests = 8,
    int coalesceGapThreshold = 16384,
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

    final canUseZeroToc =
        canonicalEntries != null &&
        missingHashes.every(canonicalEntries.containsCanonical);
    final (:header, :targetUri) = await _resolvePackHeaderAndUri(
      serverUrl: serverUrl,
      version: version,
      canUseZeroToc: canUseZeroToc,
      packUrl: packUrl,
      engineContentSha: engineContentSha,
      allowCrossOriginPackUrl: allowCrossOriginPackUrl,
    );

    final dictFetched = await _fetchZstdDictionary(
      targetUri: targetUri,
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

    final groups = _coalescePackEntries(entriesToFetch, coalesceGapThreshold);
    await _downloadGroupsToMemoryOrOffHeap(
      targetUri: targetUri,
      groups: groups,
      zdict: zdict,
      totalExpected: entriesToFetch.length,
      maxConcurrentRequests: maxConcurrentRequests,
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
    required Uri targetUri,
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
        targetUri: targetUri,
        groups: groups,
        zdict: zdict,
        maxConcurrentRequests: maxConcurrentRequests,
        returnOffHeap: useOffHeap,
        onGroupCompleted: (chunks) {
          for (final c in chunks) {
            _storeDownloadedMemoryChunk(
              chunk: c,
              memoryChunks: memoryChunks,
              offHeapChunksOut: offHeapChunksOut,
              newlyInsertedAddresses: newlyInsertedAddresses,
              newlyInsertedHashes: newlyInsertedHashes,
              onChunkDownloaded: onChunkDownloaded,
            );
            downloadedCount++;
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

  Future<({PackfileHeader? header, Uri targetUri})> _resolvePackHeaderAndUri({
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
    final header = canUseZeroToc
        ? null
        : await fetchPackHeader(
            serverUrl: serverUrl,
            version: version,
            packUrl: packUrl,
            engineContentSha: engineContentSha,
            allowCrossOriginPackUrl: allowCrossOriginPackUrl,
          );
    final targetUri = await _probeWorkingPackUri(targetUris);
    return (header: header, targetUri: targetUri);
  }

  Future<Uri> _probeWorkingPackUri(List<Uri> targetUris) async {
    for (final uri in targetUris) {
      try {
        final testReq = await httpClient.getUrl(uri);
        testReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
        final testRes = await testReq.close();
        final ok =
            testRes.statusCode == HttpStatus.partialContent ||
            testRes.statusCode == HttpStatus.ok;
        await testRes.drain<void>();
        if (ok) return uri;
      } catch (_) {}
    }
    return targetUris.first;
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
    required Uri targetUri,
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
      final dictChunks = await _downloadRange(
        targetUri,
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
          nextStart <= groups.last.end + coalesceGapThreshold) {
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
    required Uri targetUri,
    required List<_CoalescedRange> groups,
    required Uint8List? zdict,
    required int maxConcurrentRequests,
    required bool returnOffHeap,
    required void Function(List<_DownloadedChunk> chunks) onGroupCompleted,
  }) async {
    if (groups.isEmpty) return 0;
    final state = _RangePoolState(groups);
    final workerCount = math.min(
      math.max(1, maxConcurrentRequests),
      groups.length,
    );
    await Future.wait(
      List.generate(
        workerCount,
        (_) => _runRangePoolWorker(
          state: state,
          targetUri: targetUri,
          zdict: zdict,
          returnOffHeap: returnOffHeap,
          onGroupCompleted: onGroupCompleted,
        ),
      ),
    );
    return state.httpRequestCount;
  }

  Future<void> _runRangePoolWorker({
    required _RangePoolState state,
    required Uri targetUri,
    required Uint8List? zdict,
    required bool returnOffHeap,
    required void Function(List<_DownloadedChunk> chunks) onGroupCompleted,
  }) async {
    while (!state.aborted && state.groupIndex < state.groups.length) {
      final g = state.groups[state.groupIndex++];
      state.httpRequestCount++;
      try {
        final chunks = await _downloadRange(
          targetUri,
          g,
          zdict,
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
        error is HttpException;
  }

  Future<List<_DownloadedChunk>> _downloadRangeOnce(
    Uri targetUri,
    _CoalescedRange group,
    Uint8List? zdict, {
    required bool returnOffHeap,
  }) async {
    if (group.start < 0 || group.end < group.start) {
      throw StateError('Invalid byte range [${group.start}..${group.end}]');
    }
    final expectedRangeLen = group.end - group.start + 1;
    final req = await httpClient.getUrl(targetUri);
    req.headers.set(
      HttpHeaders.rangeHeader,
      'bytes=${group.start}-${group.end}',
    );
    final res = await req.close();
    await _validateRangeResponseStatus(res, targetUri, group);

    final (rangeOffHeap, rangeBytesLen) = await _readRangeIntoOffHeap(
      res,
      targetUri,
      expectedRangeLen,
    );
    final dictOffHeap = (zdict != null && zdict.isNotEmpty)
        ? OffHeapBuffer.fromBytes(zdict)
        : null;

    try {
      final baseOffset = res.statusCode == HttpStatus.ok ? 0 : group.start;
      final jobs = _buildRangeDecompressJobs(
        group: group,
        baseOffset: baseOffset,
        rangeOffHeap: rangeOffHeap,
        rangeBytesLen: rangeBytesLen,
        dictOffHeap: dictOffHeap,
        returnOffHeap: returnOffHeap,
      );
      final decompressed = await workerPool.decompressChunksParallel(jobs);
      return _collectDecompressedRangeResults(group, decompressed);
    } finally {
      rangeOffHeap.free();
      dictOffHeap?.free();
    }
  }

  static Future<void> _validateRangeResponseStatus(
    HttpClientResponse res,
    Uri targetUri,
    _CoalescedRange group,
  ) async {
    if (res.statusCode == HttpStatus.ok && group.start > 0) {
      await res.drain<void>();
      throw StateError(
        'Server returned HTTP 200 OK instead of 206 Partial Content for non-zero range [${group.start}..${group.end}]',
      );
    }
    if (res.statusCode == HttpStatus.partialContent ||
        res.statusCode == HttpStatus.ok) {
      return;
    }
    final status = res.statusCode;
    await res.drain<void>();
    final msg =
        'Failed range request [${group.start}..${group.end}] from $targetUri (HTTP $status)';
    if (status >= 400 && status < 500 && status != 408 && status != 429) {
      throw _NonRetryableHttpException(msg, uri: targetUri);
    }
    throw HttpException(msg, uri: targetUri);
  }

  static Future<(OffHeapBuffer, int)> _readRangeIntoOffHeap(
    HttpClientResponse res,
    Uri targetUri,
    int expectedRangeLen,
  ) async {
    final isPartial = res.statusCode == HttpStatus.partialContent;
    if (isPartial && res.contentLength > expectedRangeLen) {
      await res.drain<void>();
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
      await for (final chunk in res) {
        if (isPartial && rangeBytesLen + chunk.length > expectedRangeLen) {
          await res.drain<void>();
          throw StateError(
            'Streamed bytes exceeded expected range length $expectedRangeLen from $targetUri',
          );
        }
        final remaining = expectedRangeLen - rangeBytesLen;
        if (remaining <= 0) {
          await res.drain<void>();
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
          await res.drain<void>();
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
      results.add((
        hashBlob: entry.hashBlob,
        hashHex: entry.hashHex,
        wireLength: entry.length,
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
    }
    onProgress?.call(totalChunks, totalExpected);
  }

  PackDownloadStats toStats(Duration duration, PackfileHeader? header) {
    return PackDownloadStats(
      totalChunks: totalChunks,
      totalBytes: totalBytes,
      totalWireBytes: totalWireBytes,
      httpRequests: httpRequests,
      duration: duration,
      metadata: MetadataDownloadStats(
        tocWireBytes: header != null ? header.compressedTocSize + 16 : 0,
      ),
    );
  }
}
