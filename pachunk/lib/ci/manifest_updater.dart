import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;

import '../cas_storage.dart';
import '../common/archive_util.dart';
import '../common/ingest_worker_pool.dart';
import '../common/manifest_converter.dart';
import '../common/packfile.dart';
import '../common/progress_view_model.dart';
import '../common/project_profile.dart';
import '../common/schema.dart';
import '../common/tracing.dart';
import '../common/worker_pool.dart';
import '../manifest_model.dart';
import '../tri_path_dispatcher.dart';
import '../xxh3_128.dart';
import 'ci_manifest_builder.dart';
import 'flutter_precacher.dart';
import 'manifest_pipeline_core.dart';

/// Specification for a directory to be incrementally added to a release manifest.
class DirectoryAddition {
  final Directory directory;
  final String? targetPrefix;

  const DirectoryAddition(this.directory, {this.targetPrefix});

  @override
  String toString() =>
      'DirectoryAddition(${directory.path}, prefix: ${targetPrefix ?? "(none)"})';
}

/// Result summary of an incremental manifest and packfile update.
class ManifestUpdateResult {
  final String version;
  final String manifestPath;
  final String packPath;
  final int packBytes;
  final int totalFiles;
  final int totalUncompressedBytes;
  final int addedFiles;
  final int removedFiles;
  final int retainedFiles;
  final int newChunks;
  final int reusedChunks;
  final int totalChunks;
  final ReleaseManifest manifest;
  final Duration duration;

  const ManifestUpdateResult({
    required this.version,
    required this.manifestPath,
    required this.packPath,
    required this.packBytes,
    required this.totalFiles,
    required this.totalUncompressedBytes,
    required this.addedFiles,
    required this.removedFiles,
    required this.retainedFiles,
    required this.newChunks,
    required this.reusedChunks,
    required this.totalChunks,
    required this.manifest,
    required this.duration,
  });

  @override
  String toString() {
    return ManifestPipelineCore.printManifestSummary(
      label: 'ManifestUpdateResult',
      version: version,
      totalFiles: totalFiles,
      totalUncompressedBytes: totalUncompressedBytes,
      totalChunks: totalChunks,
      chunkDetail: '+$newChunks new, $reusedChunks reused',
      packPath: packPath,
      packBytes: packBytes,
      duration: duration,
      extraCounts: 'files_delta: +$addedFiles, -$removedFiles, =$retainedFiles',
    );
  }
}

/// Incrementally updates an existing release manifest and packfile by adding new files/folders,
/// removing obsolete paths/prefixes, deduplicating chunks in O(1), reusing the trained Zstandard
/// dictionary without retraining, and streaming existing compressed chunks without recompression.
class ManifestUpdater {
  final WorkerPool? workerPool;
  final int? concurrency;
  final CasPool? casPool;
  final TraceRecorder? tracer;
  final ProgressViewModel? progress;
  final ProjectProfile? profile;
  final PathFilter? pathFilter;

  ManifestUpdater({
    this.workerPool,
    this.concurrency,
    this.casPool,
    this.tracer,
    this.progress,
    this.profile,
    this.pathFilter,
  });

  /// Discovers all files, symlinks, and empty directories in [sourceDir] recursively.
  static List<({FileSystemEntity entity, String relativePath})> scanAdditionDir(
    Directory sourceDir, {
    String? targetPrefix,
    ProjectProfile? profile,
    PathFilter? filter,
  }) {
    if (!sourceDir.existsSync()) {
      throw FileSystemException('Addition directory not found', sourceDir.path);
    }

    final allEntities = sourceDir.listSync(recursive: true, followLinks: false);
    final normPrefix = _normalizeTargetPrefix(targetPrefix);
    final hooks = (profile ?? ProjectProfile.pachunk).ingestHooks;
    final results = <({FileSystemEntity entity, String relativePath})>[];
    final parentDirsWithChildren = <String>{};

    _collectAdditionFilesAndLinks(
      allEntities: allEntities,
      rootPath: sourceDir.path,
      normPrefix: normPrefix,
      hooks: hooks,
      filter: filter,
      results: results,
      parentDirsWithChildren: parentDirsWithChildren,
    );

    _collectAdditionEmptyDirs(
      allEntities: allEntities,
      rootPath: sourceDir.path,
      normPrefix: normPrefix,
      hooks: hooks,
      filter: filter,
      results: results,
      parentDirsWithChildren: parentDirsWithChildren,
    );

    results.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    return results;
  }

  static String? _normalizeTargetPrefix(String? targetPrefix) {
    if (targetPrefix == null || targetPrefix.trim().isEmpty) return null;
    final normalized = p.posix
        .normalize(targetPrefix.replaceAll('\\', '/'))
        .replaceFirst(RegExp(r'^/+'), '')
        .replaceFirst(RegExp(r'/+$'), '');
    return normalized.isEmpty || normalized == '.' ? null : normalized;
  }

  static bool _isAdditionPathAllowed({
    required String rawRel,
    required String effectiveRel,
    required bool isDirectory,
    required IngestHooks hooks,
    required PathFilter? filter,
  }) {
    if (rawRel == '.dart_tool' || rawRel.startsWith('.dart_tool/')) {
      return false;
    }
    return hooks.isPathAllowed(
          rawRel,
          trim: false,
          stripCache: false,
          isDirectory: isDirectory,
          filter: filter,
        ) &&
        hooks.isPathAllowed(
          effectiveRel,
          trim: false,
          stripCache: false,
          isDirectory: isDirectory,
          filter: filter,
        );
  }

  static void _collectAdditionFilesAndLinks({
    required List<FileSystemEntity> allEntities,
    required String rootPath,
    required String? normPrefix,
    required IngestHooks hooks,
    required PathFilter? filter,
    required List<({FileSystemEntity entity, String relativePath})> results,
    required Set<String> parentDirsWithChildren,
  }) {
    for (final entity in allEntities) {
      if (entity is! File && entity is! Link) continue;
      final rawRel = ManifestPipelineCore.toPosixRelativePath(
        entity.path,
        rootPath,
      );
      if (rawRel.isEmpty) continue;
      final effectiveRel = normPrefix != null ? '$normPrefix/$rawRel' : rawRel;
      if (!_isAdditionPathAllowed(
        rawRel: rawRel,
        effectiveRel: effectiveRel,
        isDirectory: false,
        hooks: hooks,
        filter: filter,
      )) {
        continue;
      }
      results.add((entity: entity, relativePath: effectiveRel));
      ManifestPipelineCore.recordParentDirectories(
        effectiveRel,
        parentDirsWithChildren,
      );
    }
  }

  static void _collectAdditionEmptyDirs({
    required List<FileSystemEntity> allEntities,
    required String rootPath,
    required String? normPrefix,
    required IngestHooks hooks,
    required PathFilter? filter,
    required List<({FileSystemEntity entity, String relativePath})> results,
    required Set<String> parentDirsWithChildren,
  }) {
    for (final entity in allEntities) {
      if (entity is! Directory) continue;
      final rawRel = ManifestPipelineCore.toPosixRelativePath(
        entity.path,
        rootPath,
      );
      if (rawRel.isEmpty) continue;
      final effectiveRel = normPrefix != null ? '$normPrefix/$rawRel' : rawRel;
      if (parentDirsWithChildren.contains(effectiveRel) ||
          !_isAdditionPathAllowed(
            rawRel: rawRel,
            effectiveRel: effectiveRel,
            isDirectory: true,
            hooks: hooks,
            filter: filter,
          )) {
        continue;
      }
      if (entity.listSync(followLinks: false).isEmpty) {
        results.add((entity: entity, relativePath: effectiveRel));
      }
    }
  }

  /// Incrementally updates the release manifest and packfile.
  ///
  /// Added files are chunked with the existing release's FastCDC parameters
  /// (read from its info block) unless [fastCdcConfig] explicitly overrides
  /// them, so the updated release stays self-consistent.
  Future<ManifestUpdateResult> update({
    required File manifestFile,
    required File packFile,
    List<DirectoryAddition> addDirectories = const [],
    List<File> addFiles = const [],
    List<String> removePrefixes = const [],
    bool compact = false,
    String? outputManifestPath,
    String? outputPackPath,
    String? version,
    String? packUrl,
    CompressionLevel compression = CompressionLevel.fast,
    List<String>? aliases,
    bool createEngineAlias = true,
    Directory? sourceDir,
    String? engineContentSha,
    ProjectProfile? profile,
    PathFilter? filter,
    FastCdcConfig? fastCdcConfig,
    ProgressViewModel? progress,
    void Function(String step, dynamic details)? onStatus,
  }) async {
    final effectiveCompression = compression;
    final effectiveProfile = profile ?? this.profile ?? ProjectProfile.flutter;
    final effectiveFilter = filter ?? pathFilter;
    final sw = clock.stopwatch()..start();
    final trace = tracer ?? TraceRecorder.instance;
    final vm = progress ?? this.progress;

    trace.begin(
      'manifest_update',
      category: 'ci',
      args: {
        'manifest': manifestFile.path,
        'pack': packFile.path,
        'compact': compact,
        'addDirs': addDirectories.length,
        'removePrefixes': removePrefixes.length,
        'profile': effectiveProfile.id,
      },
    );

    _validateInputFiles(
      manifestFile: manifestFile,
      packFile: packFile,
      vm: vm,
      onStatus: onStatus,
    );

    final existingManifest = ManifestConverter.load(manifestFile.path);
    final targetVersion = version ?? existingManifest.releaseId;
    final oldHeader = PackfileReader.readHeaderFromFileSync(packFile);
    final existingInfoBlock = resolveExistingInfoBlock(
      existingManifest: existingManifest,
      oldHeader: oldHeader,
    );
    final existingFastCdc = FastCdcConfig.fromInfoBlock(
      existingInfoBlock,
      fallback: effectiveProfile.defaultFastCdcConfig ?? FastCdcConfig.t0,
    );
    final resolvedFastCdc = fastCdcConfig ?? existingFastCdc;
    final fastCdcError = resolvedFastCdc.validationError;
    if (fastCdcError != null) {
      throw ArgumentError.value(resolvedFastCdc, 'fastCdcConfig', fastCdcError);
    }
    if (resolvedFastCdc != existingFastCdc) {
      final msg =
          '⚠️ Overriding release FastCDC parameters ($existingFastCdc) with '
          '$resolvedFastCdc: only added files use the new parameters.';
      vm?.log(msg);
      onStatus?.call('fastcdc_override', msg);
    }
    final oldRaf = packFile.openSync(mode: FileMode.read);
    final pool = workerPool ?? WorkerPool(concurrency: concurrency);

    try {
      final dictInfo = _extractExistingDictionary(
        existingManifest: existingManifest,
        oldHeader: oldHeader,
        oldRaf: oldRaf,
      );

      final allIngestResults = await _scanAndIngestAdditions(
        addDirectories: addDirectories,
        addFiles: addFiles,
        targetVersion: targetVersion,
        effectiveCompression: effectiveCompression,
        effectiveProfile: effectiveProfile,
        effectiveFilter: effectiveFilter,
        fastCdcConfig: resolvedFastCdc,
        pool: pool,
        trace: trace,
        vm: vm,
        onStatus: onStatus,
      );

      final staged = _deduplicateAndStageNewArtifacts(
        allIngestResults: allIngestResults,
        oldHeader: oldHeader,
        zdict: dictInfo.zdict,
        zstdLevel: effectiveCompression.zstdLevel,
        vm: vm,
      );

      final newCompressedMap = await _compressNetNewChunks(
        newChunksToCompress: staged.newChunksToCompress,
        pool: pool,
        trace: trace,
        vm: vm,
      );

      final mergedArtifacts = _mergeManifestArtifacts(
        existingArtifacts: existingManifest.artifacts,
        newManifestArtifacts: staged.newManifestArtifacts,
        removePrefixes: removePrefixes,
      );

      final mergedInfoBlock = buildMergedInfoBlock(
        existingManifest: existingManifest,
        oldHeader: oldHeader,
        effectiveCompression: effectiveCompression,
        zdict: dictInfo.zdict,
        fastCdcConfig: resolvedFastCdc,
        projectProfile: effectiveProfile.id,
        gitRevision:
            existingManifest.engineRevision != null &&
                existingManifest.engineRevision!.isNotEmpty
            ? existingManifest.engineRevision
            : null,
      );

      final targetPackPath = outputPackPath ?? packFile.path;
      final packWriter = _spliceAndWritePackfile(
        oldHeader: oldHeader,
        oldRaf: oldRaf,
        finalArtifactsList: mergedArtifacts.finalArtifactsList,
        newChunksToCompress: staged.newChunksToCompress,
        newCompressedMap: newCompressedMap,
        preCompressedChunks: staged.preCompressedChunks,
        zdict: dictInfo.zdict,
        dictBlob: dictInfo.dictBlob,
        dictHex: dictInfo.dictHex,
        mergedInfoBlock: mergedInfoBlock,
        compact: compact,
        targetPackPath: targetPackPath,
        vm: vm,
      );

      return _finalizeUpdatedManifest(
        existingManifest: existingManifest,
        targetVersion: targetVersion,
        targetManifestPath: outputManifestPath ?? manifestFile.path,
        targetPackPath: targetPackPath,
        outputPackPath: outputPackPath,
        packUrl: packUrl,
        effectiveCompression: effectiveCompression,
        packWriter: packWriter,
        finalArtifactsList: mergedArtifacts.finalArtifactsList,
        addedFilesCount: staged.newManifestArtifacts.length,
        removedFilesCount: mergedArtifacts.removedFilesCount,
        retainedFilesCount: mergedArtifacts.retainedFilesCount,
        newChunksCount: staged.newChunksCount,
        reusedChunksCount: staged.reusedChunksCount,
        zdict: dictInfo.zdict,
        dictHex: dictInfo.dictHex,
        mergedInfoBlock: mergedInfoBlock,
        aliases: aliases,
        createEngineAlias: createEngineAlias,
        sourceDir: sourceDir,
        addDirectories: addDirectories,
        engineContentSha: engineContentSha,
        sw: sw,
        trace: trace,
        vm: vm,
      );
    } finally {
      try {
        oldRaf.closeSync();
      } catch (_) {}
    }
  }

  void _validateInputFiles({
    required File manifestFile,
    required File packFile,
    required ProgressViewModel? vm,
    required void Function(String step, dynamic details)? onStatus,
  }) {
    vm?.startPhase(
      'Loading Existing Manifest & Packfile',
      isIndeterminate: true,
      detail: manifestFile.path,
    );
    onStatus?.call('load_start', manifestFile.path);

    if (!manifestFile.existsSync()) {
      throw FileSystemException('Manifest file not found', manifestFile.path);
    }
    if (!packFile.existsSync()) {
      throw FileSystemException('Packfile not found', packFile.path);
    }
  }

  ({Uint8List zdict, Uint8List dictBlob, String? dictHex})
  _extractExistingDictionary({
    required ReleaseManifest existingManifest,
    required PackfileHeader oldHeader,
    required RandomAccessFile oldRaf,
  }) {
    final dictHash = existingManifest.dictHash;
    if (dictHash != null && dictHash.isNotEmpty) {
      final dictEntry = oldHeader.getEntry(dictHash);
      if (dictEntry != null) {
        return (
          zdict: PackfileReader.readChunkFromRafSync(oldRaf, dictEntry),
          dictBlob: dictEntry.hashBlob,
          dictHex: dictEntry.hashHex,
        );
      }
    } else if (oldHeader.entries.isNotEmpty) {
      final firstEntry = oldHeader.entries.first;
      if (existingManifest.dictOffset == firstEntry.offset) {
        return (
          zdict: PackfileReader.readChunkFromRafSync(oldRaf, firstEntry),
          dictBlob: firstEntry.hashBlob,
          dictHex: firstEntry.hashHex,
        );
      }
    }
    return (zdict: Uint8List(0), dictBlob: Uint8List(0), dictHex: null);
  }

  Future<List<FileIngestResult>> _scanAndIngestAdditions({
    required List<DirectoryAddition> addDirectories,
    required List<File> addFiles,
    required String targetVersion,
    required CompressionLevel effectiveCompression,
    required ProjectProfile effectiveProfile,
    required PathFilter? effectiveFilter,
    required FastCdcConfig fastCdcConfig,
    required WorkerPool pool,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
    required void Function(String step, dynamic details)? onStatus,
  }) async {
    vm?.startPhase(
      'Scanning Incremental Additions',
      isIndeterminate: true,
      detail: '${addDirectories.length} directories, ${addFiles.length} files',
    );
    onStatus?.call('scan_additions_start', addDirectories.length);

    final allAdditions = <({FileSystemEntity entity, String relativePath})>[];
    for (final dirAdd in addDirectories) {
      allAdditions.addAll(
        scanAdditionDir(
          dirAdd.directory,
          targetPrefix: dirAdd.targetPrefix,
          profile: effectiveProfile,
          filter: effectiveFilter,
        ),
      );
    }
    for (final file in addFiles) {
      if (!file.existsSync()) continue;
      final normalized = p.posix.normalize(file.path.replaceAll('\\', '/'));
      final relPath =
          (p.posix.isAbsolute(normalized) ||
              normalized == '..' ||
              normalized.startsWith('../'))
          ? p.posix.basename(normalized)
          : normalized.replaceFirst(RegExp(r'^/+'), '');
      if (relPath.isEmpty || relPath == '.') continue;
      if (effectiveFilter == null || effectiveFilter.isAllowed(relPath)) {
        allAdditions.add((entity: file, relativePath: relPath));
      }
    }
    allAdditions.sort((a, b) => a.relativePath.compareTo(b.relativePath));

    final items = [
      for (final a in allAdditions)
        IngestFileItem(
          entity: a.entity,
          sourceRelPath: a.relativePath,
          manifestRelPath: a.relativePath,
        ),
    ];
    final prepared = ManifestPipelineCore.prepareIngestJobs(
      items: items,
      classifier: effectiveProfile.classifier,
      cdnBaseUrl: 'https://cdn.flutter.dev',
      version: targetVersion,
      recordTrace: tracer != null,
      zstdLevel: effectiveCompression.zstdLevel,
      profileId: effectiveProfile.sourcePath ?? effectiveProfile.id,
      fastCdcConfig: fastCdcConfig,
      casDirPath: casPool?.storageDir.path,
    );

    if (prepared.jobs.isNotEmpty) {
      vm?.startPhase(
        'Ingesting Incremental Files',
        totalItems: items.length,
        totalBytes: prepared.totalScanBytes,
        detail:
            '${prepared.jobs.length} files across ${pool.concurrency} worker isolates',
      );
      if (prepared.directResults.isNotEmpty) {
        var directBytes = 0;
        for (final r in prepared.directResults.values) {
          directBytes += r.originalFileSize;
        }
        vm?.incrementItems(prepared.directResults.length, directBytes);
      }
    }

    return ManifestPipelineCore.executeIngestJobs(
      totalItemCount: items.length,
      jobs: prepared.jobs,
      directResults: prepared.directResults,
      pool: pool,
      trace: trace,
      vm: vm,
      onStatus: onStatus,
    );
  }

  ({
    List<ManifestArtifact> newManifestArtifacts,
    List<ChunkCompressJob> newChunksToCompress,
    List<({Uint8List hashBlob, Uint8List compressedData})> preCompressedChunks,
    int newChunksCount,
    int reusedChunksCount,
  })
  _deduplicateAndStageNewArtifacts({
    required List<FileIngestResult> allIngestResults,
    required PackfileHeader oldHeader,
    required Uint8List zdict,
    required int zstdLevel,
    required ProgressViewModel? vm,
  }) {
    final newManifestArtifacts = <ManifestArtifact>[];
    final newChunksToCompress = <ChunkCompressJob>[];
    final seenNewChunkHashes = <String>{};
    final seenReusedChunkHashes = <String>{};
    final preCompressedChunks =
        <({Uint8List hashBlob, Uint8List compressedData})>[];
    var counts = (newCount: 0, reusedCount: 0);

    for (final res in allIngestResults) {
      for (final artifactPayload in res.artifacts) {
        counts = _stageUpdateArtifactPayload(
          payload: artifactPayload,
          oldHeader: oldHeader,
          zdict: zdict,
          zstdLevel: zstdLevel,
          seenNewChunkHashes: seenNewChunkHashes,
          seenReusedChunkHashes: seenReusedChunkHashes,
          newChunksToCompress: newChunksToCompress,
          preCompressedChunks: preCompressedChunks,
          counts: counts,
        );
        newManifestArtifacts.add(
          ManifestPipelineCore.toManifestArtifact(
            artifactPayload,
            defaultZstdLevel: zstdLevel,
          ),
        );
      }
      if (vm != null && vm.isRenderDue) {
        vm.update(
          detail:
              'Deduplicating chunks (+${counts.newCount} new, ${counts.reusedCount} reused) • ${res.relativePath}',
        );
      }
    }

    return (
      newManifestArtifacts: newManifestArtifacts,
      newChunksToCompress: newChunksToCompress,
      preCompressedChunks: preCompressedChunks,
      newChunksCount: counts.newCount,
      reusedChunksCount: counts.reusedCount,
    );
  }

  ({int newCount, int reusedCount}) _stageUpdateArtifactPayload({
    required ProcessedArtifactPayload payload,
    required PackfileHeader oldHeader,
    required Uint8List zdict,
    required int zstdLevel,
    required Set<String> seenNewChunkHashes,
    required Set<String> seenReusedChunkHashes,
    required List<ChunkCompressJob> newChunksToCompress,
    required List<({Uint8List hashBlob, Uint8List compressedData})>
    preCompressedChunks,
    required ({int newCount, int reusedCount}) counts,
  }) {
    var updatedCounts = counts;
    final refsChunks = payload.refsChunks;
    if (refsChunks != null && refsChunks.isNotEmpty) {
      // [HIGH-5] Always stage refsChunks with `isRefsChunk: true` (`dict: null`),
      // never compressing Zucchini ZREFS\x02 streams with `zdict`.
      updatedCounts = _stageUpdateChunkList(
        chunks: refsChunks,
        isRefsChunk: true,
        oldHeader: oldHeader,
        zdict: zdict,
        zstdLevel: zstdLevel,
        seenNewChunkHashes: seenNewChunkHashes,
        seenReusedChunkHashes: seenReusedChunkHashes,
        newChunksToCompress: newChunksToCompress,
        counts: updatedCounts,
      );
    } else if ((payload.compressedRefs != null || payload.refsStagedInCas) &&
        payload.refsHash != null) {
      updatedCounts = _stageUpdatePrecompressed(
        compressedData: payload.compressedRefs,
        stagedInCas: payload.refsStagedInCas,
        hashHex: payload.refsHash!,
        oldHeader: oldHeader,
        seenNewChunkHashes: seenNewChunkHashes,
        seenReusedChunkHashes: seenReusedChunkHashes,
        preCompressedChunks: preCompressedChunks,
        counts: updatedCounts,
      );
    }

    if (payload.chunks != null && payload.chunks!.isNotEmpty) {
      updatedCounts = _stageUpdateChunkList(
        chunks: payload.chunks!,
        isRefsChunk: false,
        oldHeader: oldHeader,
        zdict: zdict,
        zstdLevel: zstdLevel,
        seenNewChunkHashes: seenNewChunkHashes,
        seenReusedChunkHashes: seenReusedChunkHashes,
        newChunksToCompress: newChunksToCompress,
        counts: updatedCounts,
      );
    }

    if ((payload.compressedBlob != null || payload.blobStagedInCas) &&
        payload.blobHash != null) {
      updatedCounts = _stageUpdatePrecompressed(
        compressedData: payload.compressedBlob,
        stagedInCas: payload.blobStagedInCas,
        hashHex: payload.blobHash!,
        oldHeader: oldHeader,
        seenNewChunkHashes: seenNewChunkHashes,
        seenReusedChunkHashes: seenReusedChunkHashes,
        preCompressedChunks: preCompressedChunks,
        counts: updatedCounts,
      );
    }
    return updatedCounts;
  }

  ({int newCount, int reusedCount}) _stageUpdateChunkList({
    required List<ProcessedChunk> chunks,
    required bool isRefsChunk,
    required PackfileHeader oldHeader,
    required Uint8List zdict,
    required int zstdLevel,
    required Set<String> seenNewChunkHashes,
    required Set<String> seenReusedChunkHashes,
    required List<ChunkCompressJob> newChunksToCompress,
    required ({int newCount, int reusedCount}) counts,
  }) {
    var newCount = counts.newCount;
    var reusedCount = counts.reusedCount;
    for (final chunk in chunks) {
      if (!chunk.stagedInCas) {
        casPool?.putByHash(chunk.hashHex, chunk.data, cacheInMemory: false);
      }
      final clean = CasPool.sanitizeHash(chunk.hashHex);
      if (oldHeader.containsHash(clean)) {
        if (seenReusedChunkHashes.add(clean)) {
          reusedCount++;
        }
      } else if (seenNewChunkHashes.add(clean)) {
        newCount++;
        final casFilePath = (chunk.stagedInCas && casPool != null)
            ? casPool!.getEntryFile(chunk.hashHex).path
            : null;
        newChunksToCompress.add(
          ChunkCompressJob(
            hashBlob: chunk.hashBlob,
            rawData: chunk.data,
            casFilePath: casFilePath,
            rawSize: chunk.size,
            dict: (!isRefsChunk && zdict.isNotEmpty) ? zdict : null,
            level: zstdLevel,
          ),
        );
      }
    }
    return (newCount: newCount, reusedCount: reusedCount);
  }

  ({int newCount, int reusedCount}) _stageUpdatePrecompressed({
    required Uint8List? compressedData,
    required bool stagedInCas,
    required String hashHex,
    required PackfileHeader oldHeader,
    required Set<String> seenNewChunkHashes,
    required Set<String> seenReusedChunkHashes,
    required List<({Uint8List hashBlob, Uint8List compressedData})>
    preCompressedChunks,
    required ({int newCount, int reusedCount}) counts,
  }) {
    if (compressedData != null && !stagedInCas) {
      casPool?.putByHash(hashHex, compressedData, cacheInMemory: false);
    }
    final clean = CasPool.sanitizeHash(hashHex);
    if (oldHeader.containsHash(clean)) {
      final added = seenReusedChunkHashes.add(clean) ? 1 : 0;
      return (
        newCount: counts.newCount,
        reusedCount: counts.reusedCount + added,
      );
    }
    if (seenNewChunkHashes.add(clean)) {
      final resolvedBytes =
          compressedData ?? casPool?.getByHash(clean, cacheInMemory: false);
      if (resolvedBytes == null) {
        throw StateError(
          'Missing pre-compressed data in CAS storage for $hashHex',
        );
      }
      final hashBlob = clean.length == 32
          ? XXH128Digest.fromHex(clean).toBytes()
          : xxh3_128(resolvedBytes).toBytes();
      preCompressedChunks.add((
        hashBlob: hashBlob,
        compressedData: resolvedBytes,
      ));
      return (newCount: counts.newCount + 1, reusedCount: counts.reusedCount);
    }
    return counts;
  }

  Future<Map<String, Uint8List>> _compressNetNewChunks({
    required List<ChunkCompressJob> newChunksToCompress,
    required WorkerPool pool,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
  }) async {
    if (newChunksToCompress.isEmpty) return <String, Uint8List>{};
    var totalNewRawBytes = 0;
    for (final job in newChunksToCompress) {
      totalNewRawBytes += job.payloadLength;
    }
    vm?.startPhase(
      'Compressing Net-New Chunks',
      totalItems: newChunksToCompress.length,
      totalBytes: totalNewRawBytes,
      detail:
          '${newChunksToCompress.length} net-new chunks with reused dictionary',
    );

    final compressedResults = await trace.traceAsync(
      'parallel_chunk_compression',
      () => pool.compressChunksParallel(newChunksToCompress, progress: vm),
      category: 'ci',
    );
    vm?.update(
      detail:
          '${newChunksToCompress.length} net-new chunks with reused dictionary',
    );
    return {
      for (final r in compressedResults)
        bytesToHex(r.hashBlob): r.compressedData,
    };
  }

  /// Merges [existingArtifacts] with [newManifestArtifacts] after applying [removePrefixes]
  /// and purging any archive members whose parent container path was replaced (`[MEDIUM-1]`).
  static ({
    List<ManifestArtifact> finalArtifactsList,
    int removedFilesCount,
    int retainedFilesCount,
  })
  _mergeManifestArtifacts({
    required List<ManifestArtifact> existingArtifacts,
    required List<ManifestArtifact> newManifestArtifacts,
    required List<String> removePrefixes,
  }) {
    final normRemovePrefixes = removePrefixes
        .map((p) => p.replaceAll('\\', '/').replaceAll(RegExp(r'^/|/$'), ''))
        .where((p) => p.isNotEmpty)
        .toList();

    final newArtifactMap = {for (final a in newManifestArtifacts) a.path: a};
    // [MEDIUM-1] Track all replaced top-level paths (whether archive, regular file, symlink, or dir)
    // so replacing `foo.jar` with a regular file or symlink purges old `foo.jar\x1F...` children.
    final replacedTopLevelPaths = <String>{
      for (final art in newManifestArtifacts)
        if (!isArchivePath(art.path)) art.path,
    };

    final finalArtifactsMap = <String, ManifestArtifact>{};
    var removedFilesCount = 0;
    var retainedFilesCount = 0;

    for (final art in existingArtifacts) {
      final artPath = art.path;
      if (_matchesAnyRemovePrefix(artPath, normRemovePrefixes)) {
        removedFilesCount++;
        continue;
      }
      if (newArtifactMap.containsKey(artPath)) {
        continue;
      }
      if (isArchivePath(artPath) &&
          replacedTopLevelPaths.contains(extractArchivePrefix(artPath))) {
        removedFilesCount++;
        continue;
      }
      finalArtifactsMap[artPath] = art;
      retainedFilesCount++;
    }

    for (final art in newManifestArtifacts) {
      finalArtifactsMap[art.path] = art;
    }

    final sortedFinalPaths = finalArtifactsMap.keys.toList()..sort();
    return (
      finalArtifactsList: [
        for (final path in sortedFinalPaths) finalArtifactsMap[path]!,
      ],
      removedFilesCount: removedFilesCount,
      retainedFilesCount: retainedFilesCount,
    );
  }

  static bool _matchesAnyRemovePrefix(String path, List<String> prefixes) {
    for (final prefix in prefixes) {
      if (path == prefix ||
          path.startsWith('$prefix/') ||
          path.startsWith('$prefix$kPathSeparatorUnit')) {
        return true;
      }
    }
    return false;
  }

  /// Returns the build parameters of an existing release: the `.pack` header
  /// info block overlaid with the manifest info block (the manifest wins when
  /// both record a key).
  static Map<String, String> resolveExistingInfoBlock({
    required ReleaseManifest existingManifest,
    required PackfileHeader oldHeader,
  }) => <String, String>{...oldHeader.infoBlock, ...existingManifest.infoBlock};

  /// Builds the merged info block (`[HIGH-8]`): existing/old keys are spread first, and
  /// current runtime compression parameters are overlaid on top (preserving `zstd.version`
  /// from `oldHeader` when `zdict` is reused).
  ///
  /// FastCDC parameters describe chunks already in the pack, so they are
  /// never replaced by runtime defaults: every `fastcdc.*` key comes from
  /// [fastCdcConfig] (the existing release's config when null).
  /// `zip.compression_level` records the canonical archive level
  /// ([BuildInfoBlock.kCanonicalArchiveDeflateLevel]), not the profile's
  /// libdeflate level.
  static Map<String, String> buildMergedInfoBlock({
    required ReleaseManifest existingManifest,
    required PackfileHeader oldHeader,
    required CompressionLevel effectiveCompression,
    required Uint8List zdict,
    FastCdcConfig? fastCdcConfig,
    String? projectProfile,
    String? gitRevision,
  }) {
    final existingInfo = resolveExistingInfoBlock(
      existingManifest: existingManifest,
      oldHeader: oldHeader,
    );
    final resolvedFastCdc =
        fastCdcConfig ?? FastCdcConfig.fromInfoBlock(existingInfo);
    final currentDefaults = BuildInfoBlock.createDefault(
      zstdChunkLevel: effectiveCompression.zstdLevel,
      zipCompressionLevel: BuildInfoBlock.kCanonicalArchiveDeflateLevel,
      zstdDictSize: zdict.isNotEmpty ? zdict.length : 112_640,
      fastCdcConfig: resolvedFastCdc,
      cdcProfile: resolvedFastCdc.profileName,
      compressionPreset: effectiveCompression.name,
      channel: existingInfo[BuildInfoBlock.kBuildChannel],
      projectProfile:
          projectProfile ?? existingInfo[BuildInfoBlock.kBuildProjectProfile],
      gitRevision:
          gitRevision ??
          existingInfo[BuildInfoBlock.kBuildGitRevision] ??
          (existingManifest.engineRevision != null &&
                  existingManifest.engineRevision!.isNotEmpty
              ? existingManifest.engineRevision
              : null),
    );
    final preservedZstdVersion = zdict.isNotEmpty
        ? (oldHeader.infoBlock[BuildInfoBlock.kZstdVersion] ??
              existingManifest.infoBlock[BuildInfoBlock.kZstdVersion])
        : null;
    return <String, String>{
      ...existingManifest.infoBlock,
      ...oldHeader.infoBlock,
      ...currentDefaults,
      if (preservedZstdVersion != null && preservedZstdVersion.isNotEmpty)
        BuildInfoBlock.kZstdVersion: preservedZstdVersion,
    };
  }

  PackfileWriter _spliceAndWritePackfile({
    required PackfileHeader oldHeader,
    required RandomAccessFile oldRaf,
    required List<ManifestArtifact> finalArtifactsList,
    required List<ChunkCompressJob> newChunksToCompress,
    required Map<String, Uint8List> newCompressedMap,
    required List<({Uint8List hashBlob, Uint8List compressedData})>
    preCompressedChunks,
    required Uint8List zdict,
    required Uint8List dictBlob,
    required String? dictHex,
    required Map<String, String> mergedInfoBlock,
    required bool compact,
    required String targetPackPath,
    required ProgressViewModel? vm,
  }) {
    vm?.startPhase(
      'Splicing Packfile',
      isIndeterminate: true,
      detail: compact
          ? 'Compacting unreferenced chunks'
          : 'Streaming existing compressed chunks',
    );

    final packWriter = PackfileWriter(
      version: kPackfileVersion,
      dict: zdict.isNotEmpty ? zdict : null,
      dictHashBlob: zdict.isNotEmpty ? dictBlob : null,
      sourcePackages: oldHeader.sourcePackages,
      infoBlock: mergedInfoBlock,
    );
    if (zdict.isNotEmpty) {
      packWriter.setDictionary(zdict, dictHash: dictBlob);
    }

    final referencedHashes = _collectReferencedChunkHashes(
      finalArtifactsList,
      dictHex,
    );
    _streamRetainedChunksFromOldPack(
      oldHeader: oldHeader,
      oldRaf: oldRaf,
      packWriter: packWriter,
      referencedHashes: referencedHashes,
      dictHex: dictHex,
      compact: compact,
      vm: vm,
    );
    _appendNewChunksToPackWriter(
      packWriter: packWriter,
      newChunksToCompress: newChunksToCompress,
      newCompressedMap: newCompressedMap,
      preCompressedChunks: preCompressedChunks,
    );

    oldRaf.closeSync();
    _writePackfileAtomically(
      packWriter: packWriter,
      targetPackFile: File(targetPackPath),
      vm: vm,
    );
    return packWriter;
  }

  Set<String> _collectReferencedChunkHashes(
    List<ManifestArtifact> artifacts,
    String? dictHex,
  ) {
    final referencedHashes = <String>{};
    void addCanonical(String? hash) {
      if (hash == null || hash.isEmpty) return;
      final clean = cleanHashPrefix(hash).toLowerCase();
      referencedHashes.add(hash.toLowerCase());
      referencedHashes.add(clean);
      referencedHashes.add('xxh128:$clean');
      referencedHashes.add('xxh3:$clean');
    }

    addCanonical(dictHex);
    for (final art in artifacts) {
      if (art.chunks != null) {
        for (final c in art.chunks!) {
          addCanonical(c.hash);
        }
      }
      addCanonical(art.normalization?.refsHash);
      if (art.normalization?.refsChunks != null) {
        for (final rc in art.normalization!.refsChunks!) {
          addCanonical(rc.hash);
        }
      }
      addCanonical(art.blob?.blobHash);
    }
    return referencedHashes;
  }

  void _streamRetainedChunksFromOldPack({
    required PackfileHeader oldHeader,
    required RandomAccessFile oldRaf,
    required PackfileWriter packWriter,
    required Set<String> referencedHashes,
    required String? dictHex,
    required bool compact,
    required ProgressViewModel? vm,
  }) {
    final oldPackLength = oldRaf.lengthSync();
    final lowerDictHex = dictHex?.toLowerCase();

    for (var i = 0; i < oldHeader.entries.length; i++) {
      final entry = oldHeader.entries[i];
      final clean = cleanHashPrefix(entry.hashHex).toLowerCase();
      if (lowerDictHex != null && clean == lowerDictHex) continue;
      if (compact && !referencedHashes.contains(clean)) continue;

      final compressedSlice = _readValidatedPackSlice(
        oldRaf: oldRaf,
        entry: entry,
        oldPackLength: oldPackLength,
      );
      packWriter.addChunk(
        entry.hashBlob,
        null,
        compressedData: compressedSlice,
      );
      if ((i & 4095) == 0 && i > 0 && vm != null && vm.isRenderDue) {
        vm.update(
          detail:
              'Streaming existing chunks (${i + 1}/${oldHeader.entries.length})...',
        );
      }
    }
  }

  /// Validates [entry] bounds against [oldPackLength] and verifies a full slice read (`[HIGH-6]`).
  static Uint8List _readValidatedPackSlice({
    required RandomAccessFile oldRaf,
    required PackEntry entry,
    required int oldPackLength,
  }) {
    if (entry.offset < 0 ||
        entry.length <= 0 ||
        entry.offset + entry.length > oldPackLength) {
      throw FormatException(
        'Packfile TOC entry ${entry.hashHex} out of bounds: '
        'offset=${entry.offset}, length=${entry.length}, packLength=$oldPackLength',
      );
    }
    oldRaf.setPositionSync(entry.offset);
    final compressedSlice = oldRaf.readSync(entry.length);
    if (compressedSlice.length != entry.length) {
      throw FormatException(
        'Short read for packfile chunk ${entry.hashHex}: '
        'expected ${entry.length} bytes, got ${compressedSlice.length}',
      );
    }
    return compressedSlice;
  }

  void _appendNewChunksToPackWriter({
    required PackfileWriter packWriter,
    required List<ChunkCompressJob> newChunksToCompress,
    required Map<String, Uint8List> newCompressedMap,
    required List<({Uint8List hashBlob, Uint8List compressedData})>
    preCompressedChunks,
  }) {
    for (final job in newChunksToCompress) {
      final hex = bytesToHex(job.hashBlob);
      var compData = newCompressedMap[hex];
      if (compData == null) {
        final rawBytes = WorkerPool.resolveCompressRawBytes(job);
        compData = job.dict != null && job.dict!.isNotEmpty
            ? TriPathDispatcher.compressZstd(
                rawBytes,
                dict: job.dict,
                level: job.level,
              )
            : TriPathDispatcher.compressZstd(rawBytes, level: job.level);
      }
      packWriter.addChunk(job.hashBlob, null, compressedData: compData);
    }

    for (final preComp in preCompressedChunks) {
      packWriter.addChunk(
        preComp.hashBlob,
        null,
        compressedData: preComp.compressedData,
      );
    }
  }

  void _writePackfileAtomically({
    required PackfileWriter packWriter,
    required File targetPackFile,
    required ProgressViewModel? vm,
  }) {
    if (!targetPackFile.parent.existsSync()) {
      targetPackFile.parent.createSync(recursive: true);
    }
    final tempPackFile = File(
      '${targetPackFile.path}.tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}',
    );
    packWriter.writeToSync(
      tempPackFile,
      onProgress: (_, _, _, _, stageDetail) {
        if (vm != null && vm.isRenderDue) {
          vm.update(detail: stageDetail);
        }
      },
    );
    ArchiveUtil.atomicRenameWithTombstone(tempPackFile, targetPackFile);
  }

  ManifestUpdateResult _finalizeUpdatedManifest({
    required ReleaseManifest existingManifest,
    required String targetVersion,
    required String targetManifestPath,
    required String targetPackPath,
    required String? outputPackPath,
    required String? packUrl,
    required CompressionLevel effectiveCompression,
    required PackfileWriter packWriter,
    required List<ManifestArtifact> finalArtifactsList,
    required int addedFilesCount,
    required int removedFilesCount,
    required int retainedFilesCount,
    required int newChunksCount,
    required int reusedChunksCount,
    required Uint8List zdict,
    required String? dictHex,
    required Map<String, String> mergedInfoBlock,
    required List<String>? aliases,
    required bool createEngineAlias,
    required Directory? sourceDir,
    required List<DirectoryAddition> addDirectories,
    required String? engineContentSha,
    required Stopwatch sw,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
  }) {
    vm?.update(
      detail:
          'Binding packfile offsets (${finalArtifactsList.length} artifacts)...',
    );
    final packOffsets = packWriter.computeOffsets();
    final updatedFinalArtifacts = ManifestPipelineCore.bindArtifactPackOffsets(
      finalArtifactsList,
      packOffsets,
    );

    var totalUncompressedBytes = 0;
    for (final art in updatedFinalArtifacts) {
      if (!isArchivePath(art.path)) {
        totalUncompressedBytes += art.finalSize;
      }
    }

    final resolvedPackUrl = _resolveUpdatedPackUrl(
      packUrl: packUrl,
      outputPackPath: outputPackPath,
      existingPackUrl: existingManifest.packUrl,
      targetVersion: targetVersion,
    );

    final dictEntry = zdict.isNotEmpty ? packOffsets[dictHex] : null;
    final updatedManifest = ReleaseManifest(
      manifestVersion: existingManifest.manifestVersion,
      releaseId: targetVersion,
      totalUncompressedSize: totalUncompressedBytes,
      artifacts: updatedFinalArtifacts,
      dictHash: zdict.isNotEmpty
          ? (existingManifest.dictHash ??
                (dictHex != null ? 'xxh128:$dictHex' : null))
          : null,
      dictSize: zdict.isNotEmpty ? zdict.length : null,
      dictOffset: dictEntry?.offset,
      dictLength: dictEntry?.length,
      packUrl: resolvedPackUrl,
      engineRevision: existingManifest.engineRevision,
      upstreamArtifacts: existingManifest.upstreamArtifacts,
      infoBlock: mergedInfoBlock,
    );

    final written = ManifestPipelineCore.writeManifestAtomically(
      manifest: updatedManifest,
      requestedPath: targetManifestPath,
      zstdLevel: effectiveCompression.zstdLevel,
      emitAlwaysFbSiblings: !targetManifestPath.endsWith('.json'),
      profile: profile,
      vm: vm,
    );

    final allAliases = _resolveUpdateAliases(
      aliases: aliases,
      createEngineAlias: createEngineAlias,
      engineContentSha: engineContentSha,
      sourceDir: sourceDir,
      addDirectories: addDirectories,
      targetVersion: targetVersion,
    );
    ManifestPipelineCore.writeVersionAliases(
      aliases: allAliases,
      primaryVersion: targetVersion,
      requestedPath: targetManifestPath,
      fbPath: written.fbPath,
      fbZstPath: written.fbZstPath,
      packPath: targetPackPath,
      createSymlink: CiManifestBuilder.createAliasSymlink,
    );

    sw.stop();
    trace.end('manifest_update', category: 'ci');
    vm?.finishPhase(
      message:
          'Manifest & packfile incrementally updated in ${sw.elapsedMilliseconds} ms',
    );

    return ManifestUpdateResult(
      version: targetVersion,
      manifestPath: targetManifestPath,
      packPath: targetPackPath,
      packBytes: packWriter.computeTotalSize(),
      totalFiles: updatedFinalArtifacts.length,
      totalUncompressedBytes: totalUncompressedBytes,
      addedFiles: addedFilesCount,
      removedFiles: removedFilesCount,
      retainedFiles: retainedFilesCount,
      newChunks: newChunksCount,
      reusedChunks: reusedChunksCount,
      totalChunks: packWriter.count,
      manifest: updatedManifest,
      duration: sw.elapsed,
    );
  }

  String _resolveUpdatedPackUrl({
    required String? packUrl,
    required String? outputPackPath,
    required String? existingPackUrl,
    required String targetVersion,
  }) {
    if (packUrl != null && packUrl.isNotEmpty) return packUrl;
    if (outputPackPath != null) {
      final newBase = p.basename(outputPackPath);
      if (existingPackUrl != null && existingPackUrl.contains('/')) {
        return '${p.posix.dirname(existingPackUrl)}/$newBase';
      }
      return newBase;
    }
    return existingPackUrl ?? '/packs/$targetVersion.pack';
  }

  Set<String> _resolveUpdateAliases({
    required List<String>? aliases,
    required bool createEngineAlias,
    required String? engineContentSha,
    required Directory? sourceDir,
    required List<DirectoryAddition> addDirectories,
    required String targetVersion,
  }) {
    final allAliases = <String>{...?aliases};
    if (!createEngineAlias) return allAliases;

    var resolvedSha = engineContentSha;
    if (resolvedSha == null && sourceDir != null) {
      resolvedSha =
          FlutterPrecacher.readEngineContentSha(sourceDir) ??
          FlutterPrecacher.readEngineRevision(sourceDir);
    }
    if (resolvedSha == null) {
      for (final dirAdd in addDirectories) {
        resolvedSha =
            FlutterPrecacher.readEngineContentSha(dirAdd.directory) ??
            FlutterPrecacher.readEngineRevision(dirAdd.directory);
        if (resolvedSha != null) break;
      }
    }
    if (resolvedSha != null &&
        resolvedSha.trim().isNotEmpty &&
        resolvedSha.trim() != targetVersion) {
      allAliases.add(resolvedSha.trim());
    }
    return allAliases;
  }
}
