import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;

import '../common/archive_util.dart';
import '../common/assemble_worker_pool.dart';
import '../common/component_filter.dart';
import '../common/fast_path_cache.dart';
import '../common/index_worker_pool.dart';
import '../common/manifest_flatbuffer.dart';
import '../common/off_heap_arena.dart';
import '../common/packfile.dart';
import '../common/progress_view_model.dart';
import '../common/project_profile.dart';
import '../common/schema.dart';
import '../common/telemetry.dart';
import '../common/tracing.dart';
import '../common/worker_pool.dart';
import '../manifest_model.dart';
import '../src/ffi/crypto_ffi.dart';
import '../src/ffi/libdeflate_ffi.dart';
import '../src/ffi/posix_ffi.dart';
import '../tri_path_dispatcher.dart';
import '../xxh3_128.dart';
import 'component_state.dart';
import 'pack_downloader.dart';

/// Policy when local file modifications / tampering are detected.
enum TamperPolicy {
  /// Warns and fetches the clean chunk delta from CDN / packfile.
  download,

  /// Uses the local modified chunk without downloading.
  keep,
}

/// Detailed result metrics returned after an in-place Zero-CAS upgrade.
class InPlaceUpgradeResult {
  final String version;
  final int totalFiles;
  final int preservedFiles;
  final int updatedFiles;
  final int deletedFiles;
  final int downloadedChunks;
  final int downloadedBytes;
  final int localSlicesUsed;
  final int totalBytesWritten;
  final List<String> warnings;
  final List<String> errors;
  final Duration duration;
  final SessionTelemetry telemetry;

  InPlaceUpgradeResult({
    required this.version,
    required this.totalFiles,
    required this.preservedFiles,
    required this.updatedFiles,
    required this.deletedFiles,
    required this.downloadedChunks,
    required this.downloadedBytes,
    required this.localSlicesUsed,
    required this.totalBytesWritten,
    required this.warnings,
    required this.errors,
    required this.duration,
    SessionTelemetry? telemetry,
  }) : telemetry =
           telemetry ??
           SessionTelemetry(
             targetRelease: version,
             targetSdkTotalSize: totalBytesWritten,
             targetSdkTotalFiles: totalFiles,
             preservedFilesCount: preservedFiles,
             preservedFilesBytes: 0,
             localSlicesReusedCount: localSlicesUsed,
             localSlicesReusedBytes: 0,
             deltaChunks: DownloadCategoryStats(
               count: downloadedChunks,
               wireBytes: downloadedBytes,
               uncompressedBytes: downloadedBytes,
             ),
             pointerTables: const DownloadCategoryStats(),
             debugBlobs: const DownloadCategoryStats(),
             metadata: const MetadataDownloadStats(),
             updatedFilesCount: updatedFiles,
             deletedFilesCount: deletedFiles,
             totalBytesWritten: totalBytesWritten,
             duration: duration,
           );

  bool get isSuccess => errors.isEmpty;

  @override
  String toString() => telemetry.formatReport();
}

typedef _SingleLockHandle = ({File file, RandomAccessFile raf});
typedef _UpgradeLockHandle = ({List<_SingleLockHandle> locks});

typedef _ManifestArtifactIndex = ({
  Map<String, List<ManifestArtifact>> archiveChildren,
  Map<String, ManifestArtifact> topLevelByPath,
  Map<String, ManifestArtifact> childrenByPath,
});

/// High-performance consumer in-place upgrade engine.
///
/// Implements Mode A: Consumer Zero-CAS:
/// - Fast-stat scan preserving identical files in place.
/// - Direct byte-offset slicing on host files ($O(1)$ seek).
/// - Streaming missing delta chunks into memory.
/// - Writing to sibling temporary inodes (`<FILE>.tmp_<pid>`).
/// - Cryptographic SHA-256 validation before atomic POSIX `rename(2)`.
/// - Automatic permission restoration and obsolete file pruning.
/// - Zero persistent DB disk footprint (no `cas.db`).
class ZeroCasEngine {
  static final RegExp _kTempOrTombstoneSuffix = RegExp(
    r'\.(tmp|old)_\d+(_\d+)*$',
  );
  static const String _kUpgradeLockFileName = '.flutter_patch.lock';

  final TraceRecorder? tracer;
  final ProgressViewModel? progress;
  final ProjectProfile? _profile;

  ProjectProfile get profile => _profile ?? ProjectProfile.flutter;

  ZeroCasEngine({this.tracer, this.progress, this._profile});

  static bool _isEngineTempOrTombstoneName(String fileName) =>
      _kTempOrTombstoneSuffix.hasMatch(fileName);

  static bool _hasTempOrTombstoneSegment(String relativePath) =>
      relativePath.split('/').any(_isEngineTempOrTombstoneName);

  static void _writeBytesAtomically(File destFile, Uint8List bytes) {
    final tmpFile = File(
      '${destFile.path}.tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}',
    );
    tmpFile.writeAsBytesSync(bytes);
    ArchiveUtil.atomicRenameWithTombstone(tmpFile, destFile);
  }

  static void _writeStringAtomically(File destFile, String content) {
    final tmpFile = File(
      '${destFile.path}.tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}',
    );
    tmpFile.writeAsStringSync(content);
    ArchiveUtil.atomicRenameWithTombstone(tmpFile, destFile);
  }

  _UpgradeLockHandle _acquireUpgradeLock(
    Directory targetDir, {
    ProjectProfile? profile,
  }) {
    final lockRelPaths = <String>{
      _kUpgradeLockFileName,
      ...(profile ?? this.profile).clientHooks.upgradeLockFileSet,
    }.toList()..sort();
    final acquired = <_SingleLockHandle>[];
    try {
      for (final relPath in lockRelPaths) {
        acquired.add(_lockSingleUpgradeFile(targetDir, relPath));
      }
      return (locks: acquired);
    } catch (_) {
      _releaseUpgradeLock((locks: acquired));
      rethrow;
    }
  }

  static _SingleLockHandle _lockSingleUpgradeFile(
    Directory targetDir,
    String relPath,
  ) {
    final lockFile = File(
      sanitizeRelativePath(targetDir.path, relPath, symlinkTarget: '.'),
    );
    if (FileSystemEntity.isLinkSync(lockFile.path)) {
      Link(lockFile.path).deleteSync();
    }
    lockFile.parent.createSync(recursive: true);
    final raf = lockFile.openSync(mode: FileMode.append);
    try {
      raf.lockSync(FileLock.exclusive);
      return (file: lockFile, raf: raf);
    } on FileSystemException catch (e) {
      _closeRafQuietly(raf);
      throw FileSystemException(
        'Upgrade lock ${lockFile.path} is held by another process (${e.message})',
        lockFile.path,
        e.osError,
      );
    } catch (_) {
      _closeRafQuietly(raf);
      rethrow;
    }
  }

  static void _closeRafQuietly(RandomAccessFile raf) {
    try {
      raf.closeSync();
    } catch (_) {}
  }

  static void _unlockAndCloseQuietly(RandomAccessFile raf) {
    try {
      raf.unlockSync();
    } catch (_) {}
    _closeRafQuietly(raf);
  }

  static void _releaseUpgradeLock(_UpgradeLockHandle? lock) {
    if (lock == null) return;
    for (final handle in lock.locks.reversed) {
      _unlockAndCloseQuietly(handle.raf);
    }
  }

  /// Upgrades [targetDir] in place to match [targetManifest].
  Future<InPlaceUpgradeResult> upgrade({
    required Directory targetDir,
    required ReleaseManifest targetManifest,
    ReleaseManifest? sourceManifest,
    ComponentFilter? filter,
    ProjectProfile? profile,
    Uri? serverUrl,
    String? packUrl,
    File? localPackFile,
    PackDownloader? packDownloader,
    String? engineContentSha,
    Map<String, Uint8List>? preloadedChunks,
    TamperPolicy tamperPolicy = TamperPolicy.download,
    bool allowArchiveSizeMismatch = false,
    File? fastPathCacheFile,
    int? manifestWireBytes,
    int? tocWireBytes,
    ProgressViewModel? progress,
    void Function(String step, dynamic details)? onStatus,
  }) {
    final effectiveProfile =
        profile ??
        _profile ??
        ProjectProfile.detectForManifest(targetManifest, targetDir: targetDir);
    final session = _UpgradeSession(
      engine: this,
      targetDir: targetDir,
      rawTargetManifest: targetManifest,
      rawSourceManifest: sourceManifest,
      effectiveFilter: filter,
      effectiveProfile: effectiveProfile,
      serverUrl: serverUrl,
      packUrl: packUrl,
      localPackFile: localPackFile,
      packDownloader: packDownloader,
      engineContentSha: engineContentSha,
      preloadedChunks: preloadedChunks,
      tamperPolicy: tamperPolicy,
      allowArchiveSizeMismatch: allowArchiveSizeMismatch,
      fastPathCacheFile: fastPathCacheFile,
      manifestWireBytes: manifestWireBytes,
      tocWireBytes: tocWireBytes,
      vm: progress ?? this.progress,
      onStatus: onStatus,
    );
    return session.run();
  }

  /// Returns `true` if [targetChild] inside an archive is unchanged relative to [sourceChild].
  static bool isArchiveChildUnchanged(
    ManifestArtifact? sourceChild,
    ManifestArtifact targetChild,
  ) {
    if (sourceChild == null) return false;
    return sourceChild.finalSize == targetChild.finalSize &&
        sourceChild.finalHash == targetChild.finalHash &&
        sourceChild.route == targetChild.route &&
        (sourceChild.mode ?? ArchiveEntry.kDefaultPosixMode) ==
            (targetChild.mode ?? ArchiveEntry.kDefaultPosixMode);
  }

  /// Returns `true` if [existing] is a valid, unmodified local ZIP/JAR archive
  /// matching [sourceArt] in `sourceManifest`, allowing unchanged members to be
  /// copied directly as raw compressed streams without decompression or re-compression.
  static bool isLocalArchiveCleanForPassthrough({
    required File? existing,
    required ManifestArtifact? sourceArt,
    FastPathCache? fastCache,
  }) {
    if (existing == null || sourceArt == null || !existing.existsSync()) {
      return false;
    }
    if (!ArchiveUtil.isArchive(sourceArt.path)) {
      return false;
    }
    final actualLen = existing.lengthSync();
    if (actualLen != sourceArt.finalSize) {
      return _matchesCachedRerolledArchive(
        existing: existing,
        path: sourceArt.path,
        actualLen: actualLen,
        fastCache: fastCache,
      );
    }
    if (fastCache != null) {
      return fastCache.isFileUnchanged(
        relativePath: sourceArt.path,
        expectedSize: sourceArt.finalSize,
        expectedHash: sourceArt.finalHash,
        file: existing,
      );
    }
    final actualSha = CryptoFfi.computeSha256(existing.readAsBytesSync());
    return actualSha == sourceArt.finalHash ||
        cleanHashPrefix(actualSha) == cleanHashPrefix(sourceArt.finalHash);
  }

  static bool _matchesCachedRerolledArchive({
    required File existing,
    required String path,
    required int actualLen,
    required FastPathCache? fastCache,
  }) {
    final cached = fastCache?.getEntry(path);
    if (cached == null ||
        cached.size != actualLen ||
        cached.sha256 == null ||
        cached.sha256!.isEmpty) {
      return false;
    }
    return fastCache!.isFileUnchanged(
      relativePath: path,
      expectedSize: cached.size,
      expectedHash: cached.sha256!,
      file: existing,
    );
  }

  Future<void> _buildLocalChunkIndex({
    required Directory targetDir,
    required Map<String, File> existingFiles,
    ReleaseManifest? sourceManifest,
    ReleaseManifest? targetManifest,
    List<ManifestArtifact>? artifactsToUpdate,
    required Map<String, LocalChunkSlice> localChunkIndex,
    required Map<String, Uint8List> localMemoryChunks,
    Map<String, OffHeapChunkRef>? localOffHeapChunks,
    Map<String, Uint8List>? preloadedChunks,
    required List<String> warnings,
    Set<String>? warningSet,
    FastPathCache? fastCache,
    Set<String>? preservedPaths,
    Set<String>? tamperedKeptPaths,
    ArtifactClassifier? classifier,
    FastCdcConfig? localFastCdc,
    ProgressViewModel? progress,
  }) {
    final indexer = _LocalDonorIndexer(
      existingFiles: existingFiles,
      sourceManifest: sourceManifest,
      targetManifest: targetManifest,
      artifactsToUpdate: artifactsToUpdate,
      localChunkIndex: CanonicalHashMap<LocalChunkSlice>(localChunkIndex),
      localMemoryChunks: CanonicalHashMap<Uint8List>(localMemoryChunks),
      localOffHeapChunks: localOffHeapChunks != null
          ? CanonicalHashMap<OffHeapChunkRef>(localOffHeapChunks)
          : null,
      preloadedChunks: CanonicalHashMap<Uint8List>.from(preloadedChunks),
      warnings: warnings,
      warningSet: warningSet,
      fastCache: fastCache,
      preservedPaths: preservedPaths,
      tamperedKeptPaths: tamperedKeptPaths,
      classifier: classifier ?? profile.classifier,
      progress: progress,
      tracer: tracer,
      localFastCdc: localFastCdc,
    );
    return indexer.buildIndex();
  }

  void _sweepStaleTempFiles(
    Directory dir, {
    int? prefixLength,
    PathFilter? diskFilter,
  }) {
    if (!dir.existsSync()) return;
    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      if (!_shouldSweepTempFile(entity, prefixLength, diskFilter)) continue;
      _tryDeleteStaleTempFile(entity);
    }
  }

  static bool _shouldSweepTempFile(
    File file,
    int? prefixLength,
    PathFilter? diskFilter,
  ) {
    final bName = p.basename(file.path);
    if (!_isEngineTempOrTombstoneName(bName)) return false;
    if (prefixLength != null &&
        diskFilter != null &&
        file.path.length >= prefixLength) {
      final rel = file.path.substring(prefixLength).replaceAll('\\', '/');
      if (!diskFilter.isAllowed(rel, isDirectory: false)) return false;
    }
    return true;
  }

  static void _tryDeleteStaleTempFile(File file) {
    try {
      if (!Platform.isWindows) {
        try {
          PosixFfi.chmod(file.path, 0x1C0);
        } catch (_) {}
      }
      file.deleteSync();
    } catch (_) {}
  }

  void _deleteEmptyDirs(
    Directory dir, {
    Set<String>? preservedDirs,
    int? prefixLength,
    PathFilter? diskFilter,
  }) {
    if (!dir.existsSync()) return;
    for (final entity in dir.listSync(recursive: false, followLinks: false)) {
      if (entity is! Directory) continue;
      if (!_isDirAllowedByFilter(entity, prefixLength, diskFilter)) continue;
      _deleteEmptyDirs(
        entity,
        preservedDirs: preservedDirs,
        prefixLength: prefixLength,
        diskFilter: diskFilter,
      );
      _tryRemoveEmptyDirIfUnpreserved(entity, preservedDirs, prefixLength);
    }
  }

  static bool _isDirAllowedByFilter(
    Directory dir,
    int? prefixLength,
    PathFilter? diskFilter,
  ) {
    if (prefixLength == null || diskFilter == null) return true;
    final rel = dir.path.substring(prefixLength).replaceAll('\\', '/');
    return diskFilter.isAllowed(rel, isDirectory: true);
  }

  static void _tryRemoveEmptyDirIfUnpreserved(
    Directory dir,
    Set<String>? preservedDirs,
    int? prefixLength,
  ) {
    if (!dir.existsSync() || dir.listSync(followLinks: false).isNotEmpty) {
      return;
    }
    if (prefixLength != null && preservedDirs != null) {
      final rel = dir.path.substring(prefixLength).replaceAll('\\', '/');
      if (preservedDirs.contains(rel)) return;
    }
    try {
      dir.deleteSync();
    } catch (_) {}
  }
}

class _UpgradeSession {
  final ZeroCasEngine engine;
  final Directory targetDir;
  final ReleaseManifest rawTargetManifest;
  final ReleaseManifest? rawSourceManifest;
  final ComponentFilter? effectiveFilter;
  final ProjectProfile effectiveProfile;
  final Uri? serverUrl;
  final String? packUrl;
  final File? localPackFile;
  final PackDownloader? packDownloader;
  final String? engineContentSha;
  final Map<String, Uint8List>? preloadedChunks;
  final TamperPolicy tamperPolicy;
  final bool allowArchiveSizeMismatch;
  final File? fastPathCacheFile;
  final ProgressViewModel? vm;
  final void Function(String step, dynamic details)? onStatus;

  late final clientHooks = effectiveProfile.clientHooks;
  late final ArtifactClassifier classifier = effectiveProfile.classifier;
  late final ReleaseManifest effectiveTargetManifest = clientHooks
      .normalizeManifestForFilter(rawTargetManifest, effectiveFilter);
  late final TraceRecorder trace = engine.tracer ?? TraceRecorder.instance;
  late final Set<String> internalMetadataNames =
      clientHooks.internalMetadataFilenames;
  late final PathFilter diskFilter = clientHooks.defaultPathFilter.merge(
    effectiveFilter?.pathFilter,
  );
  late final int prefixLength = targetDir.path.endsWith(Platform.pathSeparator)
      ? targetDir.path.length
      : targetDir.path.length + 1;
  late final File cacheFile =
      fastPathCacheFile ?? File(p.join(targetDir.path, '.fast_cache.fb'));
  late final FastPathCache fastCache;

  final Stopwatch sw = clock.stopwatch()..start();
  final List<String> warnings = <String>[];
  final Set<String> _warningSet = <String>{};
  final List<String> errors = <String>[];
  final Map<String, FileSystemEntity> existingEntities = {};
  final Map<String, File> existingFiles = {};
  final Set<String> preservedPaths = <String>{};
  final Set<String> tamperedKeptPaths = <String>{};
  final Set<String> tamperedKeptFilePaths = <String>{};
  final List<ManifestArtifact> artifactsToUpdate = <ManifestArtifact>[];
  late final _ManifestArtifactIndex sourceIndex = _indexManifestByPath(
    effectiveSourceManifest,
  );
  late final _ManifestArtifactIndex targetIndex = _indexManifestByPath(
    effectiveTargetManifest,
  );
  late final Map<String, ManifestArtifact> sourceTopLevelByPath =
      sourceIndex.topLevelByPath;
  late final List<ManifestArtifact> topLevelArtifacts = effectiveTargetManifest
      .artifacts
      .where((a) => !isArchivePath(a.path))
      .toList();
  late final Set<String> allTargetTopLevelPaths = topLevelArtifacts
      .map((a) => a.path)
      .toSet();

  late final CanonicalHashMap<Uint8List> inMemoryChunks =
      CanonicalHashMap<Uint8List>.from(preloadedChunks);
  final CanonicalHashMap<OffHeapChunkRef> inMemoryOffHeapChunks =
      CanonicalHashMap<OffHeapChunkRef>.empty();
  final CanonicalHashMap<LocalChunkSlice> localChunkIndex =
      CanonicalHashMap<LocalChunkSlice>.empty();
  final CanonicalHashMap<Uint8List> localMemoryChunks =
      CanonicalHashMap<Uint8List>.empty();
  final CanonicalHashMap<OffHeapChunkRef> localOffHeapChunks =
      CanonicalHashMap<OffHeapChunkRef>.empty();
  final Set<String> missingHashes = <String>{};
  final CanonicalHashMap<ChunkCategory> chunkCategoryMap =
      CanonicalHashMap<ChunkCategory>.empty();
  final Set<String> trackedDownloadedHashes = <String>{};
  final Map<String, ({int size, String? sha256})> assembledArtifactOverrides =
      {};

  String? priorSourceRelease;
  String? priorEngineRevision;
  ReleaseManifest? effectiveSourceManifest;
  bool effectiveAllowArchiveSizeMismatch = false;

  /// FastCDC config of the chunk coordinates the client knew for its local
  /// files before this upgrade (see [_validateFastCacheFastCdc]).
  FastCdcConfig localFastCdc = const FastCdcConfig();

  int localSlicesUsed = 0;
  int localSlicesReusedBytes = 0;
  int downloadedChunksCount = 0;
  int downloadedBytesCount = 0;
  int deltaChunksCount = 0;
  int deltaChunksWire = 0;
  int deltaChunksUncompressed = 0;
  int pointerTablesCount = 0;
  int pointerTablesWire = 0;
  int pointerTablesUncompressed = 0;
  int debugBlobsCount = 0;
  int debugBlobsWire = 0;
  int debugBlobsUncompressed = 0;
  int effectiveManifestWireBytes;
  int effectiveTocWireBytes;
  int updatedCount = 0;
  int bytesWritten = 0;
  int deletedCount = 0;

  _UpgradeSession({
    required this.engine,
    required this.targetDir,
    required this.rawTargetManifest,
    required this.rawSourceManifest,
    required this.effectiveFilter,
    required this.effectiveProfile,
    required this.serverUrl,
    required this.packUrl,
    required this.localPackFile,
    required this.packDownloader,
    required this.engineContentSha,
    required this.preloadedChunks,
    required this.tamperPolicy,
    required this.allowArchiveSizeMismatch,
    required this.fastPathCacheFile,
    required int? manifestWireBytes,
    required int? tocWireBytes,
    required this.vm,
    required this.onStatus,
  }) : effectiveManifestWireBytes = manifestWireBytes ?? 0,
       effectiveTocWireBytes = tocWireBytes ?? 0;

  Future<InPlaceUpgradeResult> run() async {
    trace.begin(
      'zero_cas_upgrade',
      category: 'upgrade',
      args: {
        'version': effectiveTargetManifest.releaseId,
        'profile': effectiveProfile.id,
      },
    );

    _capturePriorReleaseState();
    _ensureTargetDirReady();
    final lock = engine._acquireUpgradeLock(
      targetDir,
      profile: effectiveProfile,
    );
    try {
      fastCache = FastPathCache.loadFromFile(cacheFile);
      trace.traceSync(
        'sweep_stale_temp_files',
        () => engine._sweepStaleTempFiles(
          targetDir,
          prefixLength: prefixLength,
          diskFilter: diskFilter,
        ),
        category: 'fs',
      );
      _resolveSourceManifestAndConfig();
      trace.traceSync(
        'discover_existing_files',
        _discoverExistingFiles,
        category: 'fs',
      );
      _runFastStatScan();

      try {
        if (artifactsToUpdate.isNotEmpty) {
          await _executeUpdatePipeline();
        }
        _cleanupObsoleteFilesStep();
        await _commitSentinelStep();
      } finally {
        _freeRemainingOffHeapChunks();
      }

      await _finalizeAndPersistMetadata();
      vm?.finishPhase(
        message:
            'In-place upgrade to ${effectiveTargetManifest.releaseId} complete',
      );
      sw.stop();
      trace.end('zero_cas_upgrade', category: 'upgrade');
      return await _buildUpgradeResult();
    } finally {
      ZeroCasEngine._releaseUpgradeLock(lock);
    }
  }

  void _capturePriorReleaseState() {
    if (!targetDir.existsSync()) return;
    final dotVerFile = File(p.join(targetDir.path, '.version'));
    if (dotVerFile.existsSync()) {
      try {
        final v = dotVerFile.readAsStringSync().trim();
        if (v.isNotEmpty) priorSourceRelease = v;
      } catch (_) {}
    }
    if (priorSourceRelease == null) {
      final compState = ComponentStateManager.load(targetDir);
      if (compState != null && compState.installedVersion.isNotEmpty) {
        priorSourceRelease = compState.installedVersion;
      }
    }
    priorEngineRevision = clientHooks.readInstalledEngineRevision(targetDir);
  }

  void _ensureTargetDirReady() {
    if (!targetDir.existsSync()) {
      targetDir.createSync(recursive: true);
    } else if (!Platform.isWindows) {
      try {
        PosixFfi.chmod(targetDir.path, 0x1ED);
      } catch (_) {}
    }
  }

  void _resolveSourceManifestAndConfig() {
    var resolved = rawSourceManifest ?? _discoverLocalSourceManifest();
    if (resolved != null) {
      final sourceFilter = effectiveFilter == null
          ? null
          : ComponentFilter.all().copyWith(
              hostOs: effectiveFilter!.hostOs,
              hostArch: effectiveFilter!.hostArch,
            );
      resolved = clientHooks.normalizeManifestForFilter(resolved, sourceFilter);
      priorSourceRelease ??= resolved.releaseId;
      priorEngineRevision ??= resolved.engineRevision;
    }
    effectiveSourceManifest = resolved;
    _validateFastCacheFastCdc(resolved);

    final targetVer =
        effectiveTargetManifest.infoBlock[BuildInfoBlock.kLibdeflateVersion];
    final sourceVer =
        effectiveSourceManifest?.infoBlock[BuildInfoBlock.kLibdeflateVersion];
    final hasMismatch =
        !LibdeflateFfi.isAvailable ||
        _isDifferentLibdeflate(targetVer) ||
        _isDifferentLibdeflate(sourceVer);
    effectiveAllowArchiveSizeMismatch = allowArchiveSizeMismatch || hasMismatch;
  }

  /// Keeps `.fast_cache.fb` chunk coordinates only when they were computed
  /// with the target FastCDC config, stamps the cache with that config, and
  /// preloads [source] coordinates only when [source] used the same config.
  ///
  /// Caches written before the stamp existed only ever held coordinates for
  /// the production defaults, so they are treated as default-config caches.
  /// [localFastCdc] is resolved before the stamp is overwritten: without a
  /// source manifest, the stamp is the only record of the local config.
  void _validateFastCacheFastCdc(ReleaseManifest? source) {
    final targetFastCdc = _LocalDonorIndexer.resolveTargetFastCdc(
      effectiveTargetManifest,
      source,
    );
    localFastCdc = _LocalDonorIndexer.resolveLocalFastCdc(source, fastCache);
    final cachedFastCdc = fastCache.fastCdcConfig ?? const FastCdcConfig();
    if (cachedFastCdc != targetFastCdc) {
      fastCache.clearChunkCoordinates();
    }
    fastCache.fastCdcConfig = targetFastCdc;
    if (source != null) {
      fastCache.preloadFromManifest(
        source,
        includeChunkCoords:
            FastCdcConfig.fromInfoBlock(source.infoBlock) == targetFastCdc,
      );
    }
  }

  static bool _isDifferentLibdeflate(String? version) =>
      version != null && version.isNotEmpty && version != LibdeflateFfi.version;

  ReleaseManifest? _discoverLocalSourceManifest() {
    final fbZstManifest = File(
      p.join(targetDir.path, '.version_manifest.fb.zst'),
    );
    if (fbZstManifest.existsSync()) {
      try {
        return ManifestFlatBuffer.deserialize(
          TriPathDispatcher.decompressZstd(fbZstManifest.readAsBytesSync()),
        );
      } catch (_) {}
    }
    final fbManifest = File(p.join(targetDir.path, '.version_manifest.fb'));
    if (fbManifest.existsSync()) {
      try {
        return ManifestFlatBuffer.deserialize(fbManifest.readAsBytesSync());
      } catch (_) {}
    }
    return null;
  }

  void _discoverExistingFiles() {
    for (final entity in targetDir.listSync(
      recursive: true,
      followLinks: false,
    )) {
      final rel = entity.path.substring(prefixLength).replaceAll('\\', '/');
      if (_shouldIgnoreDiscoveredEntity(rel, entity)) continue;
      existingEntities[rel] = entity;
      if (entity is File) {
        existingFiles[rel] = entity;
      }
    }
  }

  bool _shouldIgnoreDiscoveredEntity(String rel, FileSystemEntity entity) =>
      rel == ZeroCasEngine._kUpgradeLockFileName ||
      effectiveProfile.clientHooks.upgradeLockFileSet.contains(rel) ||
      ZeroCasEngine._hasTempOrTombstoneSegment(rel) ||
      internalMetadataNames.contains(rel) ||
      !diskFilter.isAllowed(rel, isDirectory: entity is Directory);

  void _runFastStatScan() {
    vm?.startPhase('Fast-Stat Scan', totalItems: topLevelArtifacts.length);
    onStatus?.call(
      'stat_scan',
      'Scanning local filesystem for preserved files...',
    );
    trace.traceSync('fast_stat_scan', () {
      for (final artifact in topLevelArtifacts) {
        _scanSingleArtifact(artifact);
      }
      _scanObsoleteTamperedEntities();
    }, category: 'scan');

    final msg =
        'Preserved ${preservedPaths.length} of ${topLevelArtifacts.length} files in place (0 B I/O)';
    onStatus?.call('stat_scan_complete', msg);
    vm?.log(msg);
  }

  void _scanSingleArtifact(ManifestArtifact artifact) {
    final RoutingType route;
    final String? symlinkTarget;
    final String safeDestPath;
    try {
      route = artifact.route;
      symlinkTarget = route == RoutingType.symlink
          ? resolveSymlinkTarget(
              path: artifact.path,
              finalHash: artifact.finalHash,
              blobHash: artifact.blob?.blobHash,
            )
          : null;
      safeDestPath = sanitizeRelativePath(
        targetDir.path,
        artifact.path,
        symlinkTarget: symlinkTarget,
      );
    } catch (e) {
      errors.add('${artifact.path}: $e');
      return;
    }

    switch (route) {
      case RoutingType.dir:
        _scanDirArtifact(artifact, safeDestPath);
      case RoutingType.symlink:
        _scanSymlinkArtifact(artifact, safeDestPath, symlinkTarget!);
      case RoutingType.cdc ||
          RoutingType.normalizedCdc ||
          RoutingType.blob ||
          RoutingType.archive:
        _scanRegularFileArtifact(artifact);
    }
  }

  void _scanDirArtifact(ManifestArtifact artifact, String safeDestPath) {
    final destDir = Directory(safeDestPath);
    if (destDir.existsSync()) {
      preservedPaths.add(artifact.path);
      if (artifact.mode != null && !Platform.isWindows) {
        try {
          PosixFfi.chmod(destDir.path, artifact.mode! & 0x1FF);
        } catch (_) {}
      }
    } else {
      artifactsToUpdate.add(artifact);
    }
    vm?.incrementItems(1, 0, artifact.path);
  }

  void _addWarning(String msg) {
    if (_warningSet.add(msg)) {
      warnings.add(msg);
      vm?.log(msg);
    }
  }

  void _keepTamperedArtifact(String relPath, String diskPath) {
    _addWarning(
      '⚠️ Local file $diskPath modified; keeping local modifications (--on-tamper=keep)',
    );
    preservedPaths.add(relPath);
    tamperedKeptPaths.add(relPath);
    tamperedKeptFilePaths.add(diskPath);
  }

  void _keepTamperedObsoleteEntity(String relPath, String diskPath) {
    _addWarning(
      '⚠️ Local file $diskPath modified; keeping local modifications (--on-tamper=keep)',
    );
    tamperedKeptPaths.add(relPath);
    tamperedKeptFilePaths.add(diskPath);
  }

  void _scanObsoleteTamperedEntities() {
    if (tamperPolicy != TamperPolicy.keep || effectiveSourceManifest == null) {
      return;
    }
    final isCacheOnly = effectiveFilter?.cacheOnly == true;
    for (final entry in existingEntities.entries) {
      if (_shouldKeepExistingEntity(entry.key, isCacheOnly)) continue;
      if (_isObsoleteEntityTamperedAgainstSource(entry.key, entry.value)) {
        _keepTamperedObsoleteEntity(entry.key, entry.value.path);
      }
    }
  }

  void _scanSymlinkArtifact(
    ManifestArtifact artifact,
    String linkPath,
    String expectedTarget,
  ) {
    final currentTarget = _readLinkTargetOrNull(linkPath);
    if (currentTarget == expectedTarget) {
      preservedPaths.add(artifact.path);
    } else if (tamperPolicy == TamperPolicy.keep &&
        _isSymlinkTamperedAgainstSource(
          artifact.path,
          linkPath,
          currentTarget,
        )) {
      _keepTamperedArtifact(artifact.path, linkPath);
    } else {
      artifactsToUpdate.add(artifact);
    }
    vm?.incrementItems(1, expectedTarget.length, artifact.path);
  }

  static String? _readLinkTargetOrNull(String linkPath) {
    if (!FileSystemEntity.isLinkSync(linkPath)) return null;
    try {
      return Link(linkPath).targetSync();
    } catch (_) {
      return null;
    }
  }

  bool _isSymlinkTamperedAgainstSource(
    String relPath,
    String linkPath,
    String? currentTarget,
  ) {
    if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return false;
    }
    final sourceArt = sourceTopLevelByPath[relPath];
    if (sourceArt == null) return effectiveSourceManifest != null;
    if (sourceArt.route != RoutingType.symlink) {
      final file = existingFiles[relPath];
      return file == null ||
          _isFileTamperedAgainstSourceArtifact(sourceArt, file);
    }
    final sourceTarget = resolveSymlinkTarget(
      path: sourceArt.path,
      finalHash: sourceArt.finalHash,
      blobHash: sourceArt.blob?.blobHash,
    );
    return currentTarget != sourceTarget;
  }

  bool _isFileTamperedAgainstSourceArtifact(
    ManifestArtifact sourceArt,
    File existing,
  ) {
    if (sourceArt.route == RoutingType.archive) {
      return !ZeroCasEngine.isLocalArchiveCleanForPassthrough(
        existing: existing,
        sourceArt: sourceArt,
        fastCache: fastCache,
      );
    }
    return !fastCache.isFileUnchanged(
      relativePath: sourceArt.path,
      expectedSize: sourceArt.finalSize,
      expectedHash: sourceArt.finalHash,
      file: existing,
    );
  }

  bool _isLocallyTamperedAgainstSource(
    ManifestArtifact targetArt,
    File existing,
  ) {
    final sourceArt = sourceTopLevelByPath[targetArt.path];
    if (sourceArt == null) return effectiveSourceManifest != null;
    if (sourceArt.route == RoutingType.symlink) return true;
    return _isFileTamperedAgainstSourceArtifact(sourceArt, existing);
  }

  bool _isRegularTargetTamperedOnDisk(
    ManifestArtifact artifact,
    File? existing,
  ) {
    if (existing != null) {
      return _isLocallyTamperedAgainstSource(artifact, existing);
    }
    final entity = existingEntities[artifact.path];
    return entity is Link && effectiveSourceManifest != null;
  }

  void _scanRegularFileArtifact(ManifestArtifact artifact) {
    final existing = existingFiles[artifact.path];
    if (existing != null &&
        fastCache.isFileUnchanged(
          relativePath: artifact.path,
          expectedSize: artifact.finalSize,
          expectedHash: artifact.finalHash,
          file: existing,
          trustManifestPreload: true,
        )) {
      preservedPaths.add(artifact.path);
      if (artifact.mode != null && !Platform.isWindows) {
        PosixFfi.chmod(existing.path, artifact.mode! & 0x1FF);
      }
    } else if (tamperPolicy == TamperPolicy.keep &&
        _isRegularTargetTamperedOnDisk(artifact, existing)) {
      final diskPath = existing?.path ?? existingEntities[artifact.path]!.path;
      _keepTamperedArtifact(artifact.path, diskPath);
    } else {
      artifactsToUpdate.add(artifact);
    }
    vm?.incrementItems(1, artifact.finalSize, artifact.path);
  }

  Future<void> _executeUpdatePipeline() async {
    await _runLocalIndexingStep();
    _runDeltaResolutionStep();
    _releaseUnusedLocalOffHeapChunks();
    if (missingHashes.isNotEmpty) {
      await _fetchMissingChunksStep();
    }
    await _assembleNonSentinelStep();
  }

  Future<void> _runLocalIndexingStep() async {
    final totalIndexItems = effectiveSourceManifest != null
        ? effectiveSourceManifest!.artifacts
              .where(
                (a) =>
                    !isArchivePath(a.path) &&
                    existingFiles[a.path]?.existsSync() == true,
              )
              .length
        : existingFiles.values.where((f) => f.existsSync()).length;
    vm?.startPhase('Building Chunk Slicing Index', totalItems: totalIndexItems);
    onStatus?.call('indexing', 'Building local chunk offset slicing index...');
    await trace.traceAsync(
      'build_chunk_slicing_index',
      () => engine._buildLocalChunkIndex(
        targetDir: targetDir,
        existingFiles: existingFiles,
        sourceManifest: effectiveSourceManifest,
        targetManifest: effectiveTargetManifest,
        artifactsToUpdate: artifactsToUpdate,
        localChunkIndex: localChunkIndex,
        localMemoryChunks: localMemoryChunks,
        localOffHeapChunks: localOffHeapChunks,
        preloadedChunks: preloadedChunks,
        warnings: warnings,
        warningSet: _warningSet,
        fastCache: fastCache,
        preservedPaths: preservedPaths.difference(tamperedKeptPaths),
        tamperedKeptPaths: tamperedKeptPaths,
        classifier: classifier,
        localFastCdc: localFastCdc,
        progress: vm,
      ),
      category: 'indexing',
    );
  }

  void _runDeltaResolutionStep() {
    vm?.startPhase('Delta Resolution', totalItems: artifactsToUpdate.length);
    onStatus?.call('delta_resolution', 'Resolving delta requirements...');

    trace.traceSync('delta_resolution', () {
      for (final artifact in artifactsToUpdate) {
        _resolveArtifactDelta(artifact, sourceIndex, targetIndex);
        vm?.incrementItems(1, artifact.finalSize, artifact.path);
      }
    }, category: 'delta');
  }

  static _ManifestArtifactIndex _indexManifestByPath(ReleaseManifest? m) {
    final archiveChildren = <String, List<ManifestArtifact>>{};
    final topLevelByPath = <String, ManifestArtifact>{};
    final childrenByPath = <String, ManifestArtifact>{};
    if (m != null) {
      for (final a in m.artifacts) {
        if (isArchivePath(a.path)) {
          final archPath = decodeArchivePath(a.path).archivePath;
          (archiveChildren[archPath] ??= <ManifestArtifact>[]).add(a);
          childrenByPath[a.path] = a;
        } else {
          topLevelByPath[a.path] = a;
        }
      }
    }
    return (
      archiveChildren: archiveChildren,
      topLevelByPath: topLevelByPath,
      childrenByPath: childrenByPath,
    );
  }

  void _resolveArtifactDelta(
    ManifestArtifact artifact,
    _ManifestArtifactIndex sourceIndex,
    _ManifestArtifactIndex targetIndex,
  ) {
    switch (artifact.route) {
      case RoutingType.cdc:
        _requireChunks(artifact.chunks, ChunkCategory.deltaChunk);
      case RoutingType.normalizedCdc:
        _requireChunks(artifact.chunks, ChunkCategory.deltaChunk);
        _requireNormalization(artifact.normalization);
      case RoutingType.blob:
        _requireHash(artifact.blob?.blobHash, ChunkCategory.debugBlob);
      case RoutingType.archive:
        _resolveArchiveDelta(artifact, sourceIndex, targetIndex);
      case RoutingType.dir || RoutingType.symlink:
        break;
    }
  }

  void _resolveArchiveDelta(
    ManifestArtifact artifact,
    _ManifestArtifactIndex sourceIndex,
    _ManifestArtifactIndex targetIndex,
  ) {
    final archiveClean = ZeroCasEngine.isLocalArchiveCleanForPassthrough(
      existing: existingFiles[artifact.path],
      sourceArt: sourceIndex.topLevelByPath[artifact.path],
      fastCache: fastCache,
    );
    final childArtifacts =
        targetIndex.archiveChildren[artifact.path] ??
        const <ManifestArtifact>[];
    for (final child in childArtifacts) {
      if (archiveClean &&
          ZeroCasEngine.isArchiveChildUnchanged(
            sourceIndex.childrenByPath[child.path],
            child,
          )) {
        final sliceCount = (child.chunks != null && child.chunks!.isNotEmpty)
            ? child.chunks!.length
            : 1;
        localSlicesUsed += sliceCount;
        localSlicesReusedBytes += child.finalSize;
        continue;
      }
      _requireChunks(child.chunks, ChunkCategory.deltaChunk);
      _requireNormalization(child.normalization);
      _requireHash(child.blob?.blobHash, ChunkCategory.debugBlob);
    }
  }

  void _requireChunks(List<ManifestChunk>? chunks, ChunkCategory category) {
    if (chunks == null) return;
    for (final chunk in chunks) {
      _requireHash(chunk.hash, category);
    }
  }

  void _requireNormalization(NormalizationMetadata? norm) {
    if (norm == null) return;
    if (norm.refsChunks != null && norm.refsChunks!.isNotEmpty) {
      _requireChunks(norm.refsChunks, ChunkCategory.pointerTable);
    } else if (norm.refsHash.isNotEmpty) {
      _requireHash(norm.refsHash, ChunkCategory.pointerTable);
    }
  }

  void _requireHash(String? hash, ChunkCategory category) {
    if (hash == null || hash.isEmpty) return;
    chunkCategoryMap.putCanonical(hash, category);
    if (inMemoryOffHeapChunks.containsCanonical(hash) ||
        inMemoryChunks.containsCanonical(hash)) {
      return;
    }
    final localRef = localOffHeapChunks.getCanonical(hash);
    if (localRef != null) {
      inMemoryOffHeapChunks.putOffHeap(hash, localRef);
      localSlicesUsed++;
      localSlicesReusedBytes += localRef.length;
      return;
    }
    final localBytes =
        localMemoryChunks.getCanonical(hash) ?? _trySliceLocalChunk(hash);
    if (localBytes != null) {
      final buf = OffHeapBuffer.fromBytes(localBytes);
      inMemoryOffHeapChunks.putOffHeap(
        hash,
        OffHeapChunkRef(buf.address, buf.length),
      );
      localSlicesUsed++;
      localSlicesReusedBytes += localBytes.length;
    } else {
      missingHashes.add(hash);
    }
  }

  Uint8List? _trySliceLocalChunk(String chunkHashHex) {
    final sliceInfo = localChunkIndex.getCanonical(chunkHashHex);
    if (sliceInfo == null) return null;
    final bytes = _readDonorSliceBytes(sliceInfo);
    if (bytes == null) return null;

    if (_matchesChunkDigest(bytes, chunkHashHex)) {
      return bytes;
    }
    if (!tamperedKeptFilePaths.contains(sliceInfo.filePath)) {
      _addWarning(
        '⚠️ Local file ${sliceInfo.filePath} modified; fetching clean chunk delta from CDN',
      );
    }
    return null;
  }

  static Uint8List? _readDonorSliceBytes(LocalChunkSlice sliceInfo) {
    final file = File(sliceInfo.filePath);
    if (!file.existsSync()) return null;
    try {
      final raf = file.openSync(mode: FileMode.read);
      try {
        raf.setPositionSync(sliceInfo.offset);
        final bytes = raf.readSync(sliceInfo.size);
        return bytes.length == sliceInfo.size ? bytes : null;
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      return null;
    }
  }

  static bool _matchesChunkDigest(Uint8List bytes, String chunkHashHex) {
    final rawHash = cleanHashPrefix(chunkHashHex);
    if (xxh3_128(bytes).toHex() == rawHash) return true;
    final sha = CryptoFfi.computeSha256(bytes);
    return sha == chunkHashHex || sha == 'sha256:$chunkHashHex';
  }

  void _releaseUnusedLocalOffHeapChunks() {
    final retainedAddresses = inMemoryOffHeapChunks.values
        .map((r) => r.address)
        .toSet();
    final freed = <int>{};
    for (final ref in localOffHeapChunks.values) {
      if (ref.address != 0 &&
          !retainedAddresses.contains(ref.address) &&
          freed.add(ref.address)) {
        ref.free();
      }
    }
    localOffHeapChunks.clear();
    localMemoryChunks.clear();
  }

  void _freeRemainingOffHeapChunks() {
    final freed = <int>{};
    for (final ref in inMemoryOffHeapChunks.values) {
      if (ref.address != 0 && freed.add(ref.address)) {
        ref.free();
      }
    }
    inMemoryOffHeapChunks.clear();
    for (final ref in localOffHeapChunks.values) {
      if (ref.address != 0 && freed.add(ref.address)) {
        ref.free();
      }
    }
    localOffHeapChunks.clear();
  }

  void _trackDownloaded(String hash, int wire, int uncompressed) {
    final clean = cleanHashPrefix(hash);
    if (!trackedDownloadedHashes.add(clean)) return;
    final cat = chunkCategoryMap.getCanonical(hash) ?? ChunkCategory.deltaChunk;
    switch (cat) {
      case ChunkCategory.pointerTable:
        pointerTablesCount++;
        pointerTablesWire += wire;
        pointerTablesUncompressed += uncompressed;
      case ChunkCategory.debugBlob:
        debugBlobsCount++;
        debugBlobsWire += wire;
        debugBlobsUncompressed += uncompressed;
      case ChunkCategory.deltaChunk || ChunkCategory.other:
        deltaChunksCount++;
        deltaChunksWire += wire;
        deltaChunksUncompressed += uncompressed;
    }
  }

  Future<void> _fetchMissingChunksStep() async {
    vm?.startPhase(
      'Downloading Delta Chunks',
      totalItems: missingHashes.length,
    );
    onStatus?.call(
      'missing_download',
      'Streaming ${missingHashes.length} missing chunks into memory...',
    );

    final manifestChunkEntries = CanonicalHashMap<PackEntry>(
      effectiveTargetManifest.buildPackEntryIndex(),
    );

    await trace.traceAsync('fetch_missing_chunks', () async {
      final effectiveLocalPack = _resolveLocalPackFile();
      if (effectiveLocalPack != null) {
        await _fetchFromLocalPackfile(effectiveLocalPack, manifestChunkEntries);
      }
      if (missingHashes.isNotEmpty && serverUrl != null) {
        await _fetchFromRemoteServer(manifestChunkEntries);
      }
    }, category: 'download');
  }

  File? _resolveLocalPackFile() {
    if (localPackFile != null && localPackFile!.existsSync()) {
      return localPackFile;
    }
    final extraDirs = effectiveProfile.ingestHooks.extraScanDirectories;
    final candidates = <File>[
      if (packUrl != null && !packUrl!.startsWith('http')) ...[
        File(p.join(targetDir.path, packUrl!)),
        File(packUrl!),
      ],
      ..._packCandidatesForKey(rawTargetManifest.releaseId, extraDirs),
      if (engineContentSha != null && engineContentSha!.isNotEmpty)
        ..._packCandidatesForKey(engineContentSha!, extraDirs),
    ];
    for (final cand in candidates) {
      if (cand.existsSync()) return cand;
    }
    return null;
  }

  List<File> _packCandidatesForKey(String key, Iterable<String> extraDirs) {
    return <File>[
      File(p.join(targetDir.path, 'packs', '$key.pack')),
      File(p.join(targetDir.path, '$key.pack')),
      for (final extra in extraDirs) ...[
        File(
          p.joinAll([
            targetDir.path,
            ...extra.split('/'),
            'packs',
            '$key.pack',
          ]),
        ),
        File(p.joinAll([targetDir.path, ...extra.split('/'), '$key.pack'])),
      ],
    ];
  }

  Future<void> _fetchFromLocalPackfile(
    File packFile,
    CanonicalHashMap<PackEntry> manifestChunkEntries,
  ) async {
    final canUseZeroToc =
        missingHashes.every(manifestChunkEntries.containsCanonical) &&
        (effectiveTargetManifest.dictHash == null ||
            (effectiveTargetManifest.dictOffset != null &&
                effectiveTargetManifest.dictLength != null));
    final header = _loadLocalPackHeaderIfNeeded(packFile, canUseZeroToc);

    final raf = packFile.openSync(mode: FileMode.read);
    try {
      final packLen = raf.lengthSync();
      final zdict = _tryReadLocalPackZdict(raf, packLen, header);
      final jobs = _buildLocalPackJobs(
        raf,
        packLen,
        header,
        manifestChunkEntries,
        zdict,
      );
      if (jobs.isNotEmpty) {
        await _decompressLocalPackJobs(jobs, header, manifestChunkEntries);
      }
    } finally {
      raf.closeSync();
    }
  }

  PackfileHeader? _loadLocalPackHeaderIfNeeded(
    File packFile,
    bool canUseZeroToc,
  ) {
    if (canUseZeroToc && effectiveTargetManifest.infoBlock.isNotEmpty) {
      effectiveTocWireBytes = 0;
      return null;
    }
    final header = PackfileReader.readHeaderFromFileSync(packFile);
    if (!canUseZeroToc && effectiveTocWireBytes == 0) {
      effectiveTocWireBytes = header.compressedTocSize + 16;
    }
    final packLibdeflateVer =
        header.infoBlock[BuildInfoBlock.kLibdeflateVersion];
    if (!LibdeflateFfi.isAvailable ||
        _isDifferentLibdeflate(packLibdeflateVer)) {
      effectiveAllowArchiveSizeMismatch = true;
    }
    return header;
  }

  Uint8List? _tryReadLocalPackZdict(
    RandomAccessFile raf,
    int packLen,
    PackfileHeader? header,
  ) {
    PackEntry? dictEntry;
    if (effectiveTargetManifest.dictHash != null &&
        effectiveTargetManifest.dictOffset != null &&
        effectiveTargetManifest.dictLength != null) {
      final clean = cleanHashPrefix(effectiveTargetManifest.dictHash!);
      dictEntry = PackEntry(
        hashBlob: hexToBytes(clean),
        offset: effectiveTargetManifest.dictOffset!,
        length: effectiveTargetManifest.dictLength!,
      );
    } else if (header != null && header.hasZdict && header.entries.isNotEmpty) {
      dictEntry = header.entries.first;
    }
    if (dictEntry == null || !_isValidPackSlice(dictEntry, packLen)) {
      return null;
    }
    try {
      final zdict = PackfileReader.readChunkFromRafSync(raf, dictEntry);
      inMemoryChunks.putCanonical(dictEntry.hashHex, zdict);
      _trackDownloaded(dictEntry.hashHex, dictEntry.length, zdict.length);
      return zdict;
    } catch (_) {
      return null;
    }
  }

  static bool _isValidPackSlice(PackEntry entry, int packLen) =>
      entry.offset >= 0 &&
      entry.length >= 0 &&
      entry.offset + entry.length <= packLen;

  List<ChunkDecompressJob> _buildLocalPackJobs(
    RandomAccessFile raf,
    int packLen,
    PackfileHeader? header,
    CanonicalHashMap<PackEntry> manifestChunkEntries,
    Uint8List? zdict,
  ) {
    final jobs = <ChunkDecompressJob>[];
    final seenEntries = <String>{};
    for (final h in missingHashes.toList()) {
      final entry = manifestChunkEntries.getCanonical(h) ?? header?.getEntry(h);
      if (entry == null || !_isValidPackSlice(entry, packLen)) continue;
      if (!seenEntries.add(entry.hashHex)) continue;
      raf.setPositionSync(entry.offset);
      final compressedBytes = raf.readSync(entry.length);
      if (compressedBytes.length != entry.length) continue;
      jobs.add(
        ChunkDecompressJob(
          compressedData: compressedBytes,
          dict: zdict,
          expectedHash: entry.hashHex,
          returnOffHeap: true,
        ),
      );
    }
    return jobs;
  }

  Future<void> _decompressLocalPackJobs(
    List<ChunkDecompressJob> jobs,
    PackfileHeader? header,
    CanonicalHashMap<PackEntry> manifestChunkEntries,
  ) async {
    final pool = WorkerPool();
    final results = await pool.decompressChunksParallel(jobs);
    for (var i = 0; i < results.length; i++) {
      final res = results[i];
      if (!res.success) {
        res.offHeapRef?.free();
        continue;
      }
      try {
        final clean = cleanHashPrefix(res.hash);
        final entry =
            manifestChunkEntries.getCanonical(res.hash) ??
            header?.getEntry(res.hash);
        final int chunkLen;
        if (res.offHeapRef != null) {
          inMemoryOffHeapChunks.putOffHeap(res.hash, res.offHeapRef!);
          chunkLen = res.offHeapRef!.length;
        } else {
          inMemoryChunks.putCanonical(res.hash, res.data);
          chunkLen = res.data.length;
        }
        missingHashes.removeWhere((h) => cleanHashPrefix(h) == clean);
        downloadedChunksCount++;
        downloadedBytesCount += chunkLen;
        vm?.incrementItems(1, chunkLen, res.hash);
        if (entry != null) {
          _trackDownloaded(res.hash, entry.length, chunkLen);
        }
      } catch (_) {
        for (var j = i + 1; j < results.length; j++) {
          results[j].offHeapRef?.free();
        }
        rethrow;
      }
    }
  }

  Future<void> _fetchFromRemoteServer(
    CanonicalHashMap<PackEntry> manifestChunkEntries,
  ) async {
    final downloader = packDownloader ?? PackDownloader(tracer: engine.tracer);
    final isOwnedDownloader = packDownloader == null;
    try {
      final fetched = await downloader.downloadMissingChunksToMemory(
        serverUrl: serverUrl!,
        version: rawTargetManifest.releaseId,
        missingHashes: missingHashes,
        packUrl: packUrl,
        engineContentSha: engineContentSha,
        dictHash: rawTargetManifest.dictHash,
        chunkEntries: manifestChunkEntries,
        offHeapChunksOut: inMemoryOffHeapChunks,
        onProgress: (done, total) {
          vm?.update(completedItems: done, totalItems: total);
          onStatus?.call('download_progress', {'done': done, 'total': total});
        },
        onChunkDownloaded: (hash, wire, uncompressed) {
          _trackDownloaded(hash, wire, uncompressed);
          downloadedChunksCount++;
          downloadedBytesCount += uncompressed;
          vm?.incrementBytes(uncompressed, hash);
        },
      );
      for (final entry in fetched.entries) {
        inMemoryChunks.putCanonical(entry.key, entry.value);
      }
      final remotePackLibdeflateVer =
          downloader.lastPackHeaderInfoBlock[BuildInfoBlock.kLibdeflateVersion];
      if (!LibdeflateFfi.isAvailable ||
          _isDifferentLibdeflate(remotePackLibdeflateVer)) {
        effectiveAllowArchiveSizeMismatch = true;
      }
    } finally {
      if (isOwnedDownloader) {
        downloader.close();
      }
    }
  }

  Future<void> _assembleNonSentinelStep() async {
    final nonSentinelArtifacts = artifactsToUpdate
        .where((a) => !classifier.isSentinelPath(a.path))
        .toList();
    if (nonSentinelArtifacts.isEmpty) return;

    vm?.startPhase('Assembling Files', totalItems: nonSentinelArtifacts.length);
    onStatus?.call(
      'assembly',
      'Assembling ${nonSentinelArtifacts.length} artifacts to disk...',
    );

    final sentinelChunkHashes = _collectSentinelChunkHashes();
    final pool = WorkerPool();
    final assembleResults = await pool.assembleFilesParallel(
      targetDir: targetDir,
      artifactsToUpdate: nonSentinelArtifacts,
      targetManifest: effectiveTargetManifest,
      sourceManifest: effectiveSourceManifest,
      fastCache: fastCache,
      inMemoryChunks: inMemoryChunks,
      offHeapChunks: inMemoryOffHeapChunks,
      allowArchiveSizeMismatch: effectiveAllowArchiveSizeMismatch,
      evictFromInMemoryChunks: true,
      retainInMemoryChunkHashes: sentinelChunkHashes,
      progress: vm,
      tracer: trace,
    );
    _recordAssembleResults(assembleResults, errorEvent: 'assembly_error');
  }

  Set<String> _collectSentinelChunkHashes() {
    final hashes = <String>{};
    for (final sArt in artifactsToUpdate.where(
      (a) => classifier.isSentinelPath(a.path),
    )) {
      _addArtifactAllHashes(sArt, hashes);
    }
    return hashes;
  }

  void _addArtifactAllHashes(ManifestArtifact art, Set<String> out) {
    _addArtifactDirectHashes(art, out);
    if (art.route != RoutingType.archive) return;
    for (final child in effectiveTargetManifest.artifacts) {
      if (isArchivePath(child.path) &&
          decodeArchivePath(child.path).archivePath == art.path) {
        _addArtifactDirectHashes(child, out);
      }
    }
  }

  void _addArtifactDirectHashes(ManifestArtifact art, Set<String> out) {
    for (final c in art.chunks ?? const <ManifestChunk>[]) {
      out.add(cleanHashPrefix(c.hash));
    }
    final blobHash = art.blob?.blobHash ?? '';
    if (blobHash.isNotEmpty) out.add(cleanHashPrefix(blobHash));
    final norm = art.normalization;
    if (norm == null) return;
    if (norm.refsHash.isNotEmpty) out.add(cleanHashPrefix(norm.refsHash));
    for (final c in norm.refsChunks ?? const <ManifestChunk>[]) {
      out.add(cleanHashPrefix(c.hash));
    }
  }

  void _recordAssembleResults(
    List<FileAssembleResult> results, {
    required String errorEvent,
  }) {
    for (final res in results) {
      if (res.success) {
        fastCache.updateEntry(
          path: res.path,
          size: res.bytesWritten,
          xxh3Hex: res.xxh3Hex,
          sha256: res.sha256,
          mode: res.mode,
          mtimeUs: res.mtimeUs,
        );
        assembledArtifactOverrides[res.path] = (
          size: res.bytesWritten,
          sha256: res.sha256,
        );
        updatedCount++;
        bytesWritten += res.bytesWritten;
      } else {
        errors.add('${res.path}: ${res.error}');
        if (warnings.length < 20) {
          trace.instant(
            errorEvent,
            category: 'error',
            args: {'path': res.path, 'error': res.error ?? ''},
          );
        }
      }
    }
  }

  void _cleanupObsoleteFilesStep() {
    vm?.startPhase('Cleaning Up Obsolete Files', isIndeterminate: true);
    onStatus?.call('cleanup', 'Cleaning up obsolete files...');
    final isCacheOnly = effectiveFilter?.cacheOnly == true;
    trace.traceSync('cleanup_obsolete_files', () {
      for (final entry in existingEntities.entries) {
        if (_shouldKeepExistingEntity(entry.key, isCacheOnly)) continue;
        _deleteObsoleteEntity(entry.key, entry.value);
      }
      engine._sweepStaleTempFiles(
        targetDir,
        prefixLength: prefixLength,
        diskFilter: diskFilter,
      );
      _pruneEmptyDirectories(isCacheOnly);
    }, category: 'cleanup');
  }

  bool _isObsoleteEntityTamperedAgainstSource(
    String relPath,
    FileSystemEntity entity,
  ) {
    final sourceArt = sourceTopLevelByPath[relPath];
    if (sourceArt == null || sourceArt.route == RoutingType.dir) return false;
    if (sourceArt.route == RoutingType.symlink) {
      final currentTarget = _readLinkTargetOrNull(entity.path);
      final sourceTarget = resolveSymlinkTarget(
        path: sourceArt.path,
        finalHash: sourceArt.finalHash,
        blobHash: sourceArt.blob?.blobHash,
      );
      return currentTarget != sourceTarget;
    }
    if (entity is! File) return true;
    return _isFileTamperedAgainstSourceArtifact(sourceArt, entity);
  }

  bool _shouldKeepExistingEntity(String relPath, bool isCacheOnly) {
    if (tamperedKeptPaths.contains(relPath)) return true;
    if (isCacheOnly && !classifier.isCachePath(relPath)) return true;
    if (clientHooks.shouldPreserveGeneratedFile(
      relativePath: relPath,
      sourceManifest: effectiveSourceManifest,
      targetManifest: effectiveTargetManifest,
      artifactsToUpdate: artifactsToUpdate,
    )) {
      return true;
    }
    if (internalMetadataNames.contains(relPath) ||
        relPath == ZeroCasEngine._kUpgradeLockFileName ||
        effectiveProfile.clientHooks.upgradeLockFileSet.contains(relPath)) {
      return true;
    }
    return allTargetTopLevelPaths.contains(relPath);
  }

  void _deleteObsoleteEntity(String relPath, FileSystemEntity entity) {
    try {
      final isLink = entity is Link || FileSystemEntity.isLinkSync(entity.path);
      if (isLink) {
        Link(entity.path).deleteSync();
        deletedCount++;
        return;
      }
      if (entity is Directory || !entity.existsSync()) return;
      if (!Platform.isWindows) {
        try {
          PosixFfi.chmod(entity.path, 0x1C0);
        } catch (_) {}
      }
      entity.deleteSync();
      deletedCount++;
      fastCache.remove(relPath);
    } catch (e) {
      warnings.add('Failed to delete obsolete file $relPath: $e');
    }
  }

  void _pruneEmptyDirectories(bool isCacheOnly) {
    final preservedDirs = effectiveTargetManifest.artifacts
        .where((a) => a.route == RoutingType.dir)
        .map((a) => a.path)
        .toSet();
    final cleanupRoot = isCacheOnly
        ? clientHooks.resolveCacheOnlyCleanupRoot(targetDir)
        : targetDir;
    if (cleanupRoot != null && cleanupRoot.existsSync()) {
      engine._deleteEmptyDirs(
        cleanupRoot,
        preservedDirs: preservedDirs,
        prefixLength: prefixLength,
        diskFilter: diskFilter,
      );
    }
  }

  Future<void> _commitSentinelStep() async {
    final sentinelArtifacts = artifactsToUpdate
        .where((a) => classifier.isSentinelPath(a.path))
        .toList();
    if (sentinelArtifacts.isEmpty || errors.isNotEmpty) return;

    vm?.startPhase(
      'Committing Transaction Sentinel',
      totalItems: sentinelArtifacts.length,
    );
    onStatus?.call(
      'sentinel_commit',
      'Committing ${sentinelArtifacts.length} transaction sentinel files...',
    );

    final pool = WorkerPool();
    final sentinelResults = await pool.assembleFilesParallel(
      targetDir: targetDir,
      artifactsToUpdate: sentinelArtifacts,
      targetManifest: effectiveTargetManifest,
      inMemoryChunks: inMemoryChunks,
      offHeapChunks: inMemoryOffHeapChunks,
      allowArchiveSizeMismatch: effectiveAllowArchiveSizeMismatch,
      evictFromInMemoryChunks: true,
      progress: vm,
      tracer: trace,
    );
    _recordAssembleResults(sentinelResults, errorEvent: 'sentinel_error');
  }

  Future<void> _finalizeAndPersistMetadata() async {
    final allowedCachePaths = <String>{
      ...allTargetTopLevelPaths,
      ...tamperedKeptPaths,
    };
    if (errors.isEmpty) {
      await clientHooks.onPostSentinelCommit(
        targetDir: targetDir,
        sourceManifest: effectiveSourceManifest,
        targetManifest: effectiveTargetManifest,
        allTargetTopLevelPaths: allTargetTopLevelPaths,
        artifactsToUpdate: artifactsToUpdate,
        fastCache: fastCache,
        allowedCachePaths: allowedCachePaths,
        warnings: warnings,
        progress: vm,
        tracer: trace,
        onStatus: onStatus,
      );
    }

    trace.traceSync('save_fast_cache', () {
      fastCache.pruneAbsent(allowedCachePaths);
      fastCache.saveToFile(cacheFile);
      _persistVersionManifestAndDotVersion();
      _persistComponentState();
    }, category: 'cache');
  }

  void _persistVersionManifestAndDotVersion() {
    try {
      final manifestToSave = _buildPersistedTargetManifest();
      final fbBytes = ManifestFlatBuffer.serialize(manifestToSave);
      final legacyManifestFbFile = File(
        p.join(targetDir.path, '.version_manifest.fb'),
      );
      if (legacyManifestFbFile.existsSync()) {
        try {
          legacyManifestFbFile.deleteSync();
        } catch (_) {}
      }

      final manifestFbZstFile = File(
        p.join(targetDir.path, '.version_manifest.fb.zst'),
      );
      ZeroCasEngine._writeBytesAtomically(
        manifestFbZstFile,
        TriPathDispatcher.compressZstd(fbBytes, level: 3),
      );

      final versionFile = File(p.join(targetDir.path, '.version'));
      ZeroCasEngine._writeStringAtomically(
        versionFile,
        effectiveTargetManifest.releaseId,
      );
    } catch (_) {}
  }

  ManifestArtifact? _resolvePersistedArtifactOverride(ManifestArtifact art) {
    if (tamperedKeptPaths.contains(art.path)) {
      return sourceTopLevelByPath[art.path];
    }
    final override = assembledArtifactOverrides[art.path];
    if (override == null) return null;
    final newHash = (override.sha256 != null && override.sha256!.isNotEmpty)
        ? override.sha256!
        : art.finalHash;
    if (override.size == art.finalSize && newHash == art.finalHash) {
      return null;
    }
    return art.copyWith(finalSize: override.size, finalHash: newHash);
  }

  ReleaseManifest _buildPersistedTargetManifest() {
    if (assembledArtifactOverrides.isEmpty && tamperedKeptPaths.isEmpty) {
      return effectiveTargetManifest;
    }
    bool changed = false;
    final updatedArtifacts = effectiveTargetManifest.artifacts.map((art) {
      final updated = _resolvePersistedArtifactOverride(art);
      if (updated == null) return art;
      changed = true;
      return updated;
    }).toList();
    for (final keptPath in tamperedKeptPaths) {
      if (!allTargetTopLevelPaths.contains(keptPath)) {
        final sourceArt = sourceTopLevelByPath[keptPath];
        if (sourceArt != null) {
          updatedArtifacts.add(sourceArt);
          changed = true;
        }
      }
    }
    if (!changed) return effectiveTargetManifest;
    return ReleaseManifest(
      manifestVersion: effectiveTargetManifest.manifestVersion,
      releaseId: effectiveTargetManifest.releaseId,
      totalUncompressedSize: effectiveTargetManifest.totalUncompressedSize,
      artifacts: updatedArtifacts,
      dictHash: effectiveTargetManifest.dictHash,
      dictSize: effectiveTargetManifest.dictSize,
      packUrl: effectiveTargetManifest.packUrl,
      dictOffset: effectiveTargetManifest.dictOffset,
      dictLength: effectiveTargetManifest.dictLength,
      engineRevision: effectiveTargetManifest.engineRevision,
      upstreamArtifacts: effectiveTargetManifest.upstreamArtifacts,
      sourcePackages: effectiveTargetManifest.sourcePackages,
      infoBlock: effectiveTargetManifest.infoBlock,
    );
  }

  void _persistComponentState() {
    try {
      final state = ComponentState.fromFilter(
        version: effectiveTargetManifest.releaseId,
        filter: effectiveFilter ?? ComponentFilter.forCurrentPlatform(),
      );
      ComponentStateManager.save(targetDir, state);
    } catch (_) {}
  }

  Future<InPlaceUpgradeResult> _buildUpgradeResult() async {
    final cleanPreservedPaths = preservedPaths.difference(tamperedKeptPaths);
    final preservedFilesBytes = topLevelArtifacts
        .where((a) => cleanPreservedPaths.contains(a.path))
        .fold<int>(0, (sum, a) => sum + a.finalSize);
    final targetSdkTotalSize = topLevelArtifacts.fold<int>(
      0,
      (sum, a) => sum + a.finalSize,
    );
    final targetSdkTotalChunks = effectiveTargetManifest.artifacts.fold<int>(
      0,
      (sum, a) => sum + (a.chunks?.length ?? 0),
    );
    final targetEngineRevision =
        effectiveTargetManifest.engineRevision ??
        clientHooks.readInstalledEngineRevision(targetDir);
    final packHeaderPackages = await _resolvePackHeaderSourcePackages();

    final upstreamComparison = await clientHooks.computeUpstreamComparison(
      targetManifest: effectiveTargetManifest,
      sourceRelease: priorSourceRelease,
      sourceEngineRevision: priorEngineRevision,
      targetEngineRevision: targetEngineRevision,
      targetDir: targetDir,
      filter: effectiveFilter,
      updatedArtifacts: artifactsToUpdate,
      packHeaderPackages: packHeaderPackages,
      allowNetworkProbe: true,
    );

    final telemetry = SessionTelemetry(
      sourceRelease: priorSourceRelease,
      targetRelease: effectiveTargetManifest.releaseId,
      targetSdkTotalSize: targetSdkTotalSize,
      targetSdkTotalFiles: topLevelArtifacts.length,
      targetSdkTotalChunks: targetSdkTotalChunks,
      preservedFilesCount: cleanPreservedPaths.length,
      preservedFilesBytes: preservedFilesBytes,
      localSlicesReusedCount: localSlicesUsed,
      localSlicesReusedBytes: localSlicesReusedBytes,
      deltaChunks: DownloadCategoryStats(
        count: deltaChunksCount,
        wireBytes: deltaChunksWire,
        uncompressedBytes: deltaChunksUncompressed,
      ),
      pointerTables: DownloadCategoryStats(
        count: pointerTablesCount,
        wireBytes: pointerTablesWire,
        uncompressedBytes: pointerTablesUncompressed,
      ),
      debugBlobs: DownloadCategoryStats(
        count: debugBlobsCount,
        wireBytes: debugBlobsWire,
        uncompressedBytes: debugBlobsUncompressed,
      ),
      metadata: MetadataDownloadStats(
        manifestWireBytes: effectiveManifestWireBytes,
        tocWireBytes: effectiveTocWireBytes,
      ),
      updatedFilesCount: updatedCount,
      deletedFilesCount: deletedCount,
      totalBytesWritten: bytesWritten,
      duration: sw.elapsed,
      upstreamComparison: upstreamComparison,
    );

    return InPlaceUpgradeResult(
      version: effectiveTargetManifest.releaseId,
      totalFiles: topLevelArtifacts.length,
      preservedFiles: cleanPreservedPaths.length,
      updatedFiles: updatedCount,
      deletedFiles: deletedCount,
      downloadedChunks: downloadedChunksCount,
      downloadedBytes: downloadedBytesCount,
      localSlicesUsed: localSlicesUsed,
      totalBytesWritten: bytesWritten,
      warnings: warnings,
      errors: errors,
      duration: sw.elapsed,
      telemetry: telemetry,
    );
  }

  Future<List<SourcePackageEntry>?> _resolvePackHeaderSourcePackages() async {
    final fromDownloader = packDownloader?.lastPackHeaderSourcePackages;
    if (fromDownloader != null && fromDownloader.isNotEmpty) {
      return fromDownloader;
    }
    if (localPackFile != null && await localPackFile!.exists()) {
      try {
        final hdr = await PackfileReader.readHeaderFromFile(localPackFile!);
        if (hdr.sourcePackages.isNotEmpty) return hdr.sourcePackages;
      } catch (_) {}
    }
    return fromDownloader;
  }
}

class _LocalDonorIndexer {
  /// Largest local file the no-source-manifest fallback re-chunks. Cross-config
  /// upgrades re-chunk every local file, since no local coordinates match.
  static const int _kFallbackMaxDonorBytes = 128 * 1024 * 1024;

  final Map<String, File> existingFiles;
  final ReleaseManifest? sourceManifest;
  final ReleaseManifest? targetManifest;
  final List<ManifestArtifact>? artifactsToUpdate;
  final CanonicalHashMap<LocalChunkSlice> localChunkIndex;
  final CanonicalHashMap<Uint8List> localMemoryChunks;
  final CanonicalHashMap<OffHeapChunkRef>? localOffHeapChunks;
  final CanonicalHashMap<Uint8List> preloadedChunks;
  final List<String> warnings;
  final Set<String> warningSet;
  final FastPathCache? fastCache;
  final Set<String>? preservedPaths;
  final Set<String>? tamperedKeptPaths;
  final ArtifactClassifier classifier;
  final ProgressViewModel? progress;
  final TraceRecorder? tracer;

  late final _ManifestArtifactIndex targetIndex =
      _UpgradeSession._indexManifestByPath(targetManifest);
  late final _ManifestArtifactIndex sourceIndex =
      _UpgradeSession._indexManifestByPath(sourceManifest);
  late final bool filterByNeededHashes = artifactsToUpdate != null;
  late final Set<String> neededHashes = _computeNeededHashes();
  final Set<String> claimedHashes = <String>{};

  /// FastCDC config every needed chunk was cut with.
  late final FastCdcConfig targetFastCdc = resolveTargetFastCdc(
    targetManifest,
    sourceManifest,
  );

  /// FastCDC config of the chunk coordinates the client knows for its local
  /// files (see [resolveLocalFastCdc]).
  final FastCdcConfig localFastCdc;

  /// The local coordinates describe chunks the target never references, so
  /// every local donor must be re-chunked with [targetFastCdc].
  late final bool isCrossConfig = localFastCdc != targetFastCdc;

  /// Cached `.fast_cache.fb` coordinates are only valid for the config they
  /// were stamped with (unstamped legacy caches hold default-config ones).
  late final bool cachedCoordsMatchTarget =
      (fastCache?.fastCdcConfig ?? const FastCdcConfig()) == targetFastCdc;
  final List<LocalIndexingJob> jobs = <LocalIndexingJob>[];

  _LocalDonorIndexer({
    required this.existingFiles,
    required this.sourceManifest,
    required this.targetManifest,
    required this.artifactsToUpdate,
    required this.localChunkIndex,
    required this.localMemoryChunks,
    required this.localOffHeapChunks,
    required this.preloadedChunks,
    required this.warnings,
    Set<String>? warningSet,
    required this.fastCache,
    required this.preservedPaths,
    this.tamperedKeptPaths,
    required this.classifier,
    required this.progress,
    required this.tracer,
    FastCdcConfig? localFastCdc,
  }) : warningSet = warningSet ?? warnings.toSet(),
       localFastCdc =
           localFastCdc ?? resolveLocalFastCdc(sourceManifest, fastCache);

  /// Resolves the FastCDC config of the chunk coordinates known for the local
  /// files: [source]'s config, else the `.fast_cache.fb` stamp of [cache].
  ///
  /// Unstamped caches (written before the stamp existed) and installs without
  /// a cache (for example unpacked from a zip or tarball) count as the
  /// production defaults.
  static FastCdcConfig resolveLocalFastCdc(
    ReleaseManifest? source,
    FastPathCache? cache,
  ) => source != null
      ? FastCdcConfig.fromInfoBlock(source.infoBlock)
      : (cache?.fastCdcConfig ?? const FastCdcConfig());

  /// Resolves the FastCDC config of [target] (falling back to [source] for
  /// legacy targets without an info block).
  static FastCdcConfig resolveTargetFastCdc(
    ReleaseManifest? target,
    ReleaseManifest? source,
  ) => FastCdcConfig.fromInfoBlock(
    target != null && target.infoBlock.isNotEmpty
        ? target.infoBlock
        : source?.infoBlock,
  );

  Future<void> buildIndex() async {
    if (sourceManifest != null && !isCrossConfig) {
      _collectSourceManifestJobs();
    } else {
      _collectFallbackJobs(reindexEverything: isCrossConfig);
    }
    if (jobs.isNotEmpty) {
      await _executeJobs();
    }
  }

  Set<String> _computeNeededHashes() {
    final needed = <String>{};
    if (artifactsToUpdate == null) return needed;
    for (final art in artifactsToUpdate!) {
      _addDirectArtifactNeededHashes(art, needed);
      if (art.route == RoutingType.archive) {
        _addArchiveNeededHashes(art, needed);
      }
    }
    return needed;
  }

  static void _addDirectArtifactNeededHashes(
    ManifestArtifact art,
    Set<String> out,
  ) {
    if (art.chunks != null) {
      for (final c in art.chunks!) {
        out.add(cleanHashPrefix(c.hash));
      }
    }
    final norm = art.normalization;
    if (norm != null) {
      if (norm.refsChunks != null && norm.refsChunks!.isNotEmpty) {
        for (final rc in norm.refsChunks!) {
          out.add(cleanHashPrefix(rc.hash));
        }
      } else if (norm.refsHash.isNotEmpty) {
        out.add(cleanHashPrefix(norm.refsHash));
      }
    }
    if (art.blob != null) {
      out.add(cleanHashPrefix(art.blob!.blobHash));
    }
  }

  void _addArchiveNeededHashes(ManifestArtifact art, Set<String> out) {
    final archiveClean = ZeroCasEngine.isLocalArchiveCleanForPassthrough(
      existing: existingFiles[art.path],
      sourceArt: sourceIndex.topLevelByPath[art.path],
      fastCache: fastCache,
    );
    final children =
        targetIndex.archiveChildren[art.path] ?? const <ManifestArtifact>[];
    for (final child in children) {
      if (archiveClean &&
          ZeroCasEngine.isArchiveChildUnchanged(
            sourceIndex.childrenByPath[child.path],
            child,
          )) {
        continue;
      }
      _addDirectArtifactNeededHashes(child, out);
    }
  }

  void _addOffHeapMem(String hash, OffHeapChunkRef ref, Set<int> freedInBatch) {
    if (localOffHeapChunks == null) {
      if (ref.address != 0 && freedInBatch.add(ref.address)) {
        ref.free();
      }
      return;
    }
    localOffHeapChunks!.putOffHeap(hash, ref, freedAddresses: freedInBatch);
  }

  bool _isHashSatisfied(String hash) {
    final clean = cleanHashPrefix(hash);
    if (clean.isEmpty) return true;
    if (filterByNeededHashes && !neededHashes.contains(clean)) return true;
    final slice = localChunkIndex.getCanonical(clean);
    return claimedHashes.contains(clean) ||
        localMemoryChunks.containsCanonical(clean) ||
        (localOffHeapChunks?.containsCanonical(clean) ?? false) ||
        preloadedChunks.containsCanonical(clean) ||
        (slice != null && slice.isClean);
  }

  List<ManifestChunk>? _effectiveRefsChunks(
    NormalizationMetadata norm,
    NormalizationMetadata? targetNorm,
  ) {
    if (norm.refsChunks != null && norm.refsChunks!.isNotEmpty) {
      return norm.refsChunks;
    }
    if (norm.refsSize > 0 &&
        targetNorm?.refsChunks != null &&
        targetNorm!.refsChunks!.isNotEmpty) {
      return targetNorm.refsChunks;
    }
    return null;
  }

  bool _isNormalizationSatisfied(
    NormalizationMetadata? norm,
    NormalizationMetadata? targetNorm,
  ) {
    if (norm == null) return true;
    final hasOwnRefsChunks =
        norm.refsChunks != null && norm.refsChunks!.isNotEmpty;
    if (!hasOwnRefsChunks && !_isHashSatisfied(norm.refsHash)) return false;
    final refsChunks = _effectiveRefsChunks(norm, targetNorm);
    return refsChunks == null ||
        refsChunks.every((rc) => _isHashSatisfied(rc.hash));
  }

  bool _hasNeededNormalization(
    NormalizationMetadata? norm,
    NormalizationMetadata? targetNorm,
  ) {
    if (norm == null) return false;
    final hasOwnRefsChunks =
        norm.refsChunks != null && norm.refsChunks!.isNotEmpty;
    if (!hasOwnRefsChunks &&
        neededHashes.contains(cleanHashPrefix(norm.refsHash))) {
      return true;
    }
    final refsChunks = _effectiveRefsChunks(norm, targetNorm);
    return refsChunks != null &&
        refsChunks.any((rc) => neededHashes.contains(cleanHashPrefix(rc.hash)));
  }

  void _collectUnsatisfiedNormalizationHashes(
    NormalizationMetadata? norm,
    NormalizationMetadata? targetNorm,
    Set<String> out,
  ) {
    if (norm == null) return;
    final hasOwnRefsChunks =
        norm.refsChunks != null && norm.refsChunks!.isNotEmpty;
    final cleanRefs = cleanHashPrefix(norm.refsHash);
    if (cleanRefs.isNotEmpty &&
        (!hasOwnRefsChunks || neededHashes.contains(cleanRefs)) &&
        !_isHashSatisfied(cleanRefs)) {
      out.add(cleanRefs);
    }
    final refsChunks = _effectiveRefsChunks(norm, targetNorm);
    if (refsChunks == null) return;
    for (final rc in refsChunks) {
      final cleanRc = cleanHashPrefix(rc.hash);
      if (cleanRc.isNotEmpty && !_isHashSatisfied(cleanRc)) {
        out.add(cleanRc);
      }
    }
  }

  void _collectSourceManifestJobs() {
    for (final artifact in sourceManifest!.artifacts) {
      if (isArchivePath(artifact.path)) continue;
      final existing = existingFiles[artifact.path];
      if (existing == null || !existing.existsSync()) continue;
      _processSourceDonorArtifact(artifact, existing);
    }
  }

  void _processSourceDonorArtifact(ManifestArtifact artifact, File existing) {
    final childArtifacts = artifact.route == RoutingType.archive
        ? (sourceIndex.archiveChildren[artifact.path] ??
              const <ManifestArtifact>[])
        : const <ManifestArtifact>[];
    final targetArt = targetIndex.topLevelByPath[artifact.path];

    final bool? archiveClean = artifact.route == RoutingType.archive
        ? _isSourceArchiveDonorClean(artifact, existing)
        : null;
    final sourceClean =
        archiveClean ?? _isSourceArtifactClean(artifact, existing, targetArt);

    if (!sourceClean) {
      _recordSourceTamperWarningIfNeeded(artifact, existing);
      if (artifact.route != RoutingType.archive &&
          artifact.route != RoutingType.cdc) {
        progress?.incrementItems(1, 0, artifact.path);
        return;
      }
    }

    if (!_sourceArtifactHasNeededChunk(artifact, childArtifacts, targetArt)) {
      progress?.incrementItems(1, 0, artifact.path);
      return;
    }

    switch (artifact.route) {
      case RoutingType.cdc:
        _indexCdcSourceArtifact(artifact, existing, isClean: sourceClean);
      case RoutingType.normalizedCdc:
        _indexNormalizedSourceArtifact(artifact, existing, targetArt);
      case RoutingType.archive:
        _indexArchiveSourceArtifact(
          artifact,
          existing,
          childArtifacts,
          archiveClean: archiveClean!,
        );
      case RoutingType.blob || RoutingType.dir || RoutingType.symlink:
        progress?.incrementItems(1, 0, artifact.path);
    }
  }

  bool _isSourceArchiveDonorClean(ManifestArtifact artifact, File existing) {
    if (preservedPaths?.contains(artifact.path) ?? false) return true;
    if (tamperedKeptPaths?.contains(artifact.path) ?? false) return false;
    return ZeroCasEngine.isLocalArchiveCleanForPassthrough(
      existing: existing,
      sourceArt: artifact,
      fastCache: fastCache,
    );
  }

  void _recordSourceTamperWarningIfNeeded(
    ManifestArtifact artifact,
    File existing,
  ) {
    if (tamperedKeptPaths?.contains(artifact.path) ?? false) return;
    final warnMsg =
        '⚠️ Local file ${existing.path} modified; fetching clean chunk delta from CDN';
    if (warningSet.add(warnMsg)) {
      warnings.add(warnMsg);
      progress?.log(warnMsg);
    }
  }

  bool _isSourceArtifactClean(
    ManifestArtifact artifact,
    File existing,
    ManifestArtifact? targetArt,
  ) {
    if (tamperedKeptPaths?.contains(artifact.path) ?? false) return false;
    final isPreserved = preservedPaths?.contains(artifact.path) ?? false;
    if (isPreserved || artifact.route == RoutingType.archive) return true;
    final isSameAsTarget =
        targetArt != null &&
        targetArt.finalSize == artifact.finalSize &&
        targetArt.finalHash == artifact.finalHash;
    if (isSameAsTarget && preservedPaths != null) return false;
    return existing.lengthSync() == artifact.finalSize &&
        (fastCache?.isFileUnchanged(
              relativePath: artifact.path,
              expectedSize: artifact.finalSize,
              expectedHash: artifact.finalHash,
              file: existing,
            ) ==
            true);
  }

  bool _sourceArtifactHasNeededChunk(
    ManifestArtifact artifact,
    List<ManifestArtifact> childArtifacts,
    ManifestArtifact? targetArt,
  ) {
    if (!filterByNeededHashes) return true;
    switch (artifact.route) {
      case RoutingType.cdc:
        return _anyChunkNeeded(artifact.chunks);
      case RoutingType.normalizedCdc:
        return _anyChunkNeeded(artifact.chunks) ||
            _hasNeededNormalization(
              artifact.normalization,
              targetArt?.normalization,
            );
      case RoutingType.archive:
        return childArtifacts.any(
          (a) =>
              _anyChunkNeeded(a.chunks) ||
              _hasNeededNormalization(
                a.normalization,
                targetIndex.childrenByPath[a.path]?.normalization,
              ),
        );
      case RoutingType.blob || RoutingType.dir || RoutingType.symlink:
        return false;
    }
  }

  bool _anyChunkNeeded(List<ManifestChunk>? chunks) =>
      chunks != null &&
      chunks.any((c) => neededHashes.contains(cleanHashPrefix(c.hash)));

  void _indexCdcSourceArtifact(
    ManifestArtifact artifact,
    File existing, {
    required bool isClean,
  }) {
    if (artifact.chunks != null) {
      int offset = 0;
      for (final c in artifact.chunks!) {
        final clean = cleanHashPrefix(c.hash);
        if (!filterByNeededHashes || neededHashes.contains(clean)) {
          _registerCdcChunkSlice(existing, c, offset, isClean: isClean);
        }
        offset += c.size;
      }
    }
    progress?.incrementItems(1, 0, artifact.path);
  }

  void _registerCdcChunkSlice(
    File existing,
    ManifestChunk c,
    int offset, {
    required bool isClean,
  }) {
    final current = localChunkIndex.getCanonical(c.hash);
    if (isClean || current == null || !current.isClean) {
      localChunkIndex.putCanonical(
        c.hash,
        LocalChunkSlice(
          filePath: existing.path,
          offset: offset,
          size: c.size,
          hash: c.hash,
          isClean: isClean,
        ),
      );
    }
    if (isClean) {
      claimedHashes.add(cleanHashPrefix(c.hash));
    }
  }

  void _indexNormalizedSourceArtifact(
    ManifestArtifact artifact,
    File existing,
    ManifestArtifact? targetArt,
  ) {
    final cached = fastCache?.getEntry(artifact.path);
    _preloadCachedNormalizedChunks(artifact, cached);

    if (_isNormalizedArtifactSatisfied(artifact, cached, targetArt)) {
      progress?.incrementItems(1, 0, artifact.path);
      return;
    }

    final jobNeeded = _buildNormalizedJobNeeded(
      artifact,
      existing,
      cached,
      targetArt,
    );
    if (filterByNeededHashes && jobNeeded.isEmpty) {
      progress?.incrementItems(1, 0, artifact.path);
      return;
    }

    jobs.add(
      LocalIndexingJob(
        fileIndex: jobs.length,
        filePath: existing.path,
        relativePath: artifact.path,
        routingType: RoutingType.normalizedCdc.value,
        artifact: artifact,
        neededHashes: !filterByNeededHashes ? neededHashes : jobNeeded,
        cachedChunkCoords: cached != null && cached.size == artifact.finalSize
            ? cached.chunkCoords
            : null,
        recordTrace: tracer != null,
        returnOffHeap: localOffHeapChunks != null,
        fastCdcConfig: targetFastCdc,
      ),
    );
  }

  void _preloadCachedNormalizedChunks(
    ManifestArtifact artifact,
    FastPathEntry? cached,
  ) {
    if (cached == null ||
        cached.size != artifact.finalSize ||
        cached.cachedChunks == null) {
      return;
    }
    final decodedChunks = cached.getDecodedChunks();
    if (decodedChunks.isEmpty) return;
    for (final e in decodedChunks.entries) {
      localMemoryChunks.putCanonical(e.key, e.value);
    }
    final decodedRefs = cached.getDecodedRefs();
    if (decodedRefs != null) {
      if (cached.refsHash != null) {
        localMemoryChunks.putCanonical(cached.refsHash!, decodedRefs);
      }
      if (artifact.normalization?.refsHash != null) {
        localMemoryChunks.putCanonical(
          artifact.normalization!.refsHash,
          decodedRefs,
        );
      }
    }
  }

  bool _isNormalizedArtifactSatisfied(
    ManifestArtifact artifact,
    FastPathEntry? cached,
    ManifestArtifact? targetArt,
  ) {
    final bool allChunksPresent;
    if (artifact.chunks != null) {
      allChunksPresent = artifact.chunks!.every(
        (c) => _isHashSatisfied(c.hash),
      );
    } else if (cached != null &&
        cached.size == artifact.finalSize &&
        cached.chunkCoords != null &&
        cached.chunkCoords!.isNotEmpty) {
      allChunksPresent = cached.chunkCoords!.every(
        (c) => _isHashSatisfied(c.hash),
      );
    } else {
      return false;
    }
    return allChunksPresent &&
        _isNormalizationSatisfied(
          artifact.normalization,
          targetArt?.normalization,
        );
  }

  Set<String> _buildNormalizedJobNeeded(
    ManifestArtifact artifact,
    File existing,
    FastPathEntry? cached,
    ManifestArtifact? targetArt,
  ) {
    final jobNeeded = <String>{};
    if (!filterByNeededHashes) return jobNeeded;

    _collectUnsatisfiedNormalizedChunks(artifact, cached, jobNeeded);
    _collectUnsatisfiedNormalizationHashes(
      artifact.normalization,
      targetArt?.normalization,
      jobNeeded,
    );
    if (jobNeeded.isNotEmpty && existing.lengthSync() == artifact.finalSize) {
      _claimArtifactHashes(artifact);
    }
    return jobNeeded;
  }

  void _collectUnsatisfiedNormalizedChunks(
    ManifestArtifact artifact,
    FastPathEntry? cached,
    Set<String> jobNeeded,
  ) {
    if (artifact.chunks != null) {
      _addUnsatisfiedChunkHashes(artifact.chunks!, jobNeeded);
      return;
    }
    if (cached != null &&
        cached.size == artifact.finalSize &&
        cached.chunkCoords != null) {
      for (final c in cached.chunkCoords!) {
        final clean = cleanHashPrefix(c.hash);
        if (!_isHashSatisfied(clean)) jobNeeded.add(clean);
      }
      return;
    }
    jobNeeded.addAll(neededHashes.where((h) => !_isHashSatisfied(h)));
  }

  void _addUnsatisfiedChunkHashes(List<ManifestChunk> chunks, Set<String> out) {
    for (final c in chunks) {
      final clean = cleanHashPrefix(c.hash);
      if (!_isHashSatisfied(clean)) out.add(clean);
    }
  }

  void _claimArtifactHashes(ManifestArtifact artifact) {
    if (artifact.chunks != null) {
      for (final c in artifact.chunks!) {
        claimedHashes.add(cleanHashPrefix(c.hash));
      }
    }
    final norm = artifact.normalization;
    if (norm != null) {
      final cleanRefs = cleanHashPrefix(norm.refsHash);
      if (cleanRefs.isNotEmpty) claimedHashes.add(cleanRefs);
      if (norm.refsChunks != null) {
        for (final rc in norm.refsChunks!) {
          claimedHashes.add(cleanHashPrefix(rc.hash));
        }
      }
    }
  }

  void _indexArchiveSourceArtifact(
    ManifestArtifact artifact,
    File existing,
    List<ManifestArtifact> childArtifacts, {
    required bool archiveClean,
  }) {
    final cached = fastCache?.getEntry(artifact.path);
    _preloadCachedArchiveMembers(existing, cached);

    if (_isArchiveArtifactSatisfied(
      artifact,
      existing,
      childArtifacts,
      cached,
    )) {
      progress?.incrementItems(1, 0, artifact.path);
      return;
    }

    final (:activeChildren, :jobNeeded) = _selectArchiveChildrenForJob(
      artifact,
      existing,
      childArtifacts,
      archiveClean: archiveClean,
    );
    if (filterByNeededHashes && jobNeeded.isEmpty) {
      progress?.incrementItems(1, 0, artifact.path);
      return;
    }

    jobs.add(
      LocalIndexingJob(
        fileIndex: jobs.length,
        filePath: existing.path,
        relativePath: artifact.path,
        routingType: RoutingType.archive.value,
        artifact: artifact,
        childArtifacts: activeChildren,
        neededHashes: !filterByNeededHashes ? neededHashes : jobNeeded,
        recordTrace: tracer != null,
        returnOffHeap: localOffHeapChunks != null,
        fastCdcConfig: targetFastCdc,
      ),
    );
  }

  void _preloadCachedArchiveMembers(File existing, FastPathEntry? cached) {
    if (cached == null ||
        cached.size != existing.lengthSync() ||
        cached.archiveMembers == null) {
      return;
    }
    for (final member in cached.archiveMembers!.values) {
      for (final e in member.getDecodedChunks().entries) {
        localMemoryChunks.putCanonical(e.key, e.value);
      }
      final decodedRefs = member.getDecodedRefs();
      if (decodedRefs != null && member.refsHash != null) {
        localMemoryChunks.putCanonical(member.refsHash!, decodedRefs);
      }
    }
  }

  bool _isArchiveArtifactSatisfied(
    ManifestArtifact artifact,
    File existing,
    List<ManifestArtifact> childArtifacts,
    FastPathEntry? cached,
  ) {
    if (childArtifacts.isNotEmpty) {
      return childArtifacts.every((child) {
        final chunksOk = (child.chunks ?? const []).every(
          (c) => _isHashSatisfied(c.hash),
        );
        final refsOk = _isNormalizationSatisfied(
          child.normalization,
          targetIndex.childrenByPath[child.path]?.normalization,
        );
        return chunksOk && refsOk;
      });
    }
    if (cached == null ||
        cached.size != existing.lengthSync() ||
        cached.archiveMembers == null ||
        cached.archiveMembers!.isEmpty) {
      return false;
    }
    return cached.archiveMembers!.entries.every(
      (e) => _isCachedArchiveMemberSatisfied(artifact.path, e.key, e.value),
    );
  }

  bool _isCachedArchiveMemberSatisfied(
    String archivePath,
    String memberKey,
    FastPathEntry m,
  ) {
    final chunksOk =
        m.chunkCoords != null &&
        m.chunkCoords!.isNotEmpty &&
        m.chunkCoords!.every((c) => _isHashSatisfied(c.hash));
    if (!chunksOk) return false;
    final doubleEncoded = encodeArchivePath(archivePath, memberKey);
    final targetChildNorm =
        (targetIndex.childrenByPath[doubleEncoded] ??
                targetIndex.childrenByPath[memberKey])
            ?.normalization;
    final targetRefsChunks = targetChildNorm?.refsChunks;
    if (targetRefsChunks != null && targetRefsChunks.isNotEmpty) {
      return targetRefsChunks.every((rc) => _isHashSatisfied(rc.hash));
    }
    return m.refsHash == null || _isHashSatisfied(m.refsHash!);
  }

  ({List<ManifestArtifact> activeChildren, Set<String> jobNeeded})
  _selectArchiveChildrenForJob(
    ManifestArtifact artifact,
    File existing,
    List<ManifestArtifact> childArtifacts, {
    required bool archiveClean,
  }) {
    final jobNeeded = <String>{};
    if (!filterByNeededHashes) {
      return (activeChildren: childArtifacts, jobNeeded: jobNeeded);
    }
    if (childArtifacts.isEmpty) {
      jobNeeded.addAll(neededHashes.where((h) => !_isHashSatisfied(h)));
      if (archiveClean && existing.lengthSync() == artifact.finalSize) {
        claimedHashes.addAll(jobNeeded);
      }
      return (activeChildren: childArtifacts, jobNeeded: jobNeeded);
    }

    final canClaim =
        archiveClean && existing.lengthSync() == artifact.finalSize;
    final selectedChildren = <ManifestArtifact>[];

    _selectArchiveChildrenPass(
      childArtifacts: childArtifacts,
      archiveClean: archiveClean,
      canClaim: canClaim,
      unchangedPass: false,
      selectedChildren: selectedChildren,
      jobNeeded: jobNeeded,
    );
    if (archiveClean) {
      _selectArchiveChildrenPass(
        childArtifacts: childArtifacts,
        archiveClean: archiveClean,
        canClaim: canClaim,
        unchangedPass: true,
        selectedChildren: selectedChildren,
        jobNeeded: jobNeeded,
      );
    }
    return (activeChildren: selectedChildren, jobNeeded: jobNeeded);
  }

  void _selectArchiveChildrenPass({
    required List<ManifestArtifact> childArtifacts,
    required bool archiveClean,
    required bool canClaim,
    required bool unchangedPass,
    required List<ManifestArtifact> selectedChildren,
    required Set<String> jobNeeded,
  }) {
    for (final child in childArtifacts) {
      final targetChild = targetIndex.childrenByPath[child.path];
      final isCleanUnchanged =
          archiveClean &&
          targetChild != null &&
          ZeroCasEngine.isArchiveChildUnchanged(child, targetChild);
      if (isCleanUnchanged != unchangedPass) continue;

      final childNeeded = _collectChildNeededHashes(child, targetChild);
      if (childNeeded.isEmpty) continue;

      selectedChildren.add(child);
      jobNeeded.addAll(childNeeded);
      if (canClaim) _claimChildHashes(child, childNeeded);
    }
  }

  Set<String> _collectChildNeededHashes(
    ManifestArtifact child,
    ManifestArtifact? targetChild,
  ) {
    final childNeeded = <String>{};
    if (child.chunks != null) {
      _addUnsatisfiedChunkHashes(child.chunks!, childNeeded);
    }
    _collectUnsatisfiedNormalizationHashes(
      child.normalization,
      targetChild?.normalization,
      childNeeded,
    );
    return childNeeded;
  }

  void _claimChildHashes(ManifestArtifact child, Set<String> childNeeded) {
    claimedHashes.addAll(childNeeded);
    for (final c in child.chunks ?? const <ManifestChunk>[]) {
      claimedHashes.add(cleanHashPrefix(c.hash));
    }
  }

  /// Re-chunks local files with [targetFastCdc] when no usable source-manifest
  /// coordinates exist.
  ///
  /// Same-config upgrades without a source manifest skip files of
  /// [_kFallbackMaxDonorBytes] or more and archives (legacy behavior). With
  /// [reindexEverything] (cross-config upgrades, with or without a source
  /// manifest) every local file is re-chunked and every local `.jar` / `.zip`
  /// is unrolled, because no chunk coordinate known for them matches the
  /// target's chunks.
  void _collectFallbackJobs({required bool reindexEverything}) {
    for (final entry in existingFiles.entries) {
      final file = entry.value;
      if (!file.existsSync()) continue;
      final fileLen = file.lengthSync();
      final isEligible =
          fileLen > 0 &&
          (reindexEverything || fileLen < _kFallbackMaxDonorBytes);
      if (isEligible &&
          _processFallbackDonorFile(
            entry.key,
            file,
            fileLen,
            unrollArchives: reindexEverything,
          )) {
        continue;
      }
      progress?.incrementItems(1, 0, entry.key);
    }
  }

  bool _processFallbackDonorFile(
    String relPath,
    File file,
    int fileLen, {
    required bool unrollArchives,
  }) {
    final headerBytes = _readFallbackHeaderProbe(relPath, file, fileLen);
    final route = classifier.classifyRoutingType(
      relPath,
      headerBytes: headerBytes,
    );
    // Blob-routed files (e.g. multi-hundred-MiB .pdb) can never donate chunks;
    // indexing them would only read the whole file.
    if (route == RoutingType.blob) return false;
    final cached = fastCache?.getEntry(relPath);
    final useCachedCoords =
        cachedCoordsMatchTarget && cached != null && cached.size == fileLen;

    if (route == RoutingType.cdc &&
        useCachedCoords &&
        cached.chunkCoords != null &&
        cached.chunkCoords!.isNotEmpty) {
      _indexFallbackCachedCdc(file, cached.chunkCoords!);
      progress?.incrementItems(1, 0, relPath);
      return true;
    }

    if (route == RoutingType.normalizedCdc &&
        useCachedCoords &&
        _isFallbackNormalizedSatisfied(relPath, cached)) {
      progress?.incrementItems(1, 0, relPath);
      return true;
    }

    if (route == RoutingType.archive) {
      if (!unrollArchives) return false;
      final targetChildren = targetIndex.archiveChildren[relPath];
      jobs.add(
        LocalIndexingJob(
          fileIndex: jobs.length,
          filePath: file.path,
          relativePath: relPath,
          routingType: RoutingType.archive.value,
          // No source artifact: the worker extracts and re-chunks every
          // member. Target members only hint how same-named members are
          // routed (Zucchini or raw CDC); other members are routed by magic.
          childArtifacts: targetChildren != null && targetChildren.isNotEmpty
              ? targetChildren
              : null,
          neededHashes: neededHashes,
          recordTrace: tracer != null,
          returnOffHeap: localOffHeapChunks != null,
          fastCdcConfig: targetFastCdc,
        ),
      );
      return true;
    }
    jobs.add(
      LocalIndexingJob(
        fileIndex: jobs.length,
        filePath: file.path,
        relativePath: relPath,
        routingType: route.value,
        neededHashes: neededHashes,
        cachedChunkCoords: useCachedCoords ? cached.chunkCoords : null,
        recordTrace: tracer != null,
        returnOffHeap: localOffHeapChunks != null,
        fastCdcConfig: targetFastCdc,
      ),
    );
    return true;
  }

  static Uint8List? _readFallbackHeaderProbe(
    String relPath,
    File file,
    int fileLen,
  ) {
    final lowerKey = relPath.toLowerCase();
    if (lowerKey.endsWith('.jar') ||
        lowerKey.endsWith('.zip') ||
        isKnownTextOrSourcePath(relPath)) {
      return null;
    }
    final raf = file.openSync(mode: FileMode.read);
    try {
      return raf.readSync(fileLen < 512 ? fileLen : 512);
    } finally {
      raf.closeSync();
    }
  }

  void _indexFallbackCachedCdc(File file, List<FastPathChunkCoord> coords) {
    for (final c in coords) {
      if (neededHashes.isEmpty ||
          neededHashes.contains(cleanHashPrefix(c.hash))) {
        localChunkIndex.putCanonical(
          c.hash,
          LocalChunkSlice(
            filePath: file.path,
            offset: c.offset,
            size: c.length,
            hash: c.hash,
          ),
        );
      }
    }
  }

  bool _isFallbackNormalizedSatisfied(String relPath, FastPathEntry cached) {
    if (neededHashes.isEmpty ||
        cached.chunkCoords == null ||
        cached.chunkCoords!.isEmpty ||
        !cached.chunkCoords!.every((c) => _isHashSatisfied(c.hash))) {
      return false;
    }
    final targetRefsChunks =
        targetIndex.topLevelByPath[relPath]?.normalization?.refsChunks;
    if (targetRefsChunks != null && targetRefsChunks.isNotEmpty) {
      return targetRefsChunks.every((rc) => _isHashSatisfied(rc.hash));
    }
    return cached.refsHash != null &&
        cached.refsHash!.isNotEmpty &&
        _isHashSatisfied(cached.refsHash!);
  }

  Future<void> _executeJobs() async {
    final pool = WorkerPool();
    final results = await pool.indexFilesParallel(
      jobs,
      progress: progress,
      tracer: tracer,
      onProgress: (res, _, _) => _consumeResultOffHeapChunks(res),
    );

    for (final res in results) {
      if (!res.success) continue;
      _ingestIndexingResult(res);
    }
  }

  void _consumeResultOffHeapChunks(LocalIndexingResult res) {
    if (!res.success || res.offHeapChunks.isEmpty) return;
    final freedInBatch = <int>{};
    for (final e in res.offHeapChunks.entries) {
      _addOffHeapMem(e.key, e.value, freedInBatch);
    }
    res.offHeapChunks.clear();
  }

  void _ingestIndexingResult(LocalIndexingResult res) {
    for (final e in res.chunks.entries) {
      localMemoryChunks.putCanonical(e.key, e.value);
    }
    _consumeResultOffHeapChunks(res);
    for (final s in res.slices) {
      localChunkIndex.putCanonical(s.hash, s);
    }
    _updateFastCacheFromResult(res);
  }

  void _updateFastCacheFromResult(LocalIndexingResult res) {
    if (fastCache == null) return;
    final fSize = res.fileSize > 0
        ? res.fileSize
        : (existingFiles[res.relativePath]?.lengthSync() ?? 0);
    final xxh3Hex = res.xxh3Hex;
    final resRoute = RoutingType.fromString(res.routingType);

    if (resRoute == RoutingType.archive && res.archiveMembers != null) {
      final existingEntry = fastCache!.getEntry(res.relativePath);
      final mergedMembers = <String, FastPathEntry>{
        if (existingEntry?.archiveMembers != null &&
            existingEntry!.size == fSize &&
            existingEntry.xxh3Hex == xxh3Hex)
          ...existingEntry.archiveMembers!,
        ...res.archiveMembers!,
      };
      fastCache!.updateEntry(
        path: res.relativePath,
        size: fSize,
        xxh3Hex: xxh3Hex,
        mtimeUs: res.mtimeUs,
        archiveMembers: mergedMembers,
      );
    } else if (resRoute == RoutingType.normalizedCdc ||
        resRoute == RoutingType.cdc) {
      fastCache!.updateEntry(
        path: res.relativePath,
        size: fSize,
        xxh3Hex: xxh3Hex,
        mtimeUs: res.mtimeUs,
        chunkCoords: res.chunkCoords.isNotEmpty ? res.chunkCoords : null,
        refsHash: res.refsHash,
      );
    }
  }
}
