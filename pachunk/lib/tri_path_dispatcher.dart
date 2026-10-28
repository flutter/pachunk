import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'cas_storage.dart';
import 'common/manifest_flatbuffer.dart';
import 'common/project_profile.dart';
import 'common/sharded_manifest_codec.dart';
import 'fastcdc.dart';
import 'manifest_model.dart';
import 'src/ffi/zstd_ffi.dart';
import 'zucchini_process.dart';

class TriPathDispatcher {
  final CasPool casPool;
  final Directory blobDir;
  final Directory refsDir;
  final String cdnBaseUrl;
  final ProjectProfile profile;
  final FastCdcConfig fastCdcConfig;

  TriPathDispatcher({
    required this.casPool,
    required this.blobDir,
    required this.refsDir,
    this.cdnBaseUrl = 'https://cdn.flutter.dev',
    this.profile = ProjectProfile.flutter,
    this.fastCdcConfig = const FastCdcConfig(),
  }) {
    if (!blobDir.existsSync()) blobDir.createSync(recursive: true);
    if (!refsDir.existsSync()) refsDir.createSync(recursive: true);
  }

  static String computeSha256(Uint8List bytes) {
    return 'sha256:${sha256.convert(bytes).toString()}';
  }

  static String computeSha256File(String filePath) {
    final bytes = File(filePath).readAsBytesSync();
    return computeSha256(bytes);
  }

  /// Checks if [bytes] start with valid executable binary magic headers
  /// (ELF, Windows PE / MZ, Mach-O / Universal Fat Binary, DEX, MSF 7.0 PDB).
  static bool hasExecutableMagic(Uint8List bytes) =>
      hasBinaryExecutableMagic(bytes);

  /// Classifies a target file path into a strongly-typed [RoutingType].
  static RoutingType classifyRoutingTypeEnum(
    String relativePath, {
    Uint8List? headerBytes,
    ArtifactClassifier? classifier,
  }) {
    final effectiveClassifier = classifier ?? ProjectProfile.flutter.classifier;
    return effectiveClassifier.classifyRoutingType(
      relativePath,
      headerBytes: headerBytes,
    );
  }

  /// Classifies a target file path according to Section 2 of the specification.
  static String classifyRoutingType(
    String relativePath, {
    Uint8List? headerBytes,
    ArtifactClassifier? classifier,
  }) => classifyRoutingTypeEnum(
    relativePath,
    headerBytes: headerBytes,
    classifier: classifier,
  ).value;

  /// Classifies a target file path according to the 8-dimensional tagging taxonomy.
  static ArtifactClassification classifyArtifact(
    String relativePath, {
    ArtifactClassifier? classifier,
  }) {
    final effectiveClassifier = classifier ?? ProjectProfile.flutter.classifier;
    return effectiveClassifier.classifyArtifact(relativePath);
  }

  List<ManifestChunk> _chunkAndStoreInCas(
    Uint8List bytes, {
    required bool isPdb,
  }) {
    final cdc = fastCdcConfig;
    final boundaries = isPdb
        ? FastCDC.computeMsfPageBoundaries(bytes, pageSize: cdc.pdbPageSize)
        : FastCDC.computeBoundaries(
            bytes,
            minSize: cdc.minSize,
            avgSize: cdc.avgSize,
            maxSize: cdc.maxSize,
            maskS: cdc.maskS,
            maskL: cdc.maskL,
            gearSeed: cdc.gearSeed,
            shift: cdc.shift,
            gearTable: cdc.gearTable,
          );
    final chunks = <ManifestChunk>[];
    for (final b in boundaries) {
      final chunkSlice = Uint8List.sublistView(bytes, b.$1, b.$2 + 1);
      final isolated = Uint8List.fromList(chunkSlice);
      final chunkHash = casPool.putChunk(isolated);
      chunks.add(ManifestChunk(hash: chunkHash, size: isolated.length));
    }
    return chunks;
  }

  static void _writeNamespacedFile(
    Directory rootDir,
    String releaseId,
    String relPath,
    Uint8List bytes,
  ) {
    final outFile = File(p.join(rootDir.path, releaseId, relPath));
    if (!outFile.parent.existsSync()) {
      outFile.parent.createSync(recursive: true);
    }
    outFile.writeAsBytesSync(bytes);
  }

  ManifestArtifact? _tryIngestNormalizedCdc({
    required Uint8List fileBytes,
    required String relativePath,
    required String releaseId,
    required int finalSize,
    required String finalHash,
    required int fileMode,
    required ArtifactClassification tag,
  }) {
    if (!hasExecutableMagic(fileBytes)) return null;

    final isPdb =
        relativePath.toLowerCase().endsWith('.pdb') || hasMsf70Magic(fileBytes);
    final engineName = inferBinaryEngineName(
      relativePath,
      fileBytes,
      hostArch: tag.hostArch,
      targetAbi: tag.targetAbi,
    );

    final splitResult = ZucchiniRunner.splitInPlace(fileBytes);
    final skeletonBytes = splitResult.skeletonBytes;
    final refsBytes = splitResult.refsBytes;
    if (!splitResult.success || skeletonBytes == null || refsBytes == null) {
      return null;
    }

    final skeletonSize = skeletonBytes.length;
    final skeletonHash = computeSha256(skeletonBytes);

    final compressedRefs = compressZstd(refsBytes);
    final refsSize = compressedRefs.length;
    final refsHash = computeSha256(compressedRefs);
    final refsRelPath = '$relativePath.refs.zstd';
    final refsUrl = '$cdnBaseUrl/refs/$releaseId/$refsRelPath';

    casPool.putByHash(refsHash, compressedRefs);
    _writeNamespacedFile(refsDir, releaseId, refsRelPath, compressedRefs);

    final List<ManifestChunk>? refsChunks = refsBytes.length > 256 * 1024
        ? _chunkAndStoreInCas(refsBytes, isPdb: false)
        : null;
    final manifestChunks = _chunkAndStoreInCas(skeletonBytes, isPdb: isPdb);

    return ManifestArtifact.fromClassification(
      path: relativePath,
      routingType: RoutingType.normalizedCdc.value,
      finalSize: finalSize,
      finalHash: finalHash,
      mode: fileMode,
      classification: tag,
      normalization: NormalizationMetadata(
        engine: engineName,
        skeletonSize: skeletonSize,
        skeletonHash: skeletonHash,
        refsSize: refsSize,
        refsHash: refsHash,
        refsUrl: refsUrl,
        refsChunks: refsChunks,
      ),
      chunks: manifestChunks,
    );
  }

  ManifestArtifact _ingestBlob({
    required Uint8List fileBytes,
    required String relativePath,
    required String releaseId,
    required int finalSize,
    required String finalHash,
    required int fileMode,
    required ArtifactClassification tag,
  }) {
    final blobLevel = fileBytes.length > 50 * 1024 * 1024 ? 9 : 19;
    final compressedBlob = compressZstd(fileBytes, level: blobLevel);
    final compressedSize = compressedBlob.length;
    final blobHash = computeSha256(compressedBlob);
    final blobRelPath = '$relativePath.zstd';
    final blobUrl = '$cdnBaseUrl/blobs/$releaseId/$blobRelPath';

    casPool.putByHash(blobHash, compressedBlob);
    _writeNamespacedFile(blobDir, releaseId, blobRelPath, compressedBlob);

    return ManifestArtifact.fromClassification(
      path: relativePath,
      routingType: RoutingType.blob.value,
      finalSize: finalSize,
      finalHash: finalHash,
      mode: fileMode,
      classification: tag,
      blob: BlobMetadata(
        compressedSize: compressedSize,
        compressionAlgorithm: blobLevel == 19 ? 'zstd-19' : 'zstd-$blobLevel',
        blobHash: blobHash,
        blobUrl: blobUrl,
      ),
    );
  }

  /// Ingests a single file and returns its ManifestArtifact.
  Future<ManifestArtifact> ingestFile({
    required String filePath,
    required String relativePath,
    required String releaseId,
  }) async {
    final file = File(filePath);
    final fileBytes = file.readAsBytesSync();
    final fileStat = file.statSync();
    final finalSize = fileBytes.length;
    final finalHash = computeSha256(fileBytes);
    final fileMode = fileStat.mode;

    var route = profile.classifier.classifyRoutingType(
      relativePath,
      headerBytes: fileBytes,
    );
    final tag = profile.classifier.classifyArtifact(relativePath);

    // Route 1: Normalized CDC Path
    if (route == RoutingType.normalizedCdc) {
      final normalized = _tryIngestNormalizedCdc(
        fileBytes: fileBytes,
        relativePath: relativePath,
        releaseId: releaseId,
        finalSize: finalSize,
        finalHash: finalHash,
        fileMode: fileMode,
        tag: tag,
      );
      if (normalized != null) return normalized;
      route = tag.isDebugSymbol ? RoutingType.blob : RoutingType.cdc;
    }

    // Route 2: Direct CDC Path
    if (route == RoutingType.cdc) {
      final isPdb =
          relativePath.toLowerCase().endsWith('.pdb') ||
          hasMsf70Magic(fileBytes);
      final manifestChunks = _chunkAndStoreInCas(fileBytes, isPdb: isPdb);
      return ManifestArtifact.fromClassification(
        path: relativePath,
        routingType: RoutingType.cdc.value,
        finalSize: finalSize,
        finalHash: finalHash,
        mode: fileMode,
        classification: tag,
        chunks: manifestChunks,
      );
    }

    // Route 3: Blob / Fallback Path
    return _ingestBlob(
      fileBytes: fileBytes,
      relativePath: relativePath,
      releaseId: releaseId,
      finalSize: finalSize,
      finalHash: finalHash,
      fileMode: fileMode,
      tag: tag,
    );
  }

  List<FileSystemEntity> _collectValidEntities(
    Directory directory,
    int prefixLength,
  ) {
    final allEntities = directory.listSync(recursive: true, followLinks: false);
    final validEntities = <FileSystemEntity>[];
    final parentDirsWithChildren = <String>{};

    for (final entity in allEntities) {
      if (entity is! File && entity is! Link) continue;
      final relPath = entity.path.substring(prefixLength).replaceAll('\\', '/');
      if (!profile.ingestHooks.isPathAllowed(
        relPath,
        trim: false,
        stripCache: false,
        isDirectory: false,
      )) {
        continue;
      }
      validEntities.add(entity);
      _recordParentDirectories(relPath, parentDirsWithChildren);
    }

    for (final entity in allEntities) {
      if (entity is! Directory) continue;
      final relPath = entity.path.substring(prefixLength).replaceAll('\\', '/');
      if (_isEmptyAllowedDirectory(entity, relPath, parentDirsWithChildren)) {
        validEntities.add(entity);
      }
    }

    validEntities.sort((a, b) => a.path.compareTo(b.path));
    return validEntities;
  }

  static void _recordParentDirectories(String relPath, Set<String> out) {
    var cur = p.dirname(relPath);
    while (cur != '.' && cur.isNotEmpty) {
      out.add(cur);
      cur = p.dirname(cur);
    }
  }

  bool _isEmptyAllowedDirectory(
    Directory entity,
    String relPath,
    Set<String> parentDirsWithChildren,
  ) {
    if (parentDirsWithChildren.contains(relPath)) return false;
    if (!profile.ingestHooks.isPathAllowed(
      relPath,
      trim: false,
      stripCache: false,
      isDirectory: true,
    )) {
      return false;
    }
    return entity.listSync(followLinks: false).isEmpty;
  }

  static int _statModeOrDefault(FileSystemEntity entity) {
    if (Platform.isWindows) return 0x1ED;
    final mode = entity.statSync().mode;
    return mode != 0 ? mode : 0x1ED;
  }

  /// Ingests an entire directory of release artifacts and returns a ReleaseManifest.
  Future<ReleaseManifest> ingestDirectory({
    required Directory directory,
    required String releaseId,
  }) async {
    final prefixLength = directory.path.endsWith(Platform.pathSeparator)
        ? directory.path.length
        : directory.path.length + 1;
    final validEntities = _collectValidEntities(directory, prefixLength);

    int totalUncompressed = 0;
    final artifacts = <ManifestArtifact>[];

    for (final entity in validEntities) {
      final relPath = entity.path.substring(prefixLength).replaceAll('\\', '/');
      final tag = profile.classifier.classifyArtifact(relPath);

      if (entity is Link) {
        final target = entity.targetSync();
        artifacts.add(
          ManifestArtifact.fromClassification(
            path: relPath,
            routingType: 'symlink',
            finalSize: target.length,
            finalHash: 'symlink:$target',
            mode: _statModeOrDefault(entity),
            classification: tag,
            blob: BlobMetadata(
              compressedSize: target.length,
              compressionAlgorithm: 'symlink',
              blobHash: target,
              blobUrl: target,
            ),
          ),
        );
      } else if (entity is Directory) {
        artifacts.add(
          ManifestArtifact.fromClassification(
            path: relPath,
            routingType: 'dir',
            finalSize: 0,
            finalHash: '',
            mode: _statModeOrDefault(entity),
            classification: tag,
          ),
        );
      } else if (entity is File) {
        totalUncompressed += entity.lengthSync();
        artifacts.add(
          await ingestFile(
            filePath: entity.path,
            relativePath: relPath,
            releaseId: releaseId,
          ),
        );
      }
    }

    return ReleaseManifest(
      manifestVersion: '2.0',
      releaseId: releaseId,
      totalUncompressedSize: totalUncompressed,
      artifacts: artifacts,
    );
  }

  /// Compresses bytes using Zstandard via Dart FFI with optional dictionary and graceful gzip fallback.
  static Uint8List compressZstd(
    Uint8List input, {
    Uint8List? dict,
    int level = 19,
  }) {
    if (input.isEmpty) return input;
    if (ZstdFfi.isAvailable) {
      try {
        return ZstdFfi.compress(input, dict: dict, level: level);
      } catch (_) {}
    }

    // Fallback: compress using Dart built-in GZIP if zstd is unavailable and no dictionary was used
    if (dict == null || dict.isEmpty) {
      try {
        return Uint8List.fromList(GZipCodec(level: 9).encode(input));
      } catch (_) {
        return input;
      }
    }
    return input;
  }

  /// Decompresses bytes compressed with Zstandard via Dart FFI or Gzip fallback with optional dictionary.
  static Uint8List decompressZstd(Uint8List input, {Uint8List? dict}) {
    if (input.isEmpty) return input;

    // Check for GZIP header (0x1F, 0x8B)
    if (_hasGzipMagic(input)) {
      try {
        return Uint8List.fromList(gzip.decode(input));
      } catch (_) {}
    }

    if (ShardedManifestCodec.isSkippablePmsiFrame(input)) {
      final manifest = ShardedManifestCodec.decode(input);
      return ManifestFlatBuffer.serialize(manifest);
    }

    // Try in-process FFI. A genuine Zstandard frame that fails to decode is
    // corrupt (or needs a different dictionary): surface the error instead of
    // returning the compressed bytes as if they were plaintext.
    final isZstdFrame = _hasZstdFrameMagic(input);
    if (ZstdFfi.isAvailable) {
      try {
        return ZstdFfi.decompress(input, dict: dict);
      } catch (_) {
        if (isZstdFrame) rethrow;
      }
    } else if (isZstdFrame) {
      throw StateError('libzstd is not available to decode a Zstandard frame');
    }

    // Fallback attempt to GZIP if magic header check was skipped
    try {
      return Uint8List.fromList(gzip.decode(input));
    } catch (_) {}

    return input;
  }

  static bool _hasGzipMagic(Uint8List input) =>
      input.length >= 2 && input[0] == 0x1F && input[1] == 0x8B;

  /// Whether [input] starts with the Zstandard frame magic number
  /// (`0xFD2FB528`, little-endian `28 B5 2F FD`) or a Zstandard skippable
  /// frame magic (`0x184D2A50` - `0x184D2A5F`, little-endian `50..5F 2A 4D 18`).
  static bool _hasZstdFrameMagic(Uint8List input) {
    if (input.length < 4) return false;
    final isStandard =
        input[0] == 0x28 &&
        input[1] == 0xB5 &&
        input[2] == 0x2F &&
        input[3] == 0xFD;
    if (isStandard) return true;
    final isSkippable =
        (input[0] >= 0x50 && input[0] <= 0x5F) &&
        input[1] == 0x2A &&
        input[2] == 0x4D &&
        input[3] == 0x18;
    return isSkippable;
  }

  static ({int address, int length}) _copyBytesToOffHeap(Uint8List bytes) {
    if (bytes.isEmpty) return (address: 0, length: 0);
    final ptr = malloc<Uint8>(bytes.length);
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return (address: ptr.address, length: bytes.length);
  }

  static ({int address, int length})? _tryDecodeGzipToOffHeap(Uint8List view) {
    try {
      final decoded = Uint8List.fromList(gzip.decode(view));
      return _copyBytesToOffHeap(decoded);
    } catch (_) {
      return null;
    }
  }

  /// Decompresses bytes compressed with Zstandard (or Gzip fallback) directly into a
  /// native `malloc` buffer and returns `(address, length)` without allocating a Dart [Uint8List].
  static ({int address, int length}) decompressZstdToOffHeap(
    Uint8List input, {
    int? srcAddress,
    int? srcLength,
    Uint8List? dict,
  }) {
    final bool hasNativeSrc =
        srcAddress != null &&
        srcAddress != 0 &&
        srcLength != null &&
        srcLength > 0;
    final int effectiveLen = hasNativeSrc ? srcLength : input.length;
    if (effectiveLen == 0) return (address: 0, length: 0);

    final Uint8List view = hasNativeSrc
        ? Pointer<Uint8>.fromAddress(srcAddress).asTypedList(effectiveLen)
        : input;

    if (_hasGzipMagic(view)) {
      final gzipDecoded = _tryDecodeGzipToOffHeap(view);
      if (gzipDecoded != null) return gzipDecoded;
    }

    if (ShardedManifestCodec.isSkippablePmsiFrame(view)) {
      final manifest = ShardedManifestCodec.decode(view);
      final monolithicFb = ManifestFlatBuffer.serialize(manifest);
      return _copyBytesToOffHeap(monolithicFb);
    }

    final isZstdFrame = _hasZstdFrameMagic(view);
    if (ZstdFfi.isAvailable) {
      try {
        return ZstdFfi.decompressToOffHeap(
          input,
          srcAddress: srcAddress,
          srcLength: srcLength,
          dict: dict,
        );
      } catch (_) {
        if (isZstdFrame) rethrow;
      }
    } else if (isZstdFrame) {
      throw StateError('libzstd is not available to decode a Zstandard frame');
    }

    return _tryDecodeGzipToOffHeap(view) ?? _copyBytesToOffHeap(view);
  }

  /// Trains a Zstandard dictionary (`zdict`, ~110 KB) across a representative sample of chunks using Dart FFI FastCover.
  static Uint8List trainZstdDictionary(
    List<Uint8List> samples, {
    int maxDictSize = 112640,
    int compressionLevel = 19,
    int accel = 10,
    int f = 20,
    int d = 8,
    int k = 200,
  }) {
    final validSamples = samples.where((s) => s.isNotEmpty).toList();
    if (validSamples.isEmpty) {
      return Uint8List(0);
    }

    if (ZstdFfi.isFastCoverAvailable) {
      try {
        return ZstdFfi.trainFastCover(
          validSamples,
          maxDictSize: maxDictSize,
          accel: accel,
          f: f,
          d: d,
          k: k,
          compressionLevel: compressionLevel,
        );
      } catch (_) {}
    }

    if (ZstdFfi.isTrainingAvailable) {
      try {
        return ZstdFfi.trainDictionary(
          validSamples,
          maxDictSize: maxDictSize,
          compressionLevel: compressionLevel,
          preferFastCover: true,
        );
      } catch (_) {}
    }

    return _buildFallbackDictionary(validSamples, maxDictSize);
  }

  static Uint8List _buildFallbackDictionary(
    List<Uint8List> validSamples,
    int maxDictSize,
  ) {
    final bb = BytesBuilder(copy: false);
    // ASCII 'ZDICTRAW' (8 bytes). Prevents a raw-content fallback dictionary
    // from starting at byte 0 with a PE 'MZ' header from validSamples[0]
    // (which triggers Windows antivirus quarantine on %TEMP% CAS files), while
    // remaining distinct from ZDICT_MAGICNUMBER (0xEC30A437) so libzstd accepts
    // it as a raw-content dictionary.
    const prefix = <int>[0x5A, 0x44, 0x49, 0x43, 0x54, 0x52, 0x41, 0x57];
    if (maxDictSize >= prefix.length) {
      bb.add(prefix);
    }
    for (final s in validSamples) {
      if (bb.length + s.length > maxDictSize) {
        final rem = maxDictSize - bb.length;
        if (rem > 0) {
          bb.add(s.sublist(0, rem));
        }
        break;
      }
      bb.add(s);
    }
    return bb.toBytes();
  }
}
