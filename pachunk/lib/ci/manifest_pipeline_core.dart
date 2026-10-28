import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../cas_storage.dart';
import '../common/archive_util.dart';
import '../common/ingest_worker_pool.dart';
import '../common/manifest_flatbuffer.dart';
import '../common/packfile.dart';
import '../common/progress_view_model.dart';
import '../common/project_profile.dart';
import '../common/schema.dart';
import '../common/sharded_manifest_codec.dart';
import '../common/tracing.dart';
import '../common/worker_pool.dart';
import '../manifest_model.dart';
import '../tri_path_dispatcher.dart';
import '../xxh3_128.dart';

/// Queue entry representing a unique chunk or pre-compressed stream staged for a packfile.
class PackChunkQueueEntry {
  final Uint8List hashBlob;
  final String hashHex;
  final int size;
  final bool isPrecompressed;
  final bool isRefsChunk;
  Uint8List? compressedData;

  PackChunkQueueEntry({
    required this.hashBlob,
    required this.hashHex,
    required this.size,
    this.isPrecompressed = false,
    this.isRefsChunk = false,
    this.compressedData,
  });
}

/// Shared CI manifest & packfile pipeline primitives used by `CiManifestBuilder`
/// and `ManifestUpdater`.
abstract final class ManifestPipelineCore {
  /// Computes a canonical POSIX-normalized path for [entityPath] relative to [rootPath].
  static String toPosixRelativePath(String entityPath, String rootPath) {
    final rawRel = p.relative(entityPath, from: rootPath).replaceAll('\\', '/');
    final parts = p
        .split(rawRel)
        .where((s) => s.isNotEmpty && s != '.')
        .toList();
    return parts.isEmpty ? '' : p.posix.joinAll(parts);
  }

  /// Sorts [entities] deterministically by their POSIX-normalized path relative to [rootPath].
  static void sortEntitiesByPosixPath(
    List<FileSystemEntity> entities,
    String rootPath,
  ) {
    entities.sort(
      (a, b) => toPosixRelativePath(
        a.path,
        rootPath,
      ).compareTo(toPosixRelativePath(b.path, rootPath)),
    );
  }

  /// Records all ancestor directory prefixes of [relPath] into [parentDirsWithChildren].
  static void recordParentDirectories(
    String relPath,
    Set<String> parentDirsWithChildren,
  ) {
    var cur = p.posix.dirname(relPath);
    while (cur != '.' && cur.isNotEmpty) {
      if (!parentDirsWithChildren.add(cur)) break;
      cur = p.posix.dirname(cur);
    }
  }

  /// Creates a canonical symlink [ProcessedArtifactPayload] (`0xA1FF` mode and UTF-8 byte length).
  static ProcessedArtifactPayload createSymlinkPayload({
    required String path,
    required String target,
    required ArtifactClassification tag,
  }) {
    final targetByteLen = utf8.encode(target).length;
    return ProcessedArtifactPayload(
      path: path,
      routingType: 'symlink',
      finalSize: targetByteLen,
      finalHash: 'symlink:$target',
      mode: 0xA1FF,
      component: tag.component,
      subComponent: tag.subComponent,
      hostOs: tag.hostOs,
      hostArch: tag.hostArch,
      targetAbi: tag.targetAbi,
      buildMode: tag.buildMode,
      isRequired: tag.isRequired,
      isDebugSymbol: tag.isDebugSymbol,
      compressedSize: targetByteLen,
      compressionAlgorithm: 'symlink',
      blobHash: target,
      blobUrl: target,
    );
  }

  /// Creates a canonical directory [ProcessedArtifactPayload].
  static ProcessedArtifactPayload createDirectoryPayload({
    required String path,
    required Directory entity,
    required ArtifactClassification tag,
  }) {
    final mode = !Platform.isWindows ? (entity.statSync().mode & 0x1FF) : 0x1ED;
    return ProcessedArtifactPayload(
      path: path,
      routingType: 'dir',
      finalSize: 0,
      finalHash: '',
      mode: mode,
      component: tag.component,
      subComponent: tag.subComponent,
      hostOs: tag.hostOs,
      hostArch: tag.hostArch,
      targetAbi: tag.targetAbi,
      buildMode: tag.buildMode,
      isRequired: tag.isRequired,
      isDebugSymbol: tag.isDebugSymbol,
    );
  }

  /// Discovers executable artifacts (`normalized_cdc`) within [artifacts].
  static List<ManifestArtifact> discoverBasisExecutables(
    Iterable<ManifestArtifact> artifacts,
  ) {
    return [
      for (final art in artifacts)
        if (art.routingType == 'normalized_cdc' && art.normalization != null)
          art,
    ];
  }

  /// Prepares [FileIngestJob]s for regular files and direct [FileIngestResult]s
  /// for symlinks and empty directories.
  ///
  /// Every job chunks with [fastCdcConfig].
  static ({
    List<FileIngestJob> jobs,
    Map<int, FileIngestResult> directResults,
    int totalScanBytes,
  })
  prepareIngestJobs({
    required List<IngestFileItem> items,
    required ArtifactClassifier classifier,
    required String cdnBaseUrl,
    required String version,
    required bool recordTrace,
    required int zstdLevel,
    required String profileId,
    FastCdcConfig fastCdcConfig = const FastCdcConfig(),
    String? casDirPath,
  }) {
    final jobs = <FileIngestJob>[];
    final directResults = <int, FileIngestResult>{};
    var totalScanBytes = 0;

    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final relPath = item.manifestRelPath;
      final entity = item.entity;
      final baseTag = classifier.classifyArtifact(relPath);
      final tag = (
        component: baseTag.component,
        subComponent: baseTag.subComponent,
        hostOs: item.hostOs ?? baseTag.hostOs,
        hostArch: item.hostArch ?? baseTag.hostArch,
        targetAbi: baseTag.targetAbi,
        buildMode: baseTag.buildMode,
        isRequired: baseTag.isRequired,
        isDebugSymbol: baseTag.isDebugSymbol,
      );

      if (entity is Link) {
        final target = entity.targetSync();
        final payload = createSymlinkPayload(
          path: relPath,
          target: target,
          tag: tag,
        );
        totalScanBytes += payload.finalSize;
        directResults[i] = FileIngestResult(
          fileIndex: i,
          relativePath: relPath,
          originalFileSize: payload.finalSize,
          artifacts: [payload],
        );
      } else if (entity is Directory) {
        final payload = createDirectoryPayload(
          path: relPath,
          entity: entity,
          tag: tag,
        );
        directResults[i] = FileIngestResult(
          fileIndex: i,
          relativePath: relPath,
          originalFileSize: 0,
          artifacts: [payload],
        );
      } else if (entity is File) {
        var fSize = 0;
        try {
          fSize = entity.lengthSync();
        } catch (_) {}
        totalScanBytes += fSize;
        jobs.add(
          FileIngestJob(
            fileIndex: i,
            filePath: entity.path,
            relativePath: relPath,
            cdnBaseUrl: cdnBaseUrl,
            version: version,
            recordTrace: recordTrace,
            fileSize: fSize,
            zstdLevel: zstdLevel,
            // Canonical archives are always re-deflated at L9, never at the
            // profile's libdeflate level: clients re-roll at this fixed level
            // to reproduce each archive's `finalHash`, and identical archives
            // keep the same hash across fast / balanced / ultra builds.
            deflateLevel: BuildInfoBlock.kCanonicalArchiveDeflateLevel,
            hostOs: tag.hostOs,
            hostArch: tag.hostArch,
            profileId: profileId,
            fastCdcConfig: fastCdcConfig,
            casDirPath: casDirPath,
          ),
        );
      }
    }

    return (
      jobs: jobs,
      directResults: directResults,
      totalScanBytes: totalScanBytes,
    );
  }

  /// Executes [jobs] across [pool], merges [directResults] in deterministic index
  /// order, and records worker trace events on [trace].
  static Future<List<FileIngestResult>> executeIngestJobs({
    required int totalItemCount,
    required List<FileIngestJob> jobs,
    required Map<int, FileIngestResult> directResults,
    required WorkerPool pool,
    required TraceRecorder trace,
    ProgressViewModel? vm,
    void Function(String step, dynamic details)? onStatus,
  }) async {
    final workerResults = jobs.isNotEmpty
        ? await trace.traceAsync(
            'parallel_file_ingestion',
            () => pool.processFilesParallel(
              jobs,
              progress: vm,
              onProgress: (res, done, total) {
                onStatus?.call('file_ingested', {
                  'file': res.relativePath,
                  'done': done,
                  'total': total,
                });
              },
            ),
            category: 'ci',
          )
        : const <FileIngestResult>[];

    final workerMap = {for (final r in workerResults) r.fileIndex: r};
    final orderedResults = <FileIngestResult>[];
    for (var i = 0; i < totalItemCount; i++) {
      final result = directResults[i] ?? workerMap[i];
      if (result != null) {
        orderedResults.add(result);
        _mergeTraceEvents(result.traceEvents, trace);
      }
    }
    return orderedResults;
  }

  static void _mergeTraceEvents(List<TraceEvent>? events, TraceRecorder trace) {
    if (events == null) return;
    for (final ev in events) {
      trace.addEvent(ev);
    }
  }

  /// Converts a [ProcessedArtifactPayload] into a [ManifestArtifact] via the
  /// canonical [ProcessedArtifactPayload.toManifestArtifact] factory.
  static ManifestArtifact toManifestArtifact(
    ProcessedArtifactPayload payload, {
    required int defaultZstdLevel,
  }) {
    final artifact = payload.toManifestArtifact();
    if (payload.route == RoutingType.blob &&
        payload.compressionAlgorithm == null &&
        artifact.blob != null) {
      return ManifestArtifact(
        path: artifact.path,
        routingType: artifact.routingType,
        finalSize: artifact.finalSize,
        finalHash: artifact.finalHash,
        mode: artifact.mode,
        component: artifact.component,
        subComponent: artifact.subComponent,
        hostOs: artifact.hostOs,
        hostArch: artifact.hostArch,
        targetAbi: artifact.targetAbi,
        buildMode: artifact.buildMode,
        isRequired: artifact.isRequired,
        isDebugSymbol: artifact.isDebugSymbol,
        blob: BlobMetadata(
          compressedSize: artifact.blob!.compressedSize,
          compressionAlgorithm: 'zstd-$defaultZstdLevel',
          blobHash: artifact.blob!.blobHash,
          blobUrl: artifact.blob!.blobUrl,
        ),
      );
    }
    return artifact;
  }

  /// Writes optional sidecar `.refs.zstd` or `.zstd` files when `refsDir` or `blobDir` is configured.
  static void writeOptionalSidecarFile({
    required Directory? baseDir,
    required String version,
    required String artifactPath,
    required String extensionSuffix,
    required Uint8List bytes,
  }) {
    if (baseDir == null) return;
    final relPath = '$artifactPath$extensionSuffix'.replaceAll('\x1F', '/');
    final outFile = File(p.join(baseDir.path, version, relPath));
    if (!outFile.parent.existsSync()) {
      outFile.parent.createSync(recursive: true);
    }
    outFile.writeAsBytesSync(bytes);
  }

  /// Stages an artifact's CAS chunks and pre-compressed streams for full manifest builds.
  static int stageBuildPayloadChunks({
    required ProcessedArtifactPayload payload,
    required String relativePath,
    required CasPool casPool,
    required Set<String> uniqueChunkHashes,
    required List<PackChunkQueueEntry> allChunksQueue,
    required String version,
    Directory? refsDir,
    Directory? blobDir,
    ProgressViewModel? vm,
  }) {
    var stagedChunks = 0;
    final refsChunks = payload.refsChunks;
    if (refsChunks != null && refsChunks.isNotEmpty) {
      _stageChunkBatch(
        chunks: refsChunks,
        isRefsChunk: true,
        relativePath: relativePath,
        casPool: casPool,
        uniqueChunkHashes: uniqueChunkHashes,
        allChunksQueue: allChunksQueue,
        vm: vm,
      );
      stagedChunks += refsChunks.length;
    }

    if (_stagePrecompressedStream(
      compressedData: payload.compressedRefs,
      hashHex: payload.refsHash,
      precomputedSize: payload.refsSize,
      stagedInCas: payload.refsStagedInCas,
      enqueueToPack: refsChunks == null || refsChunks.isEmpty,
      casPool: casPool,
      uniqueChunkHashes: uniqueChunkHashes,
      allChunksQueue: allChunksQueue,
      sidecarDir: refsDir,
      version: version,
      artifactPath: payload.path,
      extensionSuffix: '.refs.zstd',
    )) {
      stagedChunks++;
    }

    final payloadChunks = payload.chunks;
    if (payloadChunks != null && payloadChunks.isNotEmpty) {
      _stageChunkBatch(
        chunks: payloadChunks,
        isRefsChunk: false,
        relativePath: relativePath,
        casPool: casPool,
        uniqueChunkHashes: uniqueChunkHashes,
        allChunksQueue: allChunksQueue,
        vm: vm,
      );
      stagedChunks += payloadChunks.length;
    }

    if (_stagePrecompressedStream(
      compressedData: payload.compressedBlob,
      hashHex: payload.blobHash,
      precomputedSize: payload.compressedSize,
      stagedInCas: payload.blobStagedInCas,
      enqueueToPack: true,
      casPool: casPool,
      uniqueChunkHashes: uniqueChunkHashes,
      allChunksQueue: allChunksQueue,
      sidecarDir: blobDir,
      version: version,
      artifactPath: payload.path,
      extensionSuffix: '.zstd',
    )) {
      stagedChunks++;
    }

    return stagedChunks;
  }

  static bool _stagePrecompressedStream({
    required Uint8List? compressedData,
    required String? hashHex,
    required int? precomputedSize,
    required bool stagedInCas,
    required bool enqueueToPack,
    required CasPool casPool,
    required Set<String> uniqueChunkHashes,
    required List<PackChunkQueueEntry> allChunksQueue,
    required Directory? sidecarDir,
    required String version,
    required String artifactPath,
    required String extensionSuffix,
  }) {
    if (hashHex == null) return false;
    if (compressedData == null && !stagedInCas) return false;
    if (compressedData != null && !stagedInCas) {
      casPool.putByHash(hashHex, compressedData, cacheInMemory: false);
    }
    final cleanHash = CasPool.sanitizeHash(hashHex);
    if (enqueueToPack && uniqueChunkHashes.add(cleanHash)) {
      final Uint8List hashBlob;
      if (cleanHash.length == 32) {
        hashBlob = XXH128Digest.fromHex(cleanHash).toBytes();
      } else {
        final resolvedBytes =
            compressedData ??
            casPool.getByHash(cleanHash, cacheInMemory: false);
        if (resolvedBytes == null) {
          throw StateError(
            'Missing precompressed payload in CAS for $cleanHash ($artifactPath)',
          );
        }
        hashBlob = xxh3_128(resolvedBytes).toBytes();
      }
      allChunksQueue.add(
        PackChunkQueueEntry(
          hashBlob: hashBlob,
          hashHex: cleanHash,
          size: compressedData?.length ?? precomputedSize ?? 0,
          isPrecompressed: true,
          compressedData: compressedData,
        ),
      );
    }
    if (sidecarDir != null) {
      final sidecarBytes =
          compressedData ?? casPool.getByHash(cleanHash, cacheInMemory: false);
      if (sidecarBytes != null) {
        writeOptionalSidecarFile(
          baseDir: sidecarDir,
          version: version,
          artifactPath: artifactPath,
          extensionSuffix: extensionSuffix,
          bytes: sidecarBytes,
        );
      }
    }
    return enqueueToPack;
  }

  static void _stageChunkBatch({
    required List<ProcessedChunk> chunks,
    required bool isRefsChunk,
    required String relativePath,
    required CasPool casPool,
    required Set<String> uniqueChunkHashes,
    required List<PackChunkQueueEntry> allChunksQueue,
    ProgressViewModel? vm,
  }) {
    final label = isRefsChunk ? 'refs' : 'chunk';
    for (var ci = 0; ci < chunks.length; ci++) {
      final chunk = chunks[ci];
      if (!chunk.stagedInCas) {
        casPool.putByHash(chunk.hashHex, chunk.data, cacheInMemory: false);
      }
      final cleanHash = CasPool.sanitizeHash(chunk.hashHex);
      if (uniqueChunkHashes.add(cleanHash)) {
        allChunksQueue.add(
          PackChunkQueueEntry(
            hashBlob: chunk.hashBlob,
            hashHex: cleanHash,
            size: chunk.size,
            isRefsChunk: isRefsChunk,
          ),
        );
      }
      if ((ci & 511) == 0 && ci > 0 && vm != null && vm.isRenderDue) {
        vm.update(
          detail:
              'Staging CAS (${uniqueChunkHashes.length} unique chunks, $label ${ci + 1}/${chunks.length}) • $relativePath',
        );
      }
    }
  }

  /// Binds packfile byte offsets and lengths onto [artifacts], throwing [StateError]
  /// if any referenced chunk or stream is missing from [packOffsets].
  static List<ManifestArtifact> bindArtifactPackOffsets(
    List<ManifestArtifact> artifacts,
    Map<String, PackEntry> packOffsets,
  ) {
    return [
      for (final art in artifacts) _bindSingleArtifactOffsets(art, packOffsets),
    ];
  }

  static PackEntry _requirePackOffset(
    String hash,
    Map<String, PackEntry> packOffsets,
  ) {
    final clean = cleanHashPrefix(hash);
    final entry =
        packOffsets[clean] ??
        packOffsets[hash] ??
        packOffsets[clean.toLowerCase()] ??
        packOffsets[hash.toLowerCase()];
    if (entry == null) {
      throw StateError('Chunk $hash missing from new packfile TOC');
    }
    return entry;
  }

  static List<ManifestChunk> _bindChunkListOffsets(
    List<ManifestChunk> chunks,
    Map<String, PackEntry> packOffsets,
  ) {
    return [
      for (final c in chunks)
        () {
          final entry = _requirePackOffset(c.hash, packOffsets);
          return ManifestChunk(
            hash: c.hash,
            size: c.size,
            packOffset: entry.offset,
            packLength: entry.length,
          );
        }(),
    ];
  }

  static NormalizationMetadata _bindNormalizationOffsets(
    NormalizationMetadata norm,
    Map<String, PackEntry> packOffsets,
  ) {
    final hasRefsChunks =
        norm.refsChunks != null && norm.refsChunks!.isNotEmpty;
    final updatedRefsChunks = hasRefsChunks
        ? _bindChunkListOffsets(norm.refsChunks!, packOffsets)
        : null;
    final cleanRefs = cleanHashPrefix(norm.refsHash);
    final refsEntry = (!hasRefsChunks && norm.refsHash.isNotEmpty)
        ? _requirePackOffset(norm.refsHash, packOffsets)
        : (norm.refsHash.isNotEmpty
              ? (packOffsets[cleanRefs] ?? packOffsets[norm.refsHash])
              : null);
    return NormalizationMetadata(
      engine: norm.engine,
      skeletonSize: norm.skeletonSize,
      skeletonHash: norm.skeletonHash,
      refsSize: norm.refsSize,
      refsHash: norm.refsHash,
      refsUrl: norm.refsUrl,
      refsPackOffset: refsEntry?.offset ?? norm.refsPackOffset,
      refsPackLength: refsEntry?.length ?? norm.refsPackLength,
      refsChunks: updatedRefsChunks ?? norm.refsChunks,
    );
  }

  static ManifestArtifact _bindSingleArtifactOffsets(
    ManifestArtifact art,
    Map<String, PackEntry> packOffsets,
  ) {
    final updatedChunks = art.chunks != null
        ? _bindChunkListOffsets(art.chunks!, packOffsets)
        : null;
    final updatedNorm = art.normalization != null
        ? _bindNormalizationOffsets(art.normalization!, packOffsets)
        : null;
    var updatedBlob = art.blob;
    if (updatedBlob != null &&
        updatedBlob.blobHash.isNotEmpty &&
        art.routingType == 'blob') {
      final blobEntry = _requirePackOffset(updatedBlob.blobHash, packOffsets);
      updatedBlob = BlobMetadata(
        compressedSize: updatedBlob.compressedSize,
        compressionAlgorithm: updatedBlob.compressionAlgorithm,
        blobHash: updatedBlob.blobHash,
        blobUrl: updatedBlob.blobUrl,
        blobPackOffset: blobEntry.offset,
        blobPackLength: blobEntry.length,
      );
    }
    return ManifestArtifact(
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
      normalization: updatedNorm,
      chunks: updatedChunks,
      blob: updatedBlob,
      sourcePackageIndex: art.sourcePackageIndex,
    );
  }

  /// Atomically writes [bytes] to [targetFile] via a sibling `.tmp_<pid>_<micros>` file.
  static void writeBytesAtomically(File targetFile, Uint8List bytes) =>
      _writeAtomically(targetFile, (tmp) => tmp.writeAsBytesSync(bytes));

  /// Atomically writes [content] to [targetFile] via a sibling `.tmp_<pid>_<micros>` file.
  static void writeStringAtomically(File targetFile, String content) =>
      _writeAtomically(targetFile, (tmp) => tmp.writeAsStringSync(content));

  static void _writeAtomically(
    File targetFile,
    void Function(File tempFile) writer,
  ) {
    if (!targetFile.parent.existsSync()) {
      targetFile.parent.createSync(recursive: true);
    }
    final tempFile = File(
      '${targetFile.path}.tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}',
    );
    writer(tempFile);
    ArchiveUtil.atomicRenameWithTombstone(tempFile, targetFile);
  }

  /// Resolves canonical `.fb` and `.fb.zst` output paths for [requestedPath].
  static ({String fbPath, String fbZstPath}) resolveManifestPaths(
    String requestedPath,
  ) {
    if (requestedPath.endsWith('.fb.zst')) {
      final base = requestedPath.substring(0, requestedPath.length - 7);
      return (fbPath: '$base.fb', fbZstPath: requestedPath);
    }
    if (requestedPath.endsWith('.zst')) {
      return (
        fbPath: '${p.withoutExtension(requestedPath)}.fb',
        fbZstPath: requestedPath,
      );
    }
    if (requestedPath.endsWith('.fb')) {
      return (fbPath: requestedPath, fbZstPath: '$requestedPath.zst');
    }
    if (requestedPath.endsWith('.db') || requestedPath.endsWith('.sqlite')) {
      final noExt = p.withoutExtension(requestedPath);
      return (fbPath: '$noExt.fb', fbZstPath: '$noExt.fb.zst');
    }
    return (fbPath: '$requestedPath.fb', fbZstPath: '$requestedPath.fb.zst');
  }

  /// Minimum zstd level for `.fb.zst` manifests.
  ///
  /// Every client downloads the manifest, so it is compressed at L19 or above
  /// even for `fast` / `balanced` chunk profiles, which saves 15-19% on
  /// production manifests.
  static const int kMinManifestZstdLevel = 19;

  /// Serializes and atomically commits [manifest] to disk (.fb, .fb.zst, and/or .json).
  ///
  /// The `.fb.zst` is compressed at `max(zstdLevel, kMinManifestZstdLevel)`.
  static ({String fbPath, String fbZstPath, String manifestSha256Hex})
  writeManifestAtomically({
    required ReleaseManifest manifest,
    required String requestedPath,
    required int zstdLevel,
    bool emitAlwaysFbSiblings = true,
    bool sharded = true,
    ProjectProfile? profile,
    ProgressViewModel? vm,
  }) {
    final paths = resolveManifestPaths(requestedPath);
    if (!emitAlwaysFbSiblings && requestedPath.endsWith('.json')) {
      writeStringAtomically(File(requestedPath), manifest.toPrettyJson());
      final jsonBytes = utf8.encode(manifest.toPrettyJson());
      return (
        fbPath: paths.fbPath,
        fbZstPath: paths.fbZstPath,
        manifestSha256Hex: sha256.convert(jsonBytes).toString(),
      );
    }

    vm?.update(
      detail:
          'Serializing FlatBuffer manifest (${manifest.artifacts.length} artifacts)...',
    );
    final fbBytes = ManifestFlatBuffer.serialize(manifest);
    writeBytesAtomically(File(paths.fbPath), fbBytes);

    vm?.update(
      detail:
          'Compressing manifest (${(fbBytes.length / (1024 * 1024)).toStringAsFixed(1)} MB) -> ${p.basename(paths.fbZstPath)}...',
    );
    final compressedFb = sharded
        ? ShardedManifestCodec.encode(
            manifest,
            compressionLevel: math.max(zstdLevel, kMinManifestZstdLevel),
            profile: profile,
          )
        : TriPathDispatcher.compressZstd(
            fbBytes,
            level: math.max(zstdLevel, kMinManifestZstdLevel),
          );
    final sha256Hex = sha256.convert(compressedFb).toString();
    writeBytesAtomically(File(paths.fbZstPath), compressedFb);

    if (requestedPath != paths.fbZstPath && requestedPath != paths.fbPath) {
      if (requestedPath.endsWith('.json')) {
        writeStringAtomically(File(requestedPath), manifest.toPrettyJson());
      } else {
        writeBytesAtomically(File(requestedPath), compressedFb);
      }
    }

    return (
      fbPath: paths.fbPath,
      fbZstPath: paths.fbZstPath,
      manifestSha256Hex: sha256Hex,
    );
  }

  /// Creates alias symlinks for manifest and packfile outputs across all [aliases].
  static void writeVersionAliases({
    required Iterable<String> aliases,
    required String primaryVersion,
    required String requestedPath,
    required String fbPath,
    required String fbZstPath,
    required String? packPath,
    required void Function(String linkPath, String target) createSymlink,
  }) {
    for (final alias in aliases) {
      if (alias.isEmpty || alias == primaryVersion) continue;
      _writeSingleVersionAlias(
        alias: alias,
        requestedPath: requestedPath,
        fbPath: fbPath,
        fbZstPath: fbZstPath,
        packPath: packPath,
        createSymlink: createSymlink,
      );
    }
  }

  static void _writeSingleVersionAlias({
    required String alias,
    required String requestedPath,
    required String fbPath,
    required String fbZstPath,
    required String? packPath,
    required void Function(String linkPath, String target) createSymlink,
  }) {
    final manifestDir = p.dirname(requestedPath);
    if (File(fbZstPath).existsSync()) {
      createSymlink(
        p.join(p.dirname(fbZstPath), 'manifest_$alias.fb.zst'),
        p.basename(fbZstPath),
      );
    }
    if (File(fbPath).existsSync()) {
      createSymlink(
        p.join(p.dirname(fbPath), 'manifest_$alias.fb'),
        p.basename(fbPath),
      );
    }
    if (requestedPath.endsWith('.json')) {
      createSymlink(
        p.join(manifestDir, 'manifest_$alias.json'),
        p.basename(requestedPath),
      );
    } else if (requestedPath.endsWith('.db')) {
      createSymlink(
        p.join(manifestDir, 'manifest_$alias.db'),
        p.basename(requestedPath),
      );
    }
    if (packPath != null &&
        packPath.isNotEmpty &&
        File(packPath).existsSync()) {
      createSymlink(
        p.join(p.dirname(packPath), '$alias.pack'),
        p.basename(packPath),
      );
    }
  }

  /// Formats a human-readable summary string for manifest build and update operations.
  static String printManifestSummary({
    required String label,
    required String version,
    required int totalFiles,
    required int totalUncompressedBytes,
    required int totalChunks,
    required String chunkDetail,
    required String? packPath,
    required int packBytes,
    required Duration duration,
    String? extraCounts,
  }) {
    final sizeMb = (totalUncompressedBytes / (1024 * 1024)).toStringAsFixed(2);
    final packStr = packPath != null
        ? '${(packBytes / (1024 * 1024)).toStringAsFixed(2)} MB'
        : 'none';
    final extra = extraCounts != null ? ', $extraCounts' : '';
    return '$label(version: $version, files: $totalFiles, '
        'size: $sizeMb MB, chunks: $totalChunks ($chunkDetail), '
        'pack: $packStr$extra, time: ${duration.inMilliseconds} ms)';
  }
}
