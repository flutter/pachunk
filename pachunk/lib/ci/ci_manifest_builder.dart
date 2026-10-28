import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../cas_storage.dart';
import '../common/ingest_worker_pool.dart';
import '../common/packfile.dart';
import '../common/progress_view_model.dart';
import '../common/project_profile.dart';
import '../common/schema.dart';
import '../common/tracing.dart';
import '../common/worker_pool.dart';
import '../manifest_model.dart';
import '../tri_path_dispatcher.dart';
import '../xxh3_128.dart';
import 'manifest_pipeline_core.dart';

export '../common/project_profile.dart' show IngestStrategy;

/// Compression profile modes for manifest build:
/// - [fast]: Zstd Level 9 (fast creation for local dev / presubmit).
/// - [balanced]: Zstd Level 15 (`ZSTD_btopt`) (balanced default for release builds).
/// - [ultra]: Zstd Level 22 (maximum space savings for monolithic blobs/manifests).
///
/// ### Empirical Codec & Level Notes (`Flutter 3.47.7` Benchmark)
/// 1. **Why Zstd-15 (`balanced`) is optimal for independent `4–24 KiB` FastCDC chunks:**
///    Zstd Level 15 already runs full backward-optimal parsing (`ZSTD_btopt`)
///    across each chunk. Higher levels (`L19` / `L22 --ultra`) primarily expand
///    `windowLog` (`2 MiB`–`128 MiB`), which `libzstd` clamps to `chunk.length`
///    on independent chunk frames—doubling CI CPU (`93.9s -> 192.4s` on `C8K`
///    `linux-x64`) while saving only `-0.96 MB` (`< 0.5%`). By contrast, on
///    multi-megabyte `.fb.zst` manifest TOCs, `L19` (`btultra2`) shrinks wire
///    size by `-15%` to `-19.4%` and is enforced automatically by
///    `ManifestPipelineCore`.
/// 2. **Why alternative per-chunk codecs (`Deflate`, `LZMA2/XZ`, `Brotli`) were rejected:**
///    On `8 KiB` (`C8K`) chunks (`222.75 MB` with `Zstd L15 + 112 KiB zdict` at
///    `636 MB/s` single-core decompression):
///    - `Deflate` (`libdeflate L12` / `zlib L9`) is `+17.7 MB` / `+24.0 MB` larger.
///    - `LZMA2 / XZ preset 6` beats Zstd at `24 KiB` (`-5.88 MB`), but regresses
///      badly on `8 KiB` (`+6.31 MB` larger) and `4 KiB` (`+19.49 MB` larger)
///      while decompressing `7.2x` slower (`88 MB/s` vs `636 MB/s`).
///    - `Brotli q11` saves `-3.15 MB` on `8 KiB` chunks (`219.60 MB`), but costs
///      `11.7x` more CI CPU (`1,100.6s`) and decompresses `2.6x` slower (`241 MB/s`).
/// 3. **`libzstd` `256 KiB` Dictionary Strategy Cliff:**
///    Stock `ZSTD_createCDict(dict, dictSize, 15)` silently downgrades its match
///    finder from `ZSTD_btopt` (`minMatch = 3, targetLength = 256`) to
///    `ZSTD_btlazy2` (`minMatch = 5, targetLength = 32`) whenever
///    `dictSize > 256 KiB`, causing a `512 KiB` or `1 MiB` dictionary to regress
///    `.pack` size by `+7.5 MB` to `+10.5 MB` unless `ZSTD_createCDict_advanced`
///    explicitly pins `ZSTD_btopt`.
///
/// [libdeflateLevel] is not applied to unrolled `.jar` / `.zip` archives:
/// they are always canonicalized at
/// [BuildInfoBlock.kCanonicalArchiveDeflateLevel] so clients reproduce the
/// same archive `finalHash` whichever profile built the release.
enum CompressionLevel {
  fast(zstdLevel: 9, libdeflateLevel: 6, name: 'fast'),
  balanced(zstdLevel: 15, libdeflateLevel: 9, name: 'balanced'),
  ultra(zstdLevel: 22, libdeflateLevel: 12, name: 'ultra');

  final int zstdLevel;
  final int libdeflateLevel;
  final String name;

  const CompressionLevel({
    required this.zstdLevel,
    required this.libdeflateLevel,
    required this.name,
  });

  static CompressionLevel fromString(String? value) =>
      switch (value?.toLowerCase().trim().replaceAll('_', '-')) {
        'ultra' || 'release-ultra' || 'releaseultra' => CompressionLevel.ultra,
        'balanced' || 'release' => CompressionLevel.balanced,
        'fast' || 'head' => CompressionLevel.fast,
        _ => CompressionLevel.balanced,
      };
}

/// Result summary of CI manifest generation.
class CiManifestBuildResult {
  final String version;
  final String dbPath;
  String get manifestPath => dbPath;
  final String manifestSha256;
  final String? packPath;
  final int packBytes;
  final int totalFiles;
  final int totalUncompressedBytes;
  final int totalChunks;
  final int uniqueChunks;
  final int normalizedCdcCount;
  final int directCdcCount;
  final int blobCount;
  final ReleaseManifest manifest;
  final Duration duration;

  CiManifestBuildResult({
    required this.version,
    required this.dbPath,
    this.manifestSha256 = '',
    this.packPath,
    this.packBytes = 0,
    required this.totalFiles,
    required this.totalUncompressedBytes,
    required this.totalChunks,
    required this.uniqueChunks,
    required this.normalizedCdcCount,
    required this.directCdcCount,
    required this.blobCount,
    required this.manifest,
    required this.duration,
  });

  @override
  String toString() {
    return ManifestPipelineCore.printManifestSummary(
      label: 'CiManifestBuildResult',
      version: version,
      totalFiles: totalFiles,
      totalUncompressedBytes: totalUncompressedBytes,
      totalChunks: totalChunks,
      chunkDetail: '$uniqueChunks unique',
      packPath: packPath,
      packBytes: packBytes,
      duration: duration,
      extraCounts:
          'norm_cdc: $normalizedCdcCount, cdc: $directCdcCount, blob: $blobCount',
    );
  }
}

/// Builds release manifests and populates local CAS storage by applying Tri-Path routing
/// (`normalized_cdc`, `cdc`, `blob`) across a target SDK/artifact directory.
/// Parallelized across worker isolates using [WorkerPool].
/// Emits FlatBuffer manifest (`manifest_<version>.fb.zst`) and packfile (`<version>.pack`).
class CiManifestBuilder {
  /// Maximum number of chunk samples loaded into memory for Zstandard dictionary training.
  static const int kMaxDictSampleCount = 4_000;

  /// Maximum total raw bytes (16 MiB) loaded into memory for Zstandard dictionary training.
  static const int kMaxDictSampleBytes = 16 * 1024 * 1024;

  final CasPool casPool;
  final Directory? blobDir;
  final Directory? refsDir;
  final String cdnBaseUrl;
  final TraceRecorder? tracer;
  final WorkerPool? workerPool;
  final int? concurrency;
  final ProgressViewModel? progress;
  final CompressionLevel compression;
  final IngestStrategy strategy;
  final bool trim;
  final bool stripCache;
  final String? channel;
  final ProjectProfile? _profile;
  final PathFilter? pathFilter;

  /// FastCDC parameters used for every chunking route (raw CDC, partitioned
  /// large binaries, unrolled archive members, Zucchini skeletons and
  /// pointer tables) and recorded in the manifest and `.pack` info blocks.
  final FastCdcConfig? _fastCdcConfig;

  /// Active FastCDC chunking configuration.
  ///
  /// Defaults to `profile.defaultFastCdcConfig ?? FastCdcConfig.t0` when omitted.
  FastCdcConfig get fastCdcConfig =>
      _fastCdcConfig ?? profile.defaultFastCdcConfig ?? FastCdcConfig.t0;

  ProjectProfile get profile => _profile ?? ProjectProfile.flutter;

  CiManifestBuilder({
    required this.casPool,
    this.blobDir,
    this.refsDir,
    this.cdnBaseUrl = 'https://cdn.flutter.dev',
    this.tracer,
    this.workerPool,
    this.concurrency,
    this.progress,
    this.compression = CompressionLevel.fast,
    this.strategy = IngestStrategy.sealed,
    this.trim = false,
    this.stripCache = false,
    this.channel,
    ProjectProfile? profile,
    this.pathFilter,
    FastCdcConfig? fastCdcConfig,
  }) : //
       // ignore: prefer_initializing_formals
       _profile = profile,
       // ignore: prefer_initializing_formals
       _fastCdcConfig = fastCdcConfig {
    if (blobDir != null && !blobDir!.existsSync()) {
      blobDir!.createSync(recursive: true);
    }
    if (refsDir != null && !refsDir!.existsSync()) {
      refsDir!.createSync(recursive: true);
    }
  }

  static String computeSha256(Uint8List bytes) {
    return 'sha256:${sha256.convert(bytes).toString()}';
  }

  /// Safely creates a symlink or file copy for an alias.
  static void createAliasSymlink(
    String linkPath,
    String targetRelativeOrAbsolute,
  ) {
    try {
      _removeExistingLinkOrFile(linkPath);
      final link = Link(linkPath);
      if (!link.parent.existsSync()) {
        link.parent.createSync(recursive: true);
      }
      link.createSync(targetRelativeOrAbsolute);
    } catch (_) {
      _copyAliasFallback(linkPath, targetRelativeOrAbsolute);
    }
  }

  static void _removeExistingLinkOrFile(String linkPath) {
    final link = Link(linkPath);
    final file = File(linkPath);
    if (link.existsSync()) {
      try {
        link.deleteSync();
      } catch (_) {}
    } else if (file.existsSync()) {
      try {
        file.deleteSync();
      } catch (_) {}
    }
  }

  static void _copyAliasFallback(
    String linkPath,
    String targetRelativeOrAbsolute,
  ) {
    try {
      final targetFile = File(
        p.isAbsolute(targetRelativeOrAbsolute)
            ? targetRelativeOrAbsolute
            : p.join(p.dirname(linkPath), targetRelativeOrAbsolute),
      );
      if (targetFile.existsSync()) {
        targetFile.copySync(linkPath);
      }
    } catch (_) {}
  }

  /// Deterministically stride-samples [corpusEntries] so total sample count stays
  /// `<= maxSamples` and total sample bytes stay `<= maxBytes`.
  static List<PackChunkQueueEntry> selectDictionarySampleEntries(
    List<PackChunkQueueEntry> corpusEntries, {
    int maxSamples = kMaxDictSampleCount,
    int maxBytes = kMaxDictSampleBytes,
  }) {
    if (corpusEntries.isEmpty || maxSamples <= 0 || maxBytes <= 0) {
      return const [];
    }
    final stride = corpusEntries.length > maxSamples
        ? (corpusEntries.length / maxSamples).ceil()
        : 1;
    final selected = <PackChunkQueueEntry>[];
    var accumulatedBytes = 0;

    for (
      var i = 0;
      i < corpusEntries.length && selected.length < maxSamples;
      i += stride
    ) {
      final entry = corpusEntries[i];
      if (entry.size <= 0) continue;
      if (accumulatedBytes + entry.size > maxBytes && selected.isNotEmpty) {
        continue;
      }
      selected.add(entry);
      accumulatedBytes += entry.size;
      if (accumulatedBytes >= maxBytes) break;
    }
    return selected;
  }

  /// Trains a Zstandard dictionary in a background isolate with `onError` and `onExit`
  /// ports attached so worker crashes fail fast instead of hanging indefinitely.
  static Future<Uint8List> trainDictionaryInWorker(
    List<Uint8List> samples,
    int zstdLevel, {
    void Function(List<dynamic>)? workerEntryPoint,
  }) async {
    if (samples.isEmpty) return Uint8List(0);
    final resultPort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final completer = Completer<Uint8List>();

    void completeError(Object error, [StackTrace? stackTrace]) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }

    final resultSub = resultPort.listen((dynamic message) {
      if (!completer.isCompleted) {
        if (message is Uint8List) {
          completer.complete(message);
        } else if (message is TransferableTypedData) {
          completer.complete(message.materialize().asUint8List());
        } else {
          completeError(
            StateError(
              'Unexpected dictionary worker payload: ${message.runtimeType}',
            ),
          );
        }
      }
    });
    final errorSub = errorPort.listen((dynamic errorData) {
      completeError(StateError('Dictionary worker isolate failed: $errorData'));
    });
    final exitSub = exitPort.listen((_) {
      completeError(
        StateError(
          'Dictionary worker isolate exited before sending a dictionary result',
        ),
      );
    });

    final transferableSamples = [
      for (final s in samples) TransferableTypedData.fromList([s]),
    ];

    Isolate? isolate;
    try {
      isolate = await Isolate.spawn(
        workerEntryPoint ?? _dictWorkerEntryPoint,
        [resultPort.sendPort, transferableSamples, zstdLevel],
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
      );
      return await completer.future;
    } finally {
      await resultSub.cancel();
      await errorSub.cancel();
      await exitSub.cancel();
      resultPort.close();
      errorPort.close();
      exitPort.close();
      isolate?.kill(priority: Isolate.immediate);
    }
  }

  static void _dictWorkerEntryPoint(List<dynamic> args) {
    final sendPort = args[0] as SendPort;
    final rawSamples = args[1] as List<dynamic>;
    final level = args[2] as int;
    final samples = <Uint8List>[
      for (final item in rawSamples)
        item is TransferableTypedData
            ? item.materialize().asUint8List()
            : item as Uint8List,
    ];
    final dict = TriPathDispatcher.trainZstdDictionary(
      samples,
      compressionLevel: level,
    );
    sendPort.send(TransferableTypedData.fromList([dict]));
  }

  ProjectProfile _resolveProfile(
    Directory sourceDir, {
    required bool effectiveTrim,
    ProjectProfile? override,
  }) =>
      override ??
      _profile ??
      (effectiveTrim
          ? ProjectProfile.flutter
          : ProjectProfile.detectForDirectory(sourceDir));

  /// Recursively discovers files, symlinks, and empty directories in [sourceDir]
  /// sorted by POSIX-normalized relative path.
  List<FileSystemEntity> scanEntities(
    Directory sourceDir, {
    bool? trim,
    bool? stripCache,
    IngestStrategy? strategy,
    ProjectProfile? profile,
    PathFilter? filter,
  }) {
    final effectiveTrim = trim ?? this.trim;
    final effectiveStripCache = stripCache ?? this.stripCache;
    final effectiveFilter = filter ?? pathFilter;
    final effectiveProfile = _resolveProfile(
      sourceDir,
      effectiveTrim: effectiveTrim,
      override: profile,
    );
    final hooks = effectiveProfile.ingestHooks;

    final gitScanned = _tryScanGitEntities(
      sourceDir: sourceDir,
      hooks: hooks,
      effectiveTrim: effectiveTrim,
      effectiveStripCache: effectiveStripCache,
      effectiveFilter: effectiveFilter,
    );
    if (gitScanned != null) {
      ManifestPipelineCore.sortEntitiesByPosixPath(gitScanned, sourceDir.path);
      return gitScanned;
    }

    final validEntities = _scanFilesystemEntities(
      sourceDir: sourceDir,
      hooks: hooks,
      effectiveTrim: effectiveTrim,
      effectiveStripCache: effectiveStripCache,
      effectiveFilter: effectiveFilter,
    );
    ManifestPipelineCore.sortEntitiesByPosixPath(validEntities, sourceDir.path);
    return validEntities;
  }

  List<FileSystemEntity>? _tryScanGitEntities({
    required Directory sourceDir,
    required IngestHooks hooks,
    required bool effectiveTrim,
    required bool effectiveStripCache,
    required PathFilter? effectiveFilter,
  }) {
    final isGit =
        Directory(p.join(sourceDir.path, '.git')).existsSync() ||
        File(p.join(sourceDir.path, '.git')).existsSync();
    if (!isGit) return null;

    try {
      final result = Process.runSync('git', [
        'ls-files',
        '-z',
      ], workingDirectory: sourceDir.path);
      if (result.exitCode != 0) return null;

      final stdoutStr = result.stdout is String
          ? result.stdout as String
          : utf8.decode(result.stdout as List<int>);
      final validEntities = <FileSystemEntity>[];
      final parentDirsWithChildren = <String>{};

      for (final rawPath in stdoutStr.split('\x00')) {
        if (rawPath.isEmpty) continue;
        final relPath = rawPath.replaceAll('\\', '/');
        if (!hooks.isPathAllowed(
          relPath,
          trim: effectiveTrim,
          stripCache: effectiveStripCache,
          filter: effectiveFilter,
        )) {
          continue;
        }
        _addTrackedGitEntity(
          sourceDir.path,
          relPath,
          validEntities,
          parentDirsWithChildren,
        );
      }

      if (!effectiveStripCache) {
        _scanExtraCacheDirectories(
          sourceDir: sourceDir,
          hooks: hooks,
          effectiveTrim: effectiveTrim,
          effectiveStripCache: effectiveStripCache,
          effectiveFilter: effectiveFilter,
          validEntities: validEntities,
          parentDirsWithChildren: parentDirsWithChildren,
        );
      }
      return validEntities;
    } catch (_) {
      return null;
    }
  }

  void _addTrackedGitEntity(
    String rootPath,
    String relPath,
    List<FileSystemEntity> validEntities,
    Set<String> parentDirsWithChildren,
  ) {
    final fullPath = p.join(rootPath, relPath);
    final type = FileSystemEntity.typeSync(fullPath, followLinks: false);
    if (type == FileSystemEntityType.file) {
      validEntities.add(File(fullPath));
      ManifestPipelineCore.recordParentDirectories(
        relPath,
        parentDirsWithChildren,
      );
    } else if (type == FileSystemEntityType.link) {
      validEntities.add(Link(fullPath));
      ManifestPipelineCore.recordParentDirectories(
        relPath,
        parentDirsWithChildren,
      );
    }
  }

  void _scanExtraCacheDirectories({
    required Directory sourceDir,
    required IngestHooks hooks,
    required bool effectiveTrim,
    required bool effectiveStripCache,
    required PathFilter? effectiveFilter,
    required List<FileSystemEntity> validEntities,
    required Set<String> parentDirsWithChildren,
  }) {
    for (final extraRelDir in hooks.extraScanDirectories) {
      final extraDir = Directory(
        p.joinAll([sourceDir.path, ...extraRelDir.split('/')]),
      );
      if (!extraDir.existsSync()) continue;
      final cacheEntities = extraDir.listSync(
        recursive: true,
        followLinks: false,
      );
      _collectAllowedFilesAndLinks(
        entities: cacheEntities,
        rootPath: sourceDir.path,
        hooks: hooks,
        effectiveTrim: effectiveTrim,
        effectiveStripCache: effectiveStripCache,
        effectiveFilter: effectiveFilter,
        validEntities: validEntities,
        parentDirsWithChildren: parentDirsWithChildren,
      );
    }
  }

  List<FileSystemEntity> _scanFilesystemEntities({
    required Directory sourceDir,
    required IngestHooks hooks,
    required bool effectiveTrim,
    required bool effectiveStripCache,
    required PathFilter? effectiveFilter,
  }) {
    final allEntities = sourceDir.listSync(recursive: true, followLinks: false);
    final validEntities = <FileSystemEntity>[];
    final parentDirsWithChildren = <String>{};

    _collectAllowedFilesAndLinks(
      entities: allEntities,
      rootPath: sourceDir.path,
      hooks: hooks,
      effectiveTrim: effectiveTrim,
      effectiveStripCache: effectiveStripCache,
      effectiveFilter: effectiveFilter,
      validEntities: validEntities,
      parentDirsWithChildren: parentDirsWithChildren,
    );

    _collectAllowedEmptyDirectories(
      entities: allEntities,
      rootPath: sourceDir.path,
      hooks: hooks,
      effectiveTrim: effectiveTrim,
      effectiveStripCache: effectiveStripCache,
      effectiveFilter: effectiveFilter,
      validEntities: validEntities,
      parentDirsWithChildren: parentDirsWithChildren,
    );
    return validEntities;
  }

  void _collectAllowedFilesAndLinks({
    required List<FileSystemEntity> entities,
    required String rootPath,
    required IngestHooks hooks,
    required bool effectiveTrim,
    required bool effectiveStripCache,
    required PathFilter? effectiveFilter,
    required List<FileSystemEntity> validEntities,
    required Set<String> parentDirsWithChildren,
  }) {
    for (final entity in entities) {
      if (entity is! File && entity is! Link) continue;
      final relPath = ManifestPipelineCore.toPosixRelativePath(
        entity.path,
        rootPath,
      );
      if (relPath.isNotEmpty &&
          hooks.isPathAllowed(
            relPath,
            trim: effectiveTrim,
            stripCache: effectiveStripCache,
            filter: effectiveFilter,
          )) {
        validEntities.add(entity);
        ManifestPipelineCore.recordParentDirectories(
          relPath,
          parentDirsWithChildren,
        );
      }
    }
  }

  void _collectAllowedEmptyDirectories({
    required List<FileSystemEntity> entities,
    required String rootPath,
    required IngestHooks hooks,
    required bool effectiveTrim,
    required bool effectiveStripCache,
    required PathFilter? effectiveFilter,
    required List<FileSystemEntity> validEntities,
    required Set<String> parentDirsWithChildren,
  }) {
    for (final entity in entities) {
      if (entity is! Directory) continue;
      final relPath = ManifestPipelineCore.toPosixRelativePath(
        entity.path,
        rootPath,
      );
      if (relPath.isNotEmpty &&
          !parentDirsWithChildren.contains(relPath) &&
          hooks.isPathAllowed(
            relPath,
            trim: effectiveTrim,
            stripCache: effectiveStripCache,
            isDirectory: true,
            filter: effectiveFilter,
          ) &&
          entity.listSync(followLinks: false).isEmpty) {
        validEntities.add(entity);
      }
    }
  }

  /// Compatibility wrapper: recursively discovers regular files in [sourceDir].
  List<File> scanFiles(
    Directory sourceDir, {
    bool? trim,
    bool? stripCache,
    ProjectProfile? profile,
    PathFilter? filter,
  }) {
    return scanEntities(
      sourceDir,
      trim: trim,
      stripCache: stripCache,
      profile: profile,
      filter: filter,
    ).whereType<File>().toList();
  }

  /// Builds a release manifest FlatBuffer, packfile, and populates CAS pool.
  /// Parallelized across CPU cores using [WorkerPool] isolates.
  ///
  /// [fastCdcConfig] overrides the builder's [CiManifestBuilder.fastCdcConfig]
  /// for this build.
  Future<CiManifestBuildResult> buildManifest({
    required Directory sourceDir,
    required String version,
    required String outputDbPath,
    String? outputPackPath,
    String? packUrl,
    bool includeChunkDataInDb = false,
    CompressionLevel? compression,
    IngestStrategy? strategy,
    bool? trim,
    bool? stripCache,
    String? channel,
    ProjectProfile? profile,
    PathFilter? filter,
    List<String>? aliases,
    bool createEngineAlias = true,
    FastCdcConfig? fastCdcConfig,
    ProgressViewModel? progress,
    void Function(String step, dynamic details)? onStatus,
  }) async {
    final effectiveCompression = compression ?? this.compression;
    final effectiveStrategy = strategy ?? this.strategy;
    final effectiveTrim = trim ?? this.trim;
    final effectiveStripCache = stripCache ?? this.stripCache;
    final effectiveChannel = channel ?? this.channel;
    final effectiveFilter = filter ?? pathFilter;
    final effectiveProfile = _resolveProfile(
      sourceDir,
      effectiveTrim: effectiveTrim,
      override: profile,
    );
    final effectiveFastCdc =
        fastCdcConfig ??
        _fastCdcConfig ??
        effectiveProfile.defaultFastCdcConfig ??
        FastCdcConfig.t0;
    final fastCdcError = effectiveFastCdc.validationError;
    if (fastCdcError != null) {
      throw ArgumentError.value(
        effectiveFastCdc,
        'fastCdcConfig',
        fastCdcError,
      );
    }
    final vm = progress ?? this.progress;
    final stopwatch = clock.stopwatch()..start();
    final trace = tracer ?? TraceRecorder.instance;

    trace.begin(
      'build_manifest',
      category: 'ci',
      args: {
        'version': version,
        'trim': effectiveTrim,
        'stripCache': effectiveStripCache,
        'strategy': effectiveStrategy.name,
        'compression': effectiveCompression.name,
        'profile': effectiveProfile.id,
        'fastcdc': effectiveFastCdc.toString(),
      },
    );

    final pool = workerPool ?? WorkerPool(concurrency: concurrency);
    Directory? syntheticDir;

    try {
      final items = await _scanAndPrepareItems(
        sourceDir: sourceDir,
        version: version,
        effectiveChannel: effectiveChannel,
        effectiveTrim: effectiveTrim,
        effectiveStripCache: effectiveStripCache,
        effectiveStrategy: effectiveStrategy,
        effectiveProfile: effectiveProfile,
        effectiveFilter: effectiveFilter,
        trace: trace,
        vm: vm,
        onStatus: onStatus,
        ensureSyntheticDir: () => syntheticDir ??= _createSyntheticTempDir(),
      );

      final ingestResults = await _ingestReleaseItems(
        items: items,
        version: version,
        effectiveCompression: effectiveCompression,
        effectiveProfile: effectiveProfile,
        effectiveFastCdc: effectiveFastCdc,
        pool: pool,
        trace: trace,
        vm: vm,
        onStatus: onStatus,
      );

      final staged = _collectAndStageArtifacts(
        ingestResults: ingestResults,
        version: version,
        outputDbPath: outputDbPath,
        zstdLevel: effectiveCompression.zstdLevel,
        vm: vm,
      );
      ingestResults.clear();
      casPool.clearMemoryCache();

      final dictInfo = await _trainDictionaryFromStagedChunks(
        allChunksQueue: staged.allChunksQueue,
        uniqueChunkHashes: staged.uniqueChunkHashes,
        zstdLevel: effectiveCompression.zstdLevel,
        trace: trace,
        vm: vm,
      );
      final totalChunks =
          staged.totalChunks + (dictInfo.zdict.isNotEmpty ? 1 : 0);

      final packWriter = await _buildAndPopulatePackWriter(
        allChunksQueue: staged.allChunksQueue,
        zdict: dictInfo.zdict,
        dictBlob: dictInfo.dictBlob,
        zstdLevel: effectiveCompression.zstdLevel,
        pool: pool,
        trace: trace,
        vm: vm,
      );

      return await _finalizeManifestAndPack(
        sourceDir: sourceDir,
        version: version,
        outputDbPath: outputDbPath,
        outputPackPath: outputPackPath,
        packUrl: packUrl,
        effectiveCompression: effectiveCompression,
        effectiveProfile: effectiveProfile,
        effectiveFastCdc: effectiveFastCdc,
        channel: effectiveChannel,
        aliases: aliases,
        createEngineAlias: createEngineAlias,
        packWriter: packWriter,
        manifestArtifacts: staged.manifestArtifacts,
        uniqueChunkHashes: staged.uniqueChunkHashes,
        totalFiles: items.length,
        totalUncompressed: staged.totalUncompressed,
        totalChunks: totalChunks,
        normalizedCdcCount: staged.normalizedCdcCount,
        directCdcCount: staged.directCdcCount,
        blobCount: staged.blobCount,
        zdict: dictInfo.zdict,
        dictHex: dictInfo.dictHex,
        stopwatch: stopwatch,
        trace: trace,
        vm: vm,
      );
    } finally {
      _cleanupTempDirectory(syntheticDir);
    }
  }

  Directory _createSyntheticTempDir() {
    try {
      if (!casPool.storageDir.existsSync()) {
        casPool.storageDir.createSync(recursive: true);
      }
      return casPool.storageDir.createTempSync('ingest_synth_');
    } catch (_) {
      return Directory.systemTemp.createTempSync('ingest_synth_');
    }
  }

  void _cleanupTempDirectory(Directory? dir) {
    if (dir != null && dir.existsSync()) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  Future<List<IngestFileItem>> _scanAndPrepareItems({
    required Directory sourceDir,
    required String version,
    String? effectiveChannel,
    required bool effectiveTrim,
    required bool effectiveStripCache,
    required IngestStrategy effectiveStrategy,
    required ProjectProfile effectiveProfile,
    required PathFilter? effectiveFilter,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
    required void Function(String step, dynamic details)? onStatus,
    required Directory Function() ensureSyntheticDir,
  }) async {
    vm?.startPhase(
      effectiveTrim ? 'Scanning Trimmed SDK' : 'Scanning Directory',
      isIndeterminate: true,
      detail: sourceDir.path,
    );
    onStatus?.call('scan_start', sourceDir.path);

    final scannedEntities = trace.traceSync(
      'scan_files',
      () => scanEntities(
        sourceDir,
        trim: effectiveTrim,
        stripCache: effectiveStripCache,
        strategy: effectiveStrategy,
        profile: effectiveProfile,
        filter: effectiveFilter,
      ),
      category: 'ci',
    );

    final rawItems = await effectiveProfile.ingestHooks.prepareIngestItems(
      sourceDir: sourceDir,
      scannedEntities: scannedEntities,
      version: version,
      channel: effectiveChannel,
      trim: effectiveTrim,
      stripCache: effectiveStripCache,
      strategy: effectiveStrategy,
      ensureSyntheticDir: ensureSyntheticDir,
    );

    if (effectiveFilter == null || !effectiveFilter.isNotEmpty) {
      return rawItems;
    }
    return [
      for (final item in rawItems)
        if (effectiveFilter.isAllowed(
          item.manifestRelPath,
          isDirectory: item.entity is Directory,
        ))
          item,
    ];
  }

  Future<List<FileIngestResult>> _ingestReleaseItems({
    required List<IngestFileItem> items,
    required String version,
    required CompressionLevel effectiveCompression,
    required ProjectProfile effectiveProfile,
    required FastCdcConfig effectiveFastCdc,
    required WorkerPool pool,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
    required void Function(String step, dynamic details)? onStatus,
  }) async {
    final prepared = ManifestPipelineCore.prepareIngestJobs(
      items: items,
      classifier: effectiveProfile.classifier,
      cdnBaseUrl: cdnBaseUrl,
      version: version,
      recordTrace: tracer != null,
      zstdLevel: effectiveCompression.zstdLevel,
      profileId: effectiveProfile.sourcePath ?? effectiveProfile.id,
      fastCdcConfig: effectiveFastCdc,
      casDirPath: casPool.storageDir.path,
    );

    onStatus?.call('scan_complete', {
      'entities': items.length,
      'files': prepared.jobs.length,
      'bytes': prepared.totalScanBytes,
    });

    vm?.startPhase(
      'Ingesting Release Files',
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

    for (var i = 0; i < pool.concurrency; i++) {
      final tid = i + 2;
      trace.addEvent(
        TraceEvent(
          name: 'thread_name',
          ph: 'M',
          ts: trace.currentTimestampMicros,
          pid: trace.pid,
          tid: tid,
          args: {'name': 'Worker $tid'},
        ),
      );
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
    List<ManifestArtifact> manifestArtifacts,
    List<PackChunkQueueEntry> allChunksQueue,
    Set<String> uniqueChunkHashes,
    int totalUncompressed,
    int totalChunks,
    int normalizedCdcCount,
    int directCdcCount,
    int blobCount,
  })
  _collectAndStageArtifacts({
    required List<FileIngestResult> ingestResults,
    required String version,
    required String outputDbPath,
    required int zstdLevel,
    required ProgressViewModel? vm,
  }) {
    var totalScanBytes = 0;
    for (final res in ingestResults) {
      totalScanBytes += res.originalFileSize;
    }
    vm?.startPhase(
      'Assembling Manifest & Packfile',
      totalItems: ingestResults.length,
      totalBytes: totalScanBytes,
      detail: outputDbPath,
    );

    var totalUncompressed = 0;
    var totalChunks = 0;
    var normalizedCdcCount = 0;
    var directCdcCount = 0;
    var blobCount = 0;
    final uniqueChunkHashes = <String>{};
    final manifestArtifacts = <ManifestArtifact>[];
    final allChunksQueue = <PackChunkQueueEntry>[];

    for (var i = 0; i < ingestResults.length; i++) {
      final res = ingestResults[i];
      totalUncompressed += res.originalFileSize;
      normalizedCdcCount += res.normalizedCdcCount;
      directCdcCount += res.directCdcCount;
      blobCount += res.blobCount;

      for (final artifactPayload in res.artifacts) {
        totalChunks += ManifestPipelineCore.stageBuildPayloadChunks(
          payload: artifactPayload,
          relativePath: res.relativePath,
          casPool: casPool,
          uniqueChunkHashes: uniqueChunkHashes,
          allChunksQueue: allChunksQueue,
          version: version,
          refsDir: refsDir,
          blobDir: blobDir,
          vm: vm,
        );
        manifestArtifacts.add(
          ManifestPipelineCore.toManifestArtifact(
            artifactPayload,
            defaultZstdLevel: zstdLevel,
          ),
        );
      }

      if (vm != null) {
        final isLast = i == ingestResults.length - 1;
        vm.incrementItems(
          1,
          res.originalFileSize,
          (vm.isRenderDue || isLast)
              ? 'Staging CAS (${uniqueChunkHashes.length} unique chunks) • ${res.relativePath}'
              : null,
        );
      }
    }

    vm?.update(
      totalChunks: totalChunks,
      uniqueChunks: uniqueChunkHashes.length,
      detail:
          '${manifestArtifacts.length} artifacts, ${uniqueChunkHashes.length} unique chunks staged',
    );
    return (
      manifestArtifacts: manifestArtifacts,
      allChunksQueue: allChunksQueue,
      uniqueChunkHashes: uniqueChunkHashes,
      totalUncompressed: totalUncompressed,
      totalChunks: totalChunks,
      normalizedCdcCount: normalizedCdcCount,
      directCdcCount: directCdcCount,
      blobCount: blobCount,
    );
  }

  Future<({Uint8List zdict, Uint8List dictBlob, String dictHex})>
  _trainDictionaryFromStagedChunks({
    required List<PackChunkQueueEntry> allChunksQueue,
    required Set<String> uniqueChunkHashes,
    required int zstdLevel,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
  }) async {
    final dictCorpusEntries = [
      for (final c in allChunksQueue)
        if (!c.isPrecompressed && !c.isRefsChunk) c,
    ];
    final sampledEntries = selectDictionarySampleEntries(dictCorpusEntries);

    vm?.startPhase(
      'Training Zstandard Dictionary',
      isIndeterminate: true,
      detail: 'Loading ${sampledEntries.length} corpus chunks from CAS...',
    );

    final sampleChunks = _loadSampleChunksFromCas(sampledEntries, vm);
    vm?.update(
      detail:
          'Training zstd dictionary on ${sampleChunks.length} chunks (${sampledEntries.length}/${dictCorpusEntries.length} corpus)...',
    );

    final zdict = await trace.traceAsync(
      'train_zstd_dict',
      () => trainDictionaryInWorker(sampleChunks, zstdLevel),
      category: 'ci',
    );
    vm?.update(detail: '${sampleChunks.length} chunks sampled');

    dictCorpusEntries.clear();
    sampleChunks.clear();
    casPool.clearMemoryCache();

    final dictDigest = xxh3_128(zdict);
    final dictBlob = dictDigest.toBytes();
    final dictHex = dictDigest.toHex();
    if (zdict.isNotEmpty) {
      casPool.putByHash(dictHex, zdict);
      uniqueChunkHashes.add(CasPool.sanitizeHash(dictHex));
    }
    return (zdict: zdict, dictBlob: dictBlob, dictHex: dictHex);
  }

  List<Uint8List> _loadSampleChunksFromCas(
    List<PackChunkQueueEntry> sampledEntries,
    ProgressViewModel? vm,
  ) {
    final sampleChunks = <Uint8List>[];
    for (var i = 0; i < sampledEntries.length; i++) {
      final data = casPool.getByHash(
        sampledEntries[i].hashHex,
        cacheInMemory: false,
      );
      if (data != null && data.isNotEmpty) {
        sampleChunks.add(data);
      }
      if ((i & 2047) == 0 && i > 0 && vm != null && vm.isRenderDue) {
        vm.update(
          detail:
              'Loading corpus chunks from CAS (${i + 1}/${sampledEntries.length})...',
        );
      }
    }
    return sampleChunks;
  }

  Future<PackfileWriter> _buildAndPopulatePackWriter({
    required List<PackChunkQueueEntry> allChunksQueue,
    required Uint8List zdict,
    required Uint8List dictBlob,
    required int zstdLevel,
    required WorkerPool pool,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
  }) async {
    final packWriter = PackfileWriter(
      version: kPackfileVersion,
      dict: zdict.isNotEmpty ? zdict : null,
      dictHashBlob: zdict.isNotEmpty ? dictBlob : null,
    );
    if (zdict.isNotEmpty) {
      packWriter.setDictionary(zdict, dictHash: dictBlob);
    }

    final uncompressedEntries = [
      for (final c in allChunksQueue)
        if (!c.isPrecompressed) c,
    ];
    final compressedMap = await _compressUncompressedChunks(
      uncompressedEntries: uncompressedEntries,
      zdict: zdict,
      zstdLevel: zstdLevel,
      pool: pool,
      trace: trace,
      vm: vm,
    );

    _enqueueAllPackChunks(
      allChunksQueue: allChunksQueue,
      compressedMap: compressedMap,
      packWriter: packWriter,
      zdict: zdict,
      zstdLevel: zstdLevel,
      vm: vm,
    );

    if (uncompressedEntries.isNotEmpty) {
      vm?.update(
        detail: '${uncompressedEntries.length} chunks with zstd dictionary',
      );
    }
    uncompressedEntries.clear();
    allChunksQueue.clear();
    compressedMap.clear();
    return packWriter;
  }

  Future<Map<String, Uint8List>> _compressUncompressedChunks({
    required List<PackChunkQueueEntry> uncompressedEntries,
    required Uint8List zdict,
    required int zstdLevel,
    required WorkerPool pool,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
  }) async {
    if (uncompressedEntries.isEmpty) return <String, Uint8List>{};
    var totalRawChunkBytes = 0;
    for (final c in uncompressedEntries) {
      totalRawChunkBytes += c.size;
    }
    vm?.startPhase(
      'Compressing Pack Chunks',
      totalItems: uncompressedEntries.length,
      totalBytes: totalRawChunkBytes,
      detail: 'Loading ${uncompressedEntries.length} chunks from CAS...',
    );

    final compressJobs = _loadCompressJobsFromCas(
      uncompressedEntries: uncompressedEntries,
      zdict: zdict,
      zstdLevel: zstdLevel,
      vm: vm,
    );
    final batchResults = await trace.traceAsync(
      'parallel_chunk_compression',
      () => pool.compressChunksParallel(compressJobs, progress: vm),
      category: 'ci',
    );
    compressJobs.clear();
    casPool.clearMemoryCache();

    return {
      for (final r in batchResults) bytesToHex(r.hashBlob): r.compressedData,
    };
  }

  List<ChunkCompressJob> _loadCompressJobsFromCas({
    required List<PackChunkQueueEntry> uncompressedEntries,
    required Uint8List zdict,
    required int zstdLevel,
    required ProgressViewModel? vm,
  }) {
    final compressJobs = <ChunkCompressJob>[];
    final casDirPath = casPool.storageDir.path;
    for (var i = 0; i < uncompressedEntries.length; i++) {
      final entry = uncompressedEntries[i];
      final cleanHex = CasPool.sanitizeHash(entry.hashHex);
      compressJobs.add(
        ChunkCompressJob(
          hashBlob: entry.hashBlob,
          rawData: Uint8List(0),
          casFilePath: p.join(casDirPath, cleanHex),
          rawSize: entry.size,
          dict: (!entry.isRefsChunk && zdict.isNotEmpty) ? zdict : null,
          level: zstdLevel,
        ),
      );
      if ((i & 2047) == 0 && i > 0 && vm != null && vm.isRenderDue) {
        vm.update(
          detail:
              'Queueing chunks from CAS (${i + 1}/${uncompressedEntries.length})...',
        );
      }
    }
    return compressJobs;
  }

  void _enqueueAllPackChunks({
    required List<PackChunkQueueEntry> allChunksQueue,
    required Map<String, Uint8List> compressedMap,
    required PackfileWriter packWriter,
    required Uint8List zdict,
    required int zstdLevel,
    required ProgressViewModel? vm,
  }) {
    for (var i = 0; i < allChunksQueue.length; i++) {
      final chunk = allChunksQueue[i];
      final compData =
          chunk.compressedData ??
          compressedMap[bytesToHex(chunk.hashBlob)] ??
          _compressFallbackChunk(chunk, zdict, zstdLevel);
      packWriter.addChunk(chunk.hashBlob, null, compressedData: compData);
      if ((i & 4095) == 0 && i > 0 && vm != null && vm.isRenderDue) {
        vm.update(
          detail:
              'Staging packfile chunks (${i + 1}/${allChunksQueue.length})...',
        );
      }
    }
  }

  Uint8List _compressFallbackChunk(
    PackChunkQueueEntry chunk,
    Uint8List zdict,
    int zstdLevel,
  ) {
    final rawData = casPool.getByHash(chunk.hashHex, cacheInMemory: false);
    if (rawData == null) {
      throw StateError(
        'Unable to resolve compressed or raw payload for chunk ${chunk.hashHex}',
      );
    }
    if (chunk.isPrecompressed) {
      return rawData;
    }
    return (!chunk.isRefsChunk && zdict.isNotEmpty)
        ? TriPathDispatcher.compressZstd(rawData, dict: zdict, level: zstdLevel)
        : TriPathDispatcher.compressZstd(rawData, level: zstdLevel);
  }

  Future<CiManifestBuildResult> _finalizeManifestAndPack({
    required Directory sourceDir,
    required String version,
    required String outputDbPath,
    required String? outputPackPath,
    required String? packUrl,
    required CompressionLevel effectiveCompression,
    required ProjectProfile effectiveProfile,
    required FastCdcConfig effectiveFastCdc,
    String? channel,
    required List<String>? aliases,
    required bool createEngineAlias,
    required PackfileWriter packWriter,
    required List<ManifestArtifact> manifestArtifacts,
    required Set<String> uniqueChunkHashes,
    required int totalFiles,
    required int totalUncompressed,
    required int totalChunks,
    required int normalizedCdcCount,
    required int directCdcCount,
    required int blobCount,
    required Uint8List zdict,
    required String dictHex,
    required Stopwatch stopwatch,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
  }) async {
    final hooks = effectiveProfile.ingestHooks;
    final upstreamMeta = await hooks.resolveUpstreamMetadata(
      sourceDir: sourceDir,
      progress: vm,
      tracer: trace,
    );
    if (upstreamMeta.sourcePackages != null &&
        upstreamMeta.sourcePackages!.isNotEmpty) {
      packWriter.setSourcePackages(upstreamMeta.sourcePackages!);
    }

    // Recorded in both the `.pack` header and the manifest: every fastcdc.*
    // key comes from the config the chunks were cut with, and
    // `zip.compression_level` records the canonical archive level (always
    // L9, see ManifestPipelineCore.prepareIngestJobs), not the profile's.
    final buildInfoBlock = BuildInfoBlock.createDefault(
      zstdChunkLevel: effectiveCompression.zstdLevel,
      zipCompressionLevel: BuildInfoBlock.kCanonicalArchiveDeflateLevel,
      zstdDictSize: zdict.isNotEmpty ? zdict.length : 112_640,
      fastCdcConfig: effectiveFastCdc,
      cdcProfile: effectiveFastCdc.profileName,
      compressionPreset: effectiveCompression.name,
      projectProfile: effectiveProfile.id,
      channel: channel,
      gitRevision:
          upstreamMeta.engineRevision != null &&
              upstreamMeta.engineRevision!.isNotEmpty
          ? upstreamMeta.engineRevision
          : null,
    );
    packWriter.setInfoBlock(buildInfoBlock);

    _writePackfileIfRequested(
      packWriter: packWriter,
      outputPackPath: outputPackPath,
      outputDbPath: outputDbPath,
      trace: trace,
      vm: vm,
    );

    vm?.update(
      detail:
          'Binding packfile offsets (${manifestArtifacts.length} artifacts)...',
    );
    final packOffsets = packWriter.computeOffsets();
    final basisExes = ManifestPipelineCore.discoverBasisExecutables(
      manifestArtifacts,
    );
    final boundArtifacts = ManifestPipelineCore.bindArtifactPackOffsets(
      manifestArtifacts,
      packOffsets,
    );
    final updatedArtifacts = hooks.assignSourcePackages(
      boundArtifacts,
      upstreamMeta.upstreamArtifacts,
    );

    final dictEntry = zdict.isNotEmpty ? packOffsets[dictHex] : null;
    final releaseManifest = ReleaseManifest(
      manifestVersion: '2.0',
      releaseId: version,
      totalUncompressedSize: totalUncompressed,
      artifacts: updatedArtifacts,
      dictHash: zdict.isNotEmpty ? dictHex : null,
      dictSize: zdict.isNotEmpty ? zdict.length : null,
      dictOffset: dictEntry?.offset,
      dictLength: dictEntry?.length,
      packUrl:
          packUrl ??
          (outputPackPath != null
              ? p.basename(outputPackPath)
              : '/packs/$version.pack'),
      engineRevision: upstreamMeta.engineRevision,
      upstreamArtifacts: upstreamMeta.upstreamArtifacts,
      infoBlock: buildInfoBlock,
    );

    final written = ManifestPipelineCore.writeManifestAtomically(
      manifest: releaseManifest,
      requestedPath: outputDbPath,
      zstdLevel: effectiveCompression.zstdLevel,
      profile: profile,
      vm: vm,
    );

    final allAliases = <String>{
      ...?aliases,
      ...hooks.resolveVersionAliases(
        sourceDir: sourceDir,
        version: version,
        createEngineAlias: createEngineAlias,
      ),
    };
    ManifestPipelineCore.writeVersionAliases(
      aliases: allAliases,
      primaryVersion: version,
      requestedPath: outputDbPath,
      fbPath: written.fbPath,
      fbZstPath: written.fbZstPath,
      packPath: outputPackPath,
      createSymlink: createAliasSymlink,
    );

    vm?.finishPhase(
      message:
          'Manifest and packfile (${packWriter.count} chunks, ${basisExes.length} normalized) created',
    );
    stopwatch.stop();
    trace.end('build_manifest', category: 'ci');

    return CiManifestBuildResult(
      version: version,
      dbPath: written.fbZstPath,
      manifestSha256: written.manifestSha256Hex,
      packPath: outputPackPath,
      packBytes: packWriter.computeTotalSize(),
      totalFiles: totalFiles,
      totalUncompressedBytes: totalUncompressed,
      totalChunks: totalChunks,
      uniqueChunks: packWriter.count > 0
          ? packWriter.count
          : uniqueChunkHashes.length,
      normalizedCdcCount: normalizedCdcCount,
      directCdcCount: directCdcCount,
      blobCount: blobCount,
      manifest: releaseManifest,
      duration: stopwatch.elapsed,
    );
  }

  void _writePackfileIfRequested({
    required PackfileWriter packWriter,
    required String? outputPackPath,
    required String outputDbPath,
    required TraceRecorder trace,
    required ProgressViewModel? vm,
  }) {
    if (outputPackPath == null) {
      vm?.startPhase(
        'Writing Manifest',
        isIndeterminate: true,
        detail: outputDbPath,
      );
      return;
    }

    vm?.startPhase(
      'Writing Packfile',
      totalItems: packWriter.count > 0 ? packWriter.count : null,
      isIndeterminate: packWriter.count == 0,
      detail: '${packWriter.count} chunks to $outputPackPath',
    );
    var lastWrittenChunks = 0;
    var lastWrittenBytes = 0;
    trace.traceSync(
      'write_packfile',
      () => packWriter.writeToSync(
        File(outputPackPath),
        onProgress: (done, total, bytesWritten, totalBytes, stageDetail) {
          final deltaChunks = done - lastWrittenChunks;
          final deltaBytes = bytesWritten - lastWrittenBytes;
          lastWrittenChunks = done;
          lastWrittenBytes = bytesWritten;
          _reportPackWriteProgress(
            vm: vm,
            deltaChunks: deltaChunks,
            deltaBytes: deltaBytes,
            totalBytes: totalBytes,
            stageDetail: stageDetail,
          );
        },
      ),
      category: 'ci',
      args: {'path': outputPackPath, 'chunks': packWriter.count},
    );
  }

  void _reportPackWriteProgress({
    required ProgressViewModel? vm,
    required int deltaChunks,
    required int deltaBytes,
    required int totalBytes,
    required String? stageDetail,
  }) {
    if (vm == null) return;
    final optTotalBytes = totalBytes > 0 ? totalBytes : null;
    if (deltaChunks <= 0 && deltaBytes <= 0) {
      vm.update(totalBytes: optTotalBytes, detail: stageDetail);
      return;
    }
    if (optTotalBytes != null && vm.state.totalBytes != optTotalBytes) {
      vm.update(totalBytes: optTotalBytes);
    }
    vm.incrementItems(
      deltaChunks > 0 ? deltaChunks : 0,
      deltaBytes > 0 ? deltaBytes : 0,
      stageDetail,
    );
  }
}
