import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;

import '../cas_storage.dart';
import '../common/archive_util.dart';
import '../common/component_filter.dart';
import '../common/manifest_converter.dart';
import '../common/project_profile.dart';
import '../common/schema.dart';
import '../common/telemetry.dart';
import '../common/tracing.dart';
import '../manifest_model.dart';
import '../src/ffi/crypto_ffi.dart';
import '../src/ffi/posix_ffi.dart';
import '../tri_path_dispatcher.dart';
import '../zucchini_process.dart';

/// Missing chunk descriptor identified during delta queries.
class MissingChunk {
  final Uint8List hashBlob;
  final String hashHex;
  final int size;

  MissingChunk({
    required this.hashBlob,
    required this.hashHex,
    required this.size,
  });

  @override
  String toString() => 'MissingChunk($hashHex, $size bytes)';
}

/// Chunk entry in an artifact reconstruction recipe.
class RecipeChunk {
  final int chunkIndex;
  final Uint8List hashBlob;
  final String hashHex;
  final int chunkSize;

  RecipeChunk({
    required this.chunkIndex,
    required this.hashBlob,
    required this.hashHex,
    required this.chunkSize,
  });
}

/// Metadata entry in an artifact reconstruction recipe.
class RecipeMetadata {
  final String? engine;
  final int? skeletonSize;
  final String? skeletonHash;
  final int? refsSize;
  final String? refsHash;
  final Uint8List? refsBlob;
  final String? refsUrl;
  final List<RecipeChunk>? refsChunks;
  final int? compressedSize;
  final String? compressionAlgorithm;
  final String? blobHash;
  final String? blobUrl;
  final Uint8List? blobData;

  RecipeMetadata({
    this.engine,
    this.skeletonSize,
    this.skeletonHash,
    this.refsSize,
    this.refsHash,
    this.refsBlob,
    this.refsUrl,
    this.refsChunks,
    this.compressedSize,
    this.compressionAlgorithm,
    this.blobHash,
    this.blobUrl,
    this.blobData,
  });
}

/// Assembly recipe detailing how to reconstruct a specific artifact.
class ArtifactRecipe {
  final int id;
  final String version;
  final String path;
  final String routingType;
  final int finalSize;
  final String finalHash;
  final int? mode;
  final String component;
  final String? subComponent;
  final String hostOs;
  final String hostArch;
  final String targetAbi;
  final String buildMode;
  final bool isRequired;
  final bool isDebugSymbol;
  final List<RecipeChunk> chunks;
  final RecipeMetadata? metadata;

  ArtifactRecipe({
    required this.id,
    required this.version,
    required this.path,
    required this.routingType,
    required this.finalSize,
    required this.finalHash,
    this.mode,
    this.component = 'universal',
    this.subComponent,
    this.hostOs = 'any',
    this.hostArch = 'any',
    this.targetAbi = 'any',
    this.buildMode = 'any',
    this.isRequired = false,
    this.isDebugSymbol = false,
    required this.chunks,
    this.metadata,
  });

  RoutingType get route => RoutingType.fromString(routingType);
}

/// Result of a version pruning garbage collection pass.
class GcResult {
  final String version;
  final int deletedArtifacts;
  final int prunedChunks;
  final int remainingArtifacts;
  final int remainingChunks;

  GcResult({
    required this.version,
    required this.deletedArtifacts,
    required this.prunedChunks,
    required this.remainingArtifacts,
    required this.remainingChunks,
  });

  @override
  String toString() =>
      'GcResult(version: $version, deletedArtifacts: $deletedArtifacts, '
      'prunedChunks: $prunedChunks, remainingArtifacts: $remainingArtifacts, '
      'remainingChunks: $remainingChunks)';
}

/// Report of a client reconstruction operation.
class ClientReconstructionReport {
  final String version;
  final int totalArtifacts;
  final int succeeded;
  final int failed;
  final int totalBytesWritten;
  final List<String> errors;
  final SessionTelemetry? telemetry;

  ClientReconstructionReport({
    required this.version,
    required this.totalArtifacts,
    required this.succeeded,
    required this.failed,
    required this.totalBytesWritten,
    required this.errors,
    this.telemetry,
  });

  bool get isSuccess => failed == 0 && errors.isEmpty;

  @override
  String toString() =>
      telemetry?.formatReport() ??
      'ClientReconstructionReport(version: $version, total: $totalArtifacts, '
          'succeeded: $succeeded, failed: $failed, '
          'bytesWritten: ${(totalBytesWritten / (1024 * 1024)).toStringAsFixed(2)} MB, '
          'errors: ${errors.length})';
}

/// Manages the local developer Content-Addressable Storage (CAS).
/// Pure Dart in-memory / file-backed implementation.
class ClientCasDb {
  final String? dbPath;
  final TraceRecorder? tracer;
  final CasPool? _casPool;
  final Map<String, ReleaseManifest> _manifests = {};
  final Map<String, Uint8List> _chunks = {};
  final Map<int, Uint8List> _refsBlobs = {};
  final Map<int, Uint8List> _blobData = {};

  ClientCasDb({this.dbPath, this.tracer, this._casPool});

  /// Opens or creates a persistent CAS database backed by a local CAS pool directory.
  factory ClientCasDb.open(String path, {TraceRecorder? tracer}) {
    final file = File(path);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    if (!file.existsSync()) {
      try {
        file.writeAsStringSync('');
      } catch (_) {}
    }
    final storageDir = Directory(p.join(p.dirname(path), 'cas_pool'));
    final db = ClientCasDb(
      dbPath: path,
      tracer: tracer,
      casPool: CasPool(storageDir),
    );
    db._loadPersistedManifests();
    return db;
  }

  /// Validates and normalizes [version] for safe use inside a manifest filename
  /// segment, rejecting `/`, `\`, `..`, and ASCII control characters.
  static String sanitizeVersionFilenameSegment(String version) =>
      _sanitizeVersionFilenameSegment(version);

  static String _sanitizeVersionFilenameSegment(String version) {
    final trimmed = version.trim();
    if (trimmed.isEmpty ||
        trimmed == '.' ||
        trimmed == '..' ||
        trimmed.contains('/') ||
        trimmed.contains('\\') ||
        trimmed.contains('..') ||
        _hasControlChars(trimmed)) {
      throw ArgumentError.value(
        version,
        'version',
        'Invalid or unsafe version filename segment',
      );
    }
    return trimmed;
  }

  static bool _hasControlChars(String value) {
    for (int i = 0; i < value.length; i++) {
      final code = value.codeUnitAt(i);
      if (code <= 0x1F || code == 0x7F) return true;
    }
    return false;
  }

  void _loadPersistedManifests() {
    if (dbPath == null) return;
    final manifestsDir = Directory(p.join(p.dirname(dbPath!), 'manifests'));
    if (!manifestsDir.existsSync()) return;
    for (final entity in manifestsDir.listSync().whereType<File>()) {
      if (_isSupportedManifestFile(entity.path)) {
        _tryLoadManifestFile(entity);
      }
    }
  }

  static bool _isSupportedManifestFile(String filePath) {
    final lower = filePath.toLowerCase();
    return lower.endsWith('.fb.zst') ||
        lower.endsWith('.fb') ||
        lower.endsWith('.json');
  }

  void _tryLoadManifestFile(File entity) {
    try {
      final manifest = ManifestConverter.load(entity.path);
      if (manifest.releaseId.isNotEmpty) {
        _manifests[manifest.releaseId] = manifest;
      }
      final baseName = _extractVersionFromManifestFilename(
        p.basename(entity.path),
      );
      if (baseName.isNotEmpty) {
        _manifests[baseName] = manifest;
      }
    } catch (_) {}
  }

  static String _extractVersionFromManifestFilename(String fileName) {
    final stripped = fileName.startsWith('manifest_')
        ? fileName.substring(9)
        : fileName;
    if (stripped.endsWith('.fb.zst')) {
      return stripped.substring(0, stripped.length - 7);
    }
    if (stripped.endsWith('.zst') ||
        stripped.endsWith('.fb') ||
        stripped.endsWith('.json') ||
        stripped.endsWith('.db')) {
      return p.withoutExtension(stripped);
    }
    return stripped;
  }

  /// Creates an ephemeral in-memory CAS database.
  factory ClientCasDb.inMemory({TraceRecorder? tracer}) {
    return ClientCasDb(tracer: tracer);
  }

  /// Disposes database in-memory resources.
  void dispose() {
    _manifests.clear();
    _chunks.clear();
    _refsBlobs.clear();
    _blobData.clear();
  }

  static String computeSha256(Uint8List bytes) =>
      CryptoFfi.computeSha256(bytes);

  /// Imports a manifest from any supported format (.fb, .fb.zst, .json).
  ReleaseManifest importManifest(String manifestPath, {String? aliasVersion}) {
    final manifest = ManifestConverter.load(manifestPath);
    importReleaseManifest(manifest, aliasVersion: aliasVersion);
    return manifest;
  }

  /// Imports a manifest file into local CAS.
  ReleaseManifest importManifestDb(
    String manifestDbPath, {
    String? aliasVersion,
  }) {
    return importManifest(manifestDbPath, aliasVersion: aliasVersion);
  }

  /// Imports a [ReleaseManifest] model object into local CAS.
  void importReleaseManifest(ReleaseManifest manifest, {String? aliasVersion}) {
    final safeReleaseId = _sanitizeVersionFilenameSegment(manifest.releaseId);
    final safeAlias =
        (aliasVersion != null &&
            aliasVersion.isNotEmpty &&
            aliasVersion != manifest.releaseId)
        ? _sanitizeVersionFilenameSegment(aliasVersion)
        : null;
    final trace = tracer ?? TraceRecorder.instance;
    trace.traceSync('import_release_manifest', () {
      _manifests[manifest.releaseId] = manifest;
      if (safeAlias != null) {
        _manifests[aliasVersion!] = manifest;
      }
      _persistManifestToDisk(manifest, safeReleaseId, safeAlias: safeAlias);
    }, category: 'db');
  }

  void _persistManifestToDisk(
    ReleaseManifest manifest,
    String safeReleaseId, {
    String? safeAlias,
  }) {
    if (dbPath == null) return;
    try {
      final manifestsDir = Directory(p.join(p.dirname(dbPath!), 'manifests'));
      if (!manifestsDir.existsSync()) {
        manifestsDir.createSync(recursive: true);
      }
      ManifestConverter.save(
        manifest,
        p.join(manifestsDir.path, 'manifest_$safeReleaseId.fb.zst'),
      );
      if (safeAlias != null) {
        ManifestConverter.save(
          manifest,
          p.join(manifestsDir.path, 'manifest_$safeAlias.fb.zst'),
        );
      }
    } catch (_) {}
  }

  String _cleanHex(String hash) => cleanHashPrefix(hash);

  /// Queries all missing chunks required by [version] that are not yet downloaded in the CAS pool.
  List<MissingChunk> getMissingChunks(
    String version, {
    ComponentFilter? filter,
  }) {
    final manifest = _manifests[version];
    if (manifest == null) return [];

    final matchingArtifacts = filter != null
        ? manifest.artifacts.where(filter.matches)
        : manifest.artifacts;
    final missingMap = <String, MissingChunk>{};
    for (final art in matchingArtifacts) {
      _collectMissingForArtifact(missingMap, art);
    }
    if (manifest.dictHash != null && manifest.dictHash!.isNotEmpty) {
      _recordIfMissing(missingMap, manifest.dictHash!, manifest.dictSize ?? 0);
    }
    return missingMap.values.toList();
  }

  void _collectMissingForArtifact(
    Map<String, MissingChunk> missingMap,
    ManifestArtifact art,
  ) {
    if (art.chunks != null) {
      for (final chunk in art.chunks!) {
        _recordIfMissing(missingMap, chunk.hash, chunk.size);
      }
    }
    final norm = art.normalization;
    if (norm != null) {
      _collectMissingForNormalization(missingMap, norm);
    } else if (art.blob != null && art.routingType != 'symlink') {
      _recordIfMissing(
        missingMap,
        art.blob!.blobHash,
        art.blob!.compressedSize,
      );
    }
  }

  void _collectMissingForNormalization(
    Map<String, MissingChunk> missingMap,
    NormalizationMetadata norm,
  ) {
    final refsChunks = norm.refsChunks;
    if (refsChunks != null && refsChunks.isNotEmpty) {
      for (final rc in refsChunks) {
        _recordIfMissing(missingMap, rc.hash, rc.size);
      }
    } else if (norm.refsHash.isNotEmpty) {
      _recordIfMissing(missingMap, norm.refsHash, norm.refsSize);
    }
  }

  void _recordIfMissing(
    Map<String, MissingChunk> missingMap,
    String rawHash,
    int size,
  ) {
    if (rawHash.isEmpty) return;
    final blob = hashStringToBlob(rawHash);
    if (hasChunk(blob)) return;
    final hex = _canonicalMissingHashHex(rawHash, blob);
    missingMap[hex] = MissingChunk(hashBlob: blob, hashHex: hex, size: size);
  }

  static String _canonicalMissingHashHex(String rawHash, Uint8List blob) {
    if (rawHash.startsWith('xxh128:') || rawHash.startsWith('sha256:')) {
      return rawHash;
    }
    final hex = bytesToHex(blob);
    return blob.length == 16 ? 'xxh128:$hex' : 'sha256:$hex';
  }

  /// Queries all artifacts in [version] that have missing B_refs blobs.
  List<({int artifactId, String path, String refsHash, String? refsUrl})>
  getMissingRefs(String version) {
    final manifest = _manifests[version];
    if (manifest == null) return [];

    final missing =
        <({int artifactId, String path, String refsHash, String? refsUrl})>[];
    int idCounter = 1;
    for (final art in manifest.artifacts) {
      final artId = idCounter++;
      final norm = art.normalization;
      if (art.routingType == 'normalized_cdc' &&
          norm != null &&
          _isArtifactRefsMissing(artId, norm)) {
        missing.add((
          artifactId: artId,
          path: art.path,
          refsHash: norm.refsHash,
          refsUrl: norm.refsUrl,
        ));
      }
    }
    return missing;
  }

  bool _isArtifactRefsMissing(int artId, NormalizationMetadata norm) {
    if (_refsBlobs.containsKey(artId)) return false;
    final refsChunks = norm.refsChunks;
    if (refsChunks != null && refsChunks.isNotEmpty) {
      return refsChunks.any((rc) => !hasChunk(hashStringToBlob(rc.hash)));
    }
    return norm.refsHash.isNotEmpty &&
        !hasChunk(hashStringToBlob(norm.refsHash));
  }

  /// Queries all artifacts in [version] that have missing compressed blob data.
  List<({int artifactId, String path, String blobHash, String? blobUrl})>
  getMissingBlobs(String version) {
    final manifest = _manifests[version];
    if (manifest == null) return [];

    final missing =
        <({int artifactId, String path, String blobHash, String? blobUrl})>[];
    int idCounter = 1;
    for (final art in manifest.artifacts) {
      final artId = idCounter++;
      final b = art.blob;
      if (art.routingType == 'blob' &&
          b != null &&
          b.blobHash.isNotEmpty &&
          !_blobData.containsKey(artId) &&
          !hasChunk(hashStringToBlob(b.blobHash))) {
        missing.add((
          artifactId: artId,
          path: art.path,
          blobHash: b.blobHash,
          blobUrl: b.blobUrl,
        ));
      }
    }
    return missing;
  }

  /// Checks if all chunks and assets for [version] are completely present in the CAS pool.
  bool isVersionComplete(String version) {
    return getMissingChunks(version).isEmpty;
  }

  /// Inserts a chunk payload into the CAS database.
  void putChunk(Uint8List hashBlob, Uint8List data) {
    final hex = bytesToHex(hashBlob);
    if (_casPool != null) {
      _casPool.putByHash(hex, data, cacheInMemory: false);
    } else {
      _chunks[hex] = data;
    }
  }

  /// Inserts a batch of chunks inside a single operation.
  void putChunksBatch(Iterable<({Uint8List hashBlob, Uint8List data})> chunks) {
    for (final chunk in chunks) {
      putChunk(chunk.hashBlob, chunk.data);
    }
  }

  /// Retrieves chunk payload by its 16-byte raw BLOB hash.
  Uint8List? getChunk(Uint8List hashBlob) {
    final hex = bytesToHex(hashBlob);
    if (_casPool != null) {
      return _casPool.getByHash(hex, cacheInMemory: false);
    }
    return _chunks[hex];
  }

  /// Checks if a chunk payload exists in the CAS database.
  bool hasChunk(Uint8List hashBlob) {
    final hex = bytesToHex(hashBlob);
    if (_chunks.containsKey(hex)) return true;
    if (_casPool == null || hex.length < 32 || hex.length > 64) return false;
    return _casPool.hasEntry(hex);
  }

  /// Updates or inserts reference metadata blob (B_refs) for an artifact.
  void updateRefsBlob(int artifactId, Uint8List refsBlob) {
    _refsBlobs[artifactId] = refsBlob;
  }

  /// Updates or inserts raw compressed blob data for an artifact.
  void updateBlobData(int artifactId, Uint8List blobData) {
    _blobData[artifactId] = blobData;
  }

  /// Streams and returns the full ordered assembly recipes for all artifacts in [version].
  List<ArtifactRecipe> getAssemblyRecipes(
    String version, {
    ComponentFilter? filter,
  }) {
    final manifest = _manifests[version];
    if (manifest == null) return [];

    int idCounter = 1;
    final recipes = <ArtifactRecipe>[];
    for (final art in manifest.artifacts) {
      final artId = idCounter++;
      if (filter != null && !filter.matches(art)) continue;
      recipes.add(_buildArtifactRecipe(version, artId, art));
    }
    return recipes;
  }

  ArtifactRecipe _buildArtifactRecipe(
    String version,
    int artId,
    ManifestArtifact art,
  ) {
    return ArtifactRecipe(
      id: artId,
      version: version,
      path: art.path,
      routingType: art.routingType,
      finalSize: art.finalSize,
      finalHash: art.finalHash,
      mode: art.mode,
      component: art.component,
      subComponent: art.subComponent,
      hostOs: art.hostOs,
      hostArch: art.hostArch,
      targetAbi: art.targetAbi,
      buildMode: art.buildMode,
      isRequired: art.isRequired,
      isDebugSymbol: art.isDebugSymbol,
      chunks: _toRecipeChunks(art.chunks),
      metadata: _buildRecipeMetadata(artId, art),
    );
  }

  static List<RecipeChunk> _toRecipeChunks(List<ManifestChunk>? source) {
    if (source == null || source.isEmpty) return <RecipeChunk>[];
    return <RecipeChunk>[
      for (int i = 0; i < source.length; i++)
        RecipeChunk(
          chunkIndex: i,
          hashBlob: hashStringToBlob(source[i].hash),
          hashHex: source[i].hash,
          chunkSize: source[i].size,
        ),
    ];
  }

  RecipeMetadata? _buildRecipeMetadata(int artId, ManifestArtifact art) {
    final n = art.normalization;
    if (n != null) {
      final hasRefsChunks = n.refsChunks != null && n.refsChunks!.isNotEmpty;
      return RecipeMetadata(
        engine: n.engine,
        skeletonSize: n.skeletonSize,
        skeletonHash: n.skeletonHash,
        refsSize: n.refsSize,
        refsHash: n.refsHash,
        refsBlob: _refsBlobs[artId],
        refsUrl: n.refsUrl,
        refsChunks: hasRefsChunks ? _toRecipeChunks(n.refsChunks) : null,
      );
    }
    final b = art.blob;
    if (b != null) {
      return RecipeMetadata(
        compressedSize: b.compressedSize,
        compressionAlgorithm: b.compressionAlgorithm,
        blobHash: b.blobHash,
        blobUrl: b.blobUrl,
        blobData: _blobData[artId],
      );
    }
    return null;
  }

  /// Retrieves assembly recipes for all internal child entries of [archivePath] in [version].
  List<ArtifactRecipe> getChildRecipesForArchive(
    String version,
    String archivePath,
  ) {
    final all = getAssemblyRecipes(version);
    return all
        .where(
          (r) =>
              isArchivePath(r.path) &&
              decodeArchivePath(r.path).archivePath == archivePath,
        )
        .toList();
  }

  /// Assembles the bit-exact payload bytes for an artifact according to its recipe and routing_type.
  Uint8List assembleRecipeBytes(
    ArtifactRecipe recipe, {
    bool allowArchiveSizeMismatch = false,
  }) {
    final trace = tracer ?? TraceRecorder.instance;
    final targetBytes = switch (recipe.route) {
      RoutingType.archive => _assembleArchiveRecipe(
        recipe,
        trace,
        allowArchiveSizeMismatch: allowArchiveSizeMismatch,
      ),
      RoutingType.normalizedCdc => _assembleNormalizedCdcRecipe(recipe, trace),
      RoutingType.cdc => _concatenateRecipeChunks(
        recipe.chunks,
        'chunk',
        'cdc ${recipe.path}',
      ),
      RoutingType.blob => _assembleBlobRecipe(recipe, trace),
      RoutingType.dir || RoutingType.symlink => throw UnsupportedError(
        'Unknown routing type ${recipe.routingType}',
      ),
    };
    _verifyPayload(
      targetBytes,
      recipe,
      allowArchiveSizeMismatch: allowArchiveSizeMismatch,
    );
    return targetBytes;
  }

  Uint8List _assembleArchiveRecipe(
    ArtifactRecipe recipe,
    TraceRecorder trace, {
    required bool allowArchiveSizeMismatch,
  }) {
    final childRecipes = getChildRecipesForArchive(recipe.version, recipe.path);
    final entries = <ArchiveEntry>[];
    for (final child in childRecipes) {
      final childBytes = assembleRecipeBytes(
        child,
        allowArchiveSizeMismatch: allowArchiveSizeMismatch,
      );
      final decoded = decodeArchivePath(child.path);
      final safeInternalName = sanitizeArchiveEntryName(decoded.internalPath);
      if (safeInternalName == null) {
        throw ArgumentError.value(
          decoded.internalPath,
          'child.path',
          'Unsafe archive member path in ${recipe.path}',
        );
      }
      entries.add(
        ArchiveEntry(
          name: safeInternalName,
          data: childBytes,
          mode: child.mode ?? ArchiveEntry.kDefaultPosixMode,
        ),
      );
    }
    return trace.traceSync(
      'reroll_archive',
      () => ArchiveUtil.createDeterministicZip(entries),
      category: 'archive',
      args: {'path': recipe.path, 'entries': entries.length},
    );
  }

  Uint8List _assembleNormalizedCdcRecipe(
    ArtifactRecipe recipe,
    TraceRecorder trace,
  ) {
    final skeletonBytes = _concatenateRecipeChunks(
      recipe.chunks,
      'chunk',
      'normalized_cdc ${recipe.path}',
    );
    _verifySkeletonHash(skeletonBytes, recipe);
    final rawRefs = _resolveNormalizedRefsBytes(recipe);
    if (rawRefs == null || rawRefs.isEmpty) {
      return skeletonBytes;
    }
    final mergeResult = trace.traceSync(
      'zucchini_merge',
      () => ZucchiniRunner.mergeBytes(skeletonBytes, rawRefs),
      category: 'zucchini',
      args: {'path': recipe.path},
    );
    if (!mergeResult.success || mergeResult.outputBytes == null) {
      throw StateError(
        'zucchini merge failed on ${recipe.path}: ${mergeResult.errorMessage}',
      );
    }
    return mergeResult.outputBytes!;
  }

  void _verifySkeletonHash(Uint8List skeletonBytes, ArtifactRecipe recipe) {
    final expectedSkel = recipe.metadata?.skeletonHash;
    if (expectedSkel == null || expectedSkel.isEmpty) return;
    final actualSkel = computeSha256(skeletonBytes);
    if (actualSkel != expectedSkel) {
      throw StateError(
        'Skeleton hash mismatch on ${recipe.path}: expected $expectedSkel, got $actualSkel',
      );
    }
  }

  Uint8List? _resolveNormalizedRefsBytes(ArtifactRecipe recipe) {
    final meta = recipe.metadata;
    if (meta == null) return null;
    if (meta.refsChunks != null &&
        meta.refsChunks!.isNotEmpty &&
        meta.refsBlob == null) {
      return _concatenateRecipeChunks(
        meta.refsChunks!,
        'B_refs chunk',
        recipe.path,
      );
    }
    final compressedRefs =
        meta.refsBlob ??
        (meta.refsHash != null && meta.refsHash!.isNotEmpty
            ? getChunk(hashStringToBlob(meta.refsHash!))
            : null);
    if (compressedRefs == null) {
      if (meta.refsHash == null || meta.refsHash!.isEmpty) return null;
      throw StateError('Missing B_refs blob for ${recipe.path}');
    }
    return TriPathDispatcher.decompressZstd(compressedRefs);
  }

  Uint8List _concatenateRecipeChunks(
    List<RecipeChunk> chunks,
    String chunkLabel,
    String targetLabel,
  ) {
    final builder = BytesBuilder(copy: false);
    for (final chunk in chunks) {
      final chunkBytes = getChunk(chunk.hashBlob);
      if (chunkBytes == null) {
        throw StateError(
          'Missing $chunkLabel ${chunk.hashHex} for $targetLabel',
        );
      }
      builder.add(chunkBytes);
    }
    return builder.takeBytes();
  }

  Uint8List _assembleBlobRecipe(ArtifactRecipe recipe, TraceRecorder trace) {
    final meta = recipe.metadata;
    final compressedBlob =
        meta?.blobData ??
        (meta?.blobHash != null && meta!.blobHash!.isNotEmpty
            ? getChunk(hashStringToBlob(meta.blobHash!))
            : null);
    if (compressedBlob == null) {
      throw StateError('Missing blob payload for ${recipe.path}');
    }
    return trace.traceSync(
      'decompress_zstd_blob',
      () => TriPathDispatcher.decompressZstd(compressedBlob),
      category: 'io',
      args: {'path': recipe.path},
    );
  }

  void _verifyPayload(
    Uint8List bytes,
    ArtifactRecipe recipe, {
    bool allowArchiveSizeMismatch = false,
  }) {
    if (recipe.route == RoutingType.archive && allowArchiveSizeMismatch) {
      _verifyArchiveMembers(bytes, recipe);
      return;
    }
    if (bytes.length != recipe.finalSize) {
      throw StateError(
        'Size mismatch on ${recipe.path}: expected ${recipe.finalSize}, got ${bytes.length}',
      );
    }
    final actualHash = computeSha256(bytes);
    if (actualHash != recipe.finalHash) {
      throw StateError(
        'Hash mismatch on ${recipe.path}: expected ${recipe.finalHash}, got $actualHash',
      );
    }
  }

  void _verifyArchiveMembers(Uint8List bytes, ArtifactRecipe recipe) {
    final childRecipes = getChildRecipesForArchive(recipe.version, recipe.path);
    if (childRecipes.isEmpty) return;
    final unrolledEntries = ArchiveUtil.unrollArchive(bytes);
    final entryMap = {for (final e in unrolledEntries) e.name: e};
    for (final child in childRecipes) {
      _verifySingleArchiveMember(entryMap, recipe.path, child);
    }
  }

  void _verifySingleArchiveMember(
    Map<String, ArchiveEntry> entryMap,
    String archivePath,
    ArtifactRecipe child,
  ) {
    final internalName = decodeArchivePath(child.path).internalPath;
    final entry = entryMap[internalName];
    if (entry == null) {
      throw StateError(
        'Archive $archivePath is missing expected member $internalName',
      );
    }
    if (entry.data.length != child.finalSize) {
      throw StateError(
        'Member size mismatch in $archivePath for $internalName: expected ${child.finalSize}, got ${entry.data.length}',
      );
    }
    final entryHash = computeSha256(entry.data);
    if (entryHash != child.finalHash) {
      throw StateError(
        'Member hash mismatch in $archivePath for $internalName: expected ${child.finalHash}, got $entryHash',
      );
    }
  }

  /// Reconstructs all artifacts for [version] from the CAS database into [outputDir].
  Future<ClientReconstructionReport> reconstructVersion(
    String version,
    Directory outputDir, {
    bool allowArchiveSizeMismatch = false,
    ComponentFilter? filter,
  }) async {
    final sw = clock.stopwatch()..start();
    final allRecipes = getAssemblyRecipes(version, filter: filter);
    final topLevelRecipes = allRecipes
        .where((r) => !isArchivePath(r.path))
        .toList();

    int succeeded = 0;
    int failed = 0;
    int totalBytesWritten = 0;
    final errors = <String>[];

    for (final recipe in topLevelRecipes) {
      try {
        totalBytesWritten += _reconstructSingleRecipe(
          recipe,
          outputDir,
          allowArchiveSizeMismatch: allowArchiveSizeMismatch,
        );
        succeeded++;
      } catch (e) {
        failed++;
        errors.add('${recipe.path}: $e');
      }
    }

    final manifest = _manifests[version];
    if (errors.isEmpty) {
      await _runPostReconstructHooks(manifest, outputDir);
    }
    sw.stop();

    final targetSdkTotalChunks = _countTargetSdkChunks(manifest, filter);
    final telemetry = SessionTelemetry(
      targetRelease: version,
      targetSdkTotalSize: totalBytesWritten,
      targetSdkTotalFiles: topLevelRecipes.length,
      targetSdkTotalChunks: targetSdkTotalChunks,
      preservedFilesCount: 0,
      preservedFilesBytes: 0,
      localSlicesReusedCount: targetSdkTotalChunks ?? 0,
      localSlicesReusedBytes: totalBytesWritten,
      deltaChunks: const DownloadCategoryStats(),
      pointerTables: const DownloadCategoryStats(),
      debugBlobs: const DownloadCategoryStats(),
      metadata: const MetadataDownloadStats(),
      updatedFilesCount: succeeded,
      deletedFilesCount: 0,
      totalBytesWritten: totalBytesWritten,
      duration: sw.elapsed,
    );

    return ClientReconstructionReport(
      version: version,
      totalArtifacts: topLevelRecipes.length,
      succeeded: succeeded,
      failed: failed,
      totalBytesWritten: totalBytesWritten,
      errors: errors,
      telemetry: telemetry,
    );
  }

  int _reconstructSingleRecipe(
    ArtifactRecipe recipe,
    Directory outputDir, {
    required bool allowArchiveSizeMismatch,
  }) {
    return switch (recipe.route) {
      RoutingType.dir => _reconstructDirectory(recipe, outputDir),
      RoutingType.symlink => _reconstructSymlink(recipe, outputDir),
      RoutingType.cdc ||
      RoutingType.normalizedCdc ||
      RoutingType.archive ||
      RoutingType.blob => _reconstructRegularFile(
        recipe,
        outputDir,
        allowArchiveSizeMismatch: allowArchiveSizeMismatch,
      ),
    };
  }

  int _reconstructDirectory(ArtifactRecipe recipe, Directory outputDir) {
    final safeDirPath = sanitizeRelativePath(outputDir.path, recipe.path);
    final destDir = Directory(safeDirPath);
    if (!destDir.existsSync()) {
      destDir.createSync(recursive: true);
    }
    if (recipe.mode != null && !Platform.isWindows) {
      PosixFfi.chmod(destDir.path, recipe.mode! & 0x1FF);
    }
    return 0;
  }

  int _reconstructSymlink(ArtifactRecipe recipe, Directory outputDir) {
    final linkTarget = resolveSymlinkTarget(
      path: recipe.path,
      finalHash: recipe.finalHash,
      blobHash: recipe.metadata?.blobHash,
    );
    final safeDestPath = sanitizeRelativePath(
      outputDir.path,
      recipe.path,
      symlinkTarget: linkTarget,
    );
    final destLink = Link(safeDestPath);
    if (!destLink.parent.existsSync()) {
      destLink.parent.createSync(recursive: true);
    }
    _deleteExistingEntityForSymlink(safeDestPath);
    destLink.createSync(linkTarget);
    return linkTarget.length;
  }

  static void _deleteExistingEntityForSymlink(String path) {
    try {
      if (FileSystemEntity.isLinkSync(path)) {
        Link(path).deleteSync();
      } else if (FileSystemEntity.isDirectorySync(path)) {
        Directory(path).deleteSync(recursive: true);
      } else if (FileSystemEntity.isFileSync(path)) {
        File(path).deleteSync();
      }
    } catch (_) {}
  }

  int _reconstructRegularFile(
    ArtifactRecipe recipe,
    Directory outputDir, {
    required bool allowArchiveSizeMismatch,
  }) {
    final safeDestPath = sanitizeRelativePath(outputDir.path, recipe.path);
    final destFile = File(safeDestPath);
    if (!destFile.parent.existsSync()) {
      destFile.parent.createSync(recursive: true);
    }

    final targetBytes = assembleRecipeBytes(
      recipe,
      allowArchiveSizeMismatch: allowArchiveSizeMismatch,
    );
    _writeAtomicallyToDestination(destFile, targetBytes);

    if (recipe.mode != null && !Platform.isWindows) {
      PosixFfi.chmod(destFile.path, recipe.mode! & 0x1FF);
    }
    return targetBytes.length;
  }

  static void _writeAtomicallyToDestination(
    File destFile,
    Uint8List targetBytes,
  ) {
    _ensureWritableForReplace(destFile);
    final tmpFile = File(
      '${destFile.path}.tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      tmpFile.writeAsBytesSync(targetBytes);
      atomicRenameWithTombstone(tmpFile, destFile);
    } finally {
      _tryDeleteFile(tmpFile);
    }
  }

  static void _ensureWritableForReplace(File destFile) {
    if (Platform.isWindows ||
        FileSystemEntity.isLinkSync(destFile.path) ||
        !destFile.existsSync()) {
      return;
    }
    try {
      PosixFfi.chmod(destFile.path, 0x1C0);
    } catch (_) {}
  }

  static void _tryDeleteFile(File file) {
    if (!file.existsSync()) return;
    try {
      file.deleteSync();
    } catch (_) {}
  }

  Future<void> _runPostReconstructHooks(
    ReleaseManifest? manifest,
    Directory outputDir,
  ) async {
    final profile = manifest != null
        ? ProjectProfile.detectForManifest(manifest, targetDir: outputDir)
        : ProjectProfile.detectForDirectory(outputDir);
    await profile.clientHooks.onPostReconstruct(
      outputDir: outputDir,
      tracer: tracer,
    );
  }

  static int? _countTargetSdkChunks(
    ReleaseManifest? manifest,
    ComponentFilter? filter,
  ) {
    final matchingArtifacts = filter != null
        ? manifest?.artifacts.where(filter.matches)
        : manifest?.artifacts;
    return matchingArtifacts?.fold<int>(
      0,
      (sum, a) => sum + (a.chunks?.length ?? 0),
    );
  }

  /// Executes version pruning garbage collection.
  GcResult pruneVersion(String version, {bool pruneUnreferencedChunks = true}) {
    final safeVersion = _sanitizeVersionFilenameSegment(version);
    final trace = tracer ?? TraceRecorder.instance;
    return trace.traceSync('prune_version', () {
      final manifest = _manifests.remove(version);
      final countBefore = manifest?.artifacts.length ?? 0;
      _deletePersistedManifestFiles(safeVersion);
      final prunedChunks = pruneUnreferencedChunks
          ? pruneUnreferencedData()
          : 0;
      return GcResult(
        version: version,
        deletedArtifacts: countBefore,
        prunedChunks: prunedChunks,
        remainingArtifacts: totalArtifactsCount,
        remainingChunks: totalChunksCount,
      );
    }, category: 'gc');
  }

  void _deletePersistedManifestFiles(String safeVersion) {
    if (dbPath == null) return;
    try {
      final manifestsDir = Directory(p.join(p.dirname(dbPath!), 'manifests'));
      if (!manifestsDir.existsSync()) return;
      final exactNames = <String>{
        'manifest_$safeVersion.fb.zst',
        'manifest_$safeVersion.fb',
        'manifest_$safeVersion.json',
        'manifest_$safeVersion.db',
        '$safeVersion.fb.zst',
        '$safeVersion.fb',
        '$safeVersion.json',
        '$safeVersion.db',
      };
      for (final entity in manifestsDir.listSync().whereType<File>()) {
        if (exactNames.contains(p.basename(entity.path))) {
          entity.deleteSync();
        }
      }
    } catch (_) {}
  }

  /// Total count of artifacts across all versions.
  int get totalArtifactsCount =>
      _manifests.values.fold<int>(0, (sum, m) => sum + m.artifacts.length);

  /// Total count of stored chunks across memory and local CAS storage.
  int get totalChunksCount => _allStoredChunkKeys().length;

  /// List of distinct versions currently present in the database.
  List<String> get storedVersions => _manifests.keys.toList()..sort();

  /// List of distinct versions currently present in the database.
  List<String> listVersions() => storedVersions;

  /// Returns the release manifest for [version] if stored.
  ReleaseManifest? getManifest(String version) => _manifests[version];

  /// Returns artifact records for [version].
  List<
    ({
      int id,
      String version,
      String path,
      String routingType,
      int finalSize,
      String finalHash,
      int? mode,
    })
  >
  getArtifactsForVersion(String version) {
    final manifest = _manifests[version];
    if (manifest == null) return [];

    int idCounter = 1;
    return manifest.artifacts
        .map(
          (a) => (
            id: idCounter++,
            version: version,
            path: a.path,
            routingType: a.routingType,
            finalSize: a.finalSize,
            finalHash: a.finalHash,
            mode: a.mode,
          ),
        )
        .toList();
  }

  /// Prunes unreferenced CAS chunks without removing versions.
  int pruneUnreferencedData() {
    final activeHashes = _collectActiveChunkHashes();
    int pruned = 0;
    for (final k in _allStoredChunkKeys()) {
      if (!activeHashes.contains(k)) {
        _chunks.remove(k);
        _casPool?.deleteEntry(k);
        pruned++;
      }
    }
    return pruned;
  }

  Set<String> _collectActiveChunkHashes() {
    final activeHashes = <String>{};
    for (final m in _manifests.values) {
      for (final a in m.artifacts) {
        _collectArtifactChunkHashes(activeHashes, a);
      }
      if (m.dictHash != null) {
        activeHashes.add(_cleanHex(m.dictHash!));
      }
    }
    return activeHashes;
  }

  void _collectArtifactChunkHashes(
    Set<String> activeHashes,
    ManifestArtifact a,
  ) {
    _addChunkListHashes(activeHashes, a.chunks);
    final norm = a.normalization;
    if (norm != null) {
      activeHashes.add(_cleanHex(norm.refsHash));
      _addChunkListHashes(activeHashes, norm.refsChunks);
    }
    if (a.blob != null) {
      activeHashes.add(_cleanHex(a.blob!.blobHash));
    }
  }

  void _addChunkListHashes(
    Set<String> activeHashes,
    List<ManifestChunk>? chunks,
  ) {
    if (chunks == null) return;
    for (final c in chunks) {
      activeHashes.add(_cleanHex(c.hash));
    }
  }

  Set<String> _allStoredChunkKeys() {
    final keys = Set<String>.from(_chunks.keys);
    if (_casPool != null && _casPool.storageDir.existsSync()) {
      for (final f in _casPool.storageDir.listSync().whereType<File>()) {
        keys.add(p.basename(f.path));
      }
    }
    return keys;
  }

  /// Reclaims free space.
  void vacuum() {}

  /// Deletes a specific version and cascades deletion. Returns null if version not found.
  GcResult? deleteVersion(String version) {
    if (!_manifests.containsKey(version)) return null;
    return pruneVersion(version);
  }

  /// Retrieves release metadata and packfile URL for [version] if stored.
  ({String version, Uint8List? dictHash, int? dictSize, String? packUrl})?
  getReleaseInfo(String version) {
    final m = _manifests[version];
    if (m == null) return null;
    return (
      version: version,
      dictHash: m.dictHash != null ? hashStringToBlob(m.dictHash!) : null,
      dictSize: m.dictSize,
      packUrl: m.packUrl,
    );
  }

  /// Stores or updates release metadata and packfile URL for [version].
  void setReleaseInfo(
    String version, {
    Uint8List? dictHash,
    int? dictSize,
    String? packUrl,
  }) {
    final m = _manifests[version];
    if (m == null) return;
    final safeReleaseId = _sanitizeVersionFilenameSegment(m.releaseId);
    final updated = ReleaseManifest(
      manifestVersion: m.manifestVersion,
      releaseId: m.releaseId,
      totalUncompressedSize: m.totalUncompressedSize,
      artifacts: m.artifacts,
      dictHash: dictHash != null ? blobToHashString(dictHash) : m.dictHash,
      dictSize: dictSize ?? m.dictSize,
      packUrl: packUrl ?? m.packUrl,
      dictOffset: m.dictOffset,
      dictLength: m.dictLength,
      engineRevision: m.engineRevision,
      upstreamArtifacts: m.upstreamArtifacts,
      infoBlock: m.infoBlock,
    );
    _manifests[version] = updated;
    _persistManifestToDisk(updated, safeReleaseId);
  }
}
