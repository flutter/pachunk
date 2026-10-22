import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../manifest_model.dart';
import '../src/ffi/crypto_ffi.dart';
import '../src/ffi/libdeflate_ffi.dart';
import '../src/ffi/posix_ffi.dart';
import '../src/ffi/zstd_ffi.dart';
import '../tri_path_dispatcher.dart';
import '../xxh3_128.dart';
import '../zucchini_process.dart';
import 'archive_util.dart';
import 'fast_path_cache.dart';
import 'off_heap_arena.dart';
import 'progress_view_model.dart';
import 'schema.dart';
import 'tracing.dart';
import 'worker_pool.dart';

/// Represents a file assembly job for a standalone artifact or a single-entry archive.
class FileAssembleJob {
  final int fileIndex;
  final ManifestArtifact artifact;
  final String targetPath;
  final String tempPath;
  final Map<String, OffHeapChunkRef>? requiredChunkRefs;
  final bool allowArchiveSizeMismatch;
  final List<ManifestArtifact>? childArtifacts;
  final Set<String>? unchangedArchiveMembers;
  final bool recordTrace;

  FileAssembleJob({
    required this.fileIndex,
    required this.artifact,
    required this.targetPath,
    required this.tempPath,
    this.requiredChunkRefs,
    this.allowArchiveSizeMismatch = false,
    this.childArtifacts,
    this.unchangedArchiveMembers,
    this.recordTrace = false,
  });
}

/// Represents the result of assembling a file to disk.
class FileAssembleResult {
  final int fileIndex;
  final String path;
  final int bytesWritten;
  final String xxh3Hex;
  final String sha256;
  final int? mode;
  final int? mtimeUs;
  final bool success;
  final String? error;
  final String? stackTrace;
  final List<TraceEvent>? traceEvents;

  FileAssembleResult({
    required this.fileIndex,
    required this.path,
    required this.bytesWritten,
    required this.xxh3Hex,
    required this.sha256,
    this.mode,
    this.mtimeUs,
    required this.success,
    this.error,
    this.stackTrace,
    this.traceEvents,
  });

  factory FileAssembleResult.failure({
    required int fileIndex,
    required ManifestArtifact artifact,
    required Object error,
    StackTrace? stackTrace,
  }) {
    return FileAssembleResult(
      fileIndex: fileIndex,
      path: artifact.path,
      bytesWritten: 0,
      xxh3Hex: '',
      sha256: '',
      mode: artifact.mode,
      success: false,
      error: error.toString(),
      stackTrace: stackTrace?.toString(),
    );
  }
}

/// Represents an assembly job for a single archive member.
class ArchiveMemberAssembleJob {
  final int fileIndex;
  final int memberIndex;
  final String memberName;
  final ManifestArtifact childArtifact;
  final Map<String, OffHeapChunkRef>? requiredChunkRefs;
  final bool recordTrace;

  ArchiveMemberAssembleJob({
    required this.fileIndex,
    required this.memberIndex,
    required this.memberName,
    required this.childArtifact,
    this.requiredChunkRefs,
    this.recordTrace = false,
  });
}

/// Represents the result of assembling an archive member in memory.
class ArchiveMemberAssembleResult {
  final int fileIndex;
  final int memberIndex;
  final String memberName;
  final Uint8List data;
  final int uncompressedSize;
  final Uint8List precompressedData;
  final OffHeapChunkRef? precompressedOffHeap;
  final int precomputedCrc32;
  final int compressionMethod;
  final int mode;
  final bool success;
  final String? error;
  final String? stackTrace;
  final List<TraceEvent>? traceEvents;

  ArchiveMemberAssembleResult({
    required this.fileIndex,
    required this.memberIndex,
    required this.memberName,
    required this.data,
    int? uncompressedSize,
    Uint8List? precompressedData,
    this.precompressedOffHeap,
    int? precomputedCrc32,
    int? compressionMethod,
    required this.mode,
    required this.success,
    this.error,
    this.stackTrace,
    this.traceEvents,
  }) : uncompressedSize = uncompressedSize ?? data.length,
       precompressedData = precompressedData ?? Uint8List(0),
       precomputedCrc32 = precomputedCrc32 ?? 0,
       compressionMethod = compressionMethod ?? 0;
}

typedef _FileAssembleResultMsg = ({int workerId, FileAssembleResult result});

typedef _ArchiveMemberAssembleResultMsg = ({
  int workerId,
  ArchiveMemberAssembleResult result,
});

typedef _ArchiveRerollTask = ({
  int fileIndex,
  ManifestArtifact parentArtifact,
  String targetPath,
  String tempPath,
  List<ArchiveEntry> entries,
  bool allowArchiveSizeMismatch,
  bool recordTrace,
});

typedef _ReleaseTaskChunksMsg = ({int fileIndex, int memberIndex});

class _ArchiveAssembleContainerInfo {
  final int fileIndex;
  final ManifestArtifact parentArtifact;
  final String targetPath;
  final String tempPath;
  final int totalMembers;
  final bool allowArchiveSizeMismatch;
  final List<ArchiveMemberAssembleResult?> memberResults;
  int completedMembers = 0;
  bool hasError = false;
  String? errorMessage;

  _ArchiveAssembleContainerInfo({
    required this.fileIndex,
    required this.parentArtifact,
    required this.targetPath,
    required this.tempPath,
    required this.totalMembers,
    required this.allowArchiveSizeMismatch,
  }) : memberResults = List<ArchiveMemberAssembleResult?>.filled(
         totalMembers,
         null,
       );
}

class _AssembleDispatchState {
  static const int maxUnconsumedInFlightBytes = 768 * 1024 * 1024;

  final OffHeapChunkTable chunkTable;
  final int totalTopLevelFiles;
  final List<FileAssembleResult?> resultsMap;
  final Map<int, _ArchiveAssembleContainerInfo> pendingArchives;
  final ListQueue<Object> pendingTasks;
  final Set<_ArchiveRerollTask> inFlightRerollTasks;
  final Map<int, Set<int>> fileChunkAddresses = <int, Set<int>>{};
  final Map<(int, int), Set<int>> archiveMemberChunkAddresses =
      <(int, int), Set<int>>{};
  final Map<int, int> addressRefCounts = <int, int>{};
  final bool recordTrace;
  final TraceRecorder? tracer;
  final ProgressViewModel? progress;
  final void Function(FileAssembleResult result, int completed, int total)?
  onProgress;

  late int numWorkers;
  late int maxTotalOffHeapBytes;
  late List<SendPort> workerSendPorts;
  late List<int> workerInFlightBytes;
  final Set<int> idleWorkers = <int>{};
  final Map<(int, int), int> taskUnconsumedBytes = <(int, int), int>{};
  final Completer<void> completer = Completer<void>();
  int inFlightBytes = 0;
  int unconsumedInFlightBytes = 0;
  int completedTopLevelFiles = 0;
  bool shuttingDown = false;
  bool allExited = true;

  _AssembleDispatchState({
    required this.chunkTable,
    required this.totalTopLevelFiles,
    required this.resultsMap,
    required this.pendingArchives,
    required this.pendingTasks,
    required this.inFlightRerollTasks,
    required this.recordTrace,
    required this.tracer,
    required this.progress,
    required this.onProgress,
  });

  void retainTaskAddresses(Set<int> addrs) {
    for (final addr in addrs) {
      addressRefCounts[addr] = (addressRefCounts[addr] ?? 0) + 1;
    }
  }

  void releaseTaskAddresses(Set<int>? addrs) {
    if (addrs == null) return;
    for (final addr in addrs) {
      final remaining = (addressRefCounts[addr] ?? 1) - 1;
      if (remaining <= 0) {
        addressRefCounts.remove(addr);
        chunkTable.releaseChunkAddress(addr);
      } else {
        addressRefCounts[addr] = remaining;
      }
    }
  }

  void releaseUnconsumedBytes(int fileIndex, int memberIndex) {
    final released = taskUnconsumedBytes.remove((fileIndex, memberIndex));
    if (released != null) {
      unconsumedInFlightBytes = math.max(0, unconsumedInFlightBytes - released);
    }
  }

  bool _canDispatch(int tBytes, (int, int)? chunkKey) {
    if (chunkKey != null &&
        unconsumedInFlightBytes > 0 &&
        unconsumedInFlightBytes + tBytes > maxUnconsumedInFlightBytes) {
      return false;
    }
    if (inFlightBytes > 0 &&
        chunkTable.currentAllocatedBytes + inFlightBytes + tBytes >
            maxTotalOffHeapBytes) {
      return false;
    }
    return true;
  }

  void _dispatchNextTaskToWorker(int workerId) {
    final nextTask = pendingTasks.removeFirst();
    final tBytes = AssembleWorkerPool._estimateTaskBytes(nextTask);
    final chunkKey = AssembleWorkerPool._taskChunkKey(nextTask);
    idleWorkers.remove(workerId);
    inFlightBytes += tBytes;
    workerInFlightBytes[workerId] = tBytes;
    if (chunkKey != null) {
      taskUnconsumedBytes[chunkKey] = tBytes;
      unconsumedInFlightBytes += tBytes;
    }
    if (nextTask is _ArchiveRerollTask) {
      inFlightRerollTasks.add(nextTask);
    }
    workerSendPorts[workerId].send(nextTask);
    final label = AssembleWorkerPool._taskStatusLabel(nextTask);
    if (label != null) {
      progress?.setWorkerStatus(workerId, label);
    }
  }

  void pumpDispatches() {
    if (shuttingDown || completer.isCompleted) return;
    while (idleWorkers.isNotEmpty && pendingTasks.isNotEmpty) {
      final nextTask = pendingTasks.first;
      final tBytes = AssembleWorkerPool._estimateTaskBytes(nextTask);
      final chunkKey = AssembleWorkerPool._taskChunkKey(nextTask);
      if (!_canDispatch(tBytes, chunkKey)) {
        break;
      }
      _dispatchNextTaskToWorker(idleWorkers.first);
    }
    tracer?.recordMemorySnapshot(
      offHeapChunkTableBytes: chunkTable.currentAllocatedBytes,
      inFlightAssemblyBytes: inFlightBytes,
      activeWorkers: numWorkers - idleWorkers.length,
    );
  }

  void onWorkerFree(int workerId) {
    inFlightBytes = math.max(0, inFlightBytes - workerInFlightBytes[workerId]);
    workerInFlightBytes[workerId] = 0;
    idleWorkers.add(workerId);
    pumpDispatches();
    if (idleWorkers.contains(workerId)) {
      progress?.setWorkerStatus(workerId, 'Idle');
    }
  }

  void recordTopLevelResult(FileAssembleResult res) {
    resultsMap[res.fileIndex] = res;
    completedTopLevelFiles++;
    if (tracer != null && res.traceEvents != null) {
      for (final ev in res.traceEvents!) {
        tracer!.addEvent(ev);
      }
    }
    onProgress?.call(res, completedTopLevelFiles, totalTopLevelFiles);
    progress?.incrementItems(1, res.bytesWritten, res.path);
    if (completedTopLevelFiles == totalTopLevelFiles &&
        !completer.isCompleted) {
      completer.complete();
    }
  }
}

/// Multi-isolate file and archive assembly routines for [WorkerPool].
extension AssembleWorkerPool on WorkerPool {
  /// Computes the estimated assembly weight for a manifest artifact using multiplier weights:
  /// - Archive containers: 2.5x
  /// - Normalized CDC / Binaries (PE/ELF/Mach-O): 1.8x
  /// - Blob: 1.2x
  /// - CDC: 1.0x
  static double computeAssemblyWeight(ManifestArtifact artifact) {
    final size = artifact.finalSize;
    return switch (artifact.route) {
      RoutingType.archive => size * 2.5,
      RoutingType.normalizedCdc => size * 1.8,
      RoutingType.blob => size * 1.2,
      RoutingType.cdc || RoutingType.dir || RoutingType.symlink => size * 1.0,
    };
  }

  static bool _isArchiveChildUnchanged(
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

  static bool _isLocalArchiveCleanForPassthrough({
    required File existing,
    required ManifestArtifact? sourceArt,
    FastPathCache? fastCache,
  }) {
    if (sourceArt == null || !existing.existsSync()) {
      return false;
    }
    if (!ArchiveUtil.isArchive(sourceArt.path)) {
      return false;
    }
    if (existing.lengthSync() != sourceArt.finalSize) {
      return false;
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

  static bool _hasDuplicateNormalizedEntryNames(
    List<ManifestArtifact> childArtifacts,
  ) {
    final seen = <String>{};
    for (final child in childArtifacts) {
      final clean = sanitizeArchiveEntryName(
        decodeArchivePath(child.path).internalPath,
      );
      if (clean != null && !seen.add(clean)) {
        return true;
      }
    }
    return false;
  }

  static String _resolveSymlinkTarget(ManifestArtifact artifact) =>
      resolveSymlinkTarget(
        path: artifact.path,
        finalHash: artifact.finalHash,
        blobHash: artifact.blob?.blobHash,
      );

  static ({
    Map<String, ManifestArtifact> topLevelByPath,
    Map<String, ManifestArtifact> childrenByPath,
  })
  _indexSourceArtifacts(ReleaseManifest? sourceManifest) {
    final topLevelByPath = <String, ManifestArtifact>{};
    final childrenByPath = <String, ManifestArtifact>{};
    if (sourceManifest != null) {
      for (final a in sourceManifest.artifacts) {
        if (isArchivePath(a.path)) {
          childrenByPath[a.path] = a;
        } else {
          topLevelByPath[a.path] = a;
        }
      }
    }
    return (topLevelByPath: topLevelByPath, childrenByPath: childrenByPath);
  }

  static Map<String, List<ManifestArtifact>> _indexTargetChildrenByArchive(
    ReleaseManifest targetManifest,
  ) {
    final byArchive = <String, List<ManifestArtifact>>{};
    for (final c in targetManifest.artifacts) {
      if (isArchivePath(c.path)) {
        final archivePath = decodeArchivePath(c.path).archivePath;
        (byArchive[archivePath] ??= <ManifestArtifact>[]).add(c);
      }
    }
    for (final children in byArchive.values) {
      children.sort((a, b) => a.path.compareTo(b.path));
    }
    return byArchive;
  }

  static ({String destPath, String tempPath}) _resolveArtifactPaths(
    Directory targetDir,
    ManifestArtifact artifact,
    int fileIndex,
  ) {
    final symlinkTarget = artifact.route == RoutingType.symlink
        ? _resolveSymlinkTarget(artifact)
        : null;
    final destPath = sanitizeRelativePath(
      targetDir.path,
      artifact.path,
      symlinkTarget: symlinkTarget,
    );
    final currentPid = pid;
    final micro = DateTime.now().microsecondsSinceEpoch;
    final tempPath = p.join(
      p.dirname(destPath),
      '.${p.basename(destPath)}.tmp_${currentPid}_${micro}_$fileIndex',
    );
    return (destPath: destPath, tempPath: tempPath);
  }

  static ({
    Map<String, OffHeapChunkRef> requiredChunkRefs,
    Set<String>? unchangedArchiveMembers,
  })
  _collectSingleArchiveRequirements({
    required ManifestArtifact artifact,
    required String destPath,
    required List<ManifestArtifact> childArtifacts,
    required Map<String, ManifestArtifact> sourceTopLevelByPath,
    required Map<String, ManifestArtifact> sourceChildrenByPath,
    required FastPathCache? fastCache,
    required Map<String, OffHeapChunkRef> chunkMap,
  }) {
    final requiredChunkRefs = <String, OffHeapChunkRef>{};
    final archiveClean =
        !_hasDuplicateNormalizedEntryNames(childArtifacts) &&
        _isLocalArchiveCleanForPassthrough(
          existing: File(destPath),
          sourceArt: sourceTopLevelByPath[artifact.path],
          fastCache: fastCache,
        );
    final unchangedArchiveMembers = archiveClean ? <String>{} : null;

    for (final child in childArtifacts) {
      if (archiveClean &&
          _isArchiveChildUnchanged(sourceChildrenByPath[child.path], child)) {
        final cleanInt = sanitizeArchiveEntryName(
          decodeArchivePath(child.path).internalPath,
        );
        if (cleanInt != null) {
          unchangedArchiveMembers!.add(cleanInt);
          continue;
        }
      }
      requiredChunkRefs.addAll(_extractRequiredChunkRefs(child, chunkMap));
    }
    return (
      requiredChunkRefs: requiredChunkRefs,
      unchangedArchiveMembers: unchangedArchiveMembers,
    );
  }

  static FileAssembleResult _assembleSingleArtifactSequential({
    required int fileIndex,
    required ManifestArtifact artifact,
    required Directory targetDir,
    required Map<String, List<ManifestArtifact>> targetChildrenByArchive,
    required Map<String, ManifestArtifact> sourceTopLevelByPath,
    required Map<String, ManifestArtifact> sourceChildrenByPath,
    required FastPathCache? fastCache,
    required OffHeapChunkTable chunkTable,
    required bool allowArchiveSizeMismatch,
    required bool recordTrace,
  }) {
    try {
      final (:destPath, :tempPath) = _resolveArtifactPaths(
        targetDir,
        artifact,
        fileIndex,
      );
      List<ManifestArtifact>? childArtifacts;
      Set<String>? unchangedArchiveMembers;
      final Map<String, OffHeapChunkRef> requiredChunkRefs;

      if (artifact.route == RoutingType.archive) {
        childArtifacts =
            targetChildrenByArchive[artifact.path] ??
            const <ManifestArtifact>[];
        final reqs = _collectSingleArchiveRequirements(
          artifact: artifact,
          destPath: destPath,
          childArtifacts: childArtifacts,
          sourceTopLevelByPath: sourceTopLevelByPath,
          sourceChildrenByPath: sourceChildrenByPath,
          fastCache: fastCache,
          chunkMap: chunkTable.chunkMap,
        );
        requiredChunkRefs = reqs.requiredChunkRefs;
        unchangedArchiveMembers = reqs.unchangedArchiveMembers;
      } else {
        requiredChunkRefs = _extractRequiredChunkRefs(
          artifact,
          chunkTable.chunkMap,
        );
      }

      final job = FileAssembleJob(
        fileIndex: fileIndex,
        artifact: artifact,
        targetPath: destPath,
        tempPath: tempPath,
        requiredChunkRefs: requiredChunkRefs,
        allowArchiveSizeMismatch: allowArchiveSizeMismatch,
        childArtifacts: childArtifacts,
        unchangedArchiveMembers: unchangedArchiveMembers,
        recordTrace: recordTrace,
      );
      return _processFileAssembleJob(job, tid: 1);
    } catch (e, st) {
      return FileAssembleResult.failure(
        fileIndex: fileIndex,
        artifact: artifact,
        error: e,
        stackTrace: st,
      );
    }
  }

  static List<FileAssembleResult> _assembleFilesSequential({
    required Directory targetDir,
    required List<ManifestArtifact> artifactsToUpdate,
    required Map<String, List<ManifestArtifact>> targetChildrenByArchive,
    required Map<String, ManifestArtifact> sourceTopLevelByPath,
    required Map<String, ManifestArtifact> sourceChildrenByPath,
    required FastPathCache? fastCache,
    required OffHeapChunkTable chunkTable,
    required bool allowArchiveSizeMismatch,
    required bool recordTrace,
    required TraceRecorder? tracer,
    required ProgressViewModel? progress,
    required void Function(FileAssembleResult result, int completed, int total)?
    onProgress,
  }) {
    final results = <FileAssembleResult>[];
    for (int i = 0; i < artifactsToUpdate.length; i++) {
      final res = _assembleSingleArtifactSequential(
        fileIndex: i,
        artifact: artifactsToUpdate[i],
        targetDir: targetDir,
        targetChildrenByArchive: targetChildrenByArchive,
        sourceTopLevelByPath: sourceTopLevelByPath,
        sourceChildrenByPath: sourceChildrenByPath,
        fastCache: fastCache,
        chunkTable: chunkTable,
        allowArchiveSizeMismatch: allowArchiveSizeMismatch,
        recordTrace: recordTrace,
      );
      if (tracer != null && res.traceEvents != null) {
        for (final ev in res.traceEvents!) {
          tracer.addEvent(ev);
        }
      }
      results.add(res);
      onProgress?.call(res, i + 1, artifactsToUpdate.length);
      progress?.incrementItems(1, res.bytesWritten, res.path);
    }
    return results;
  }

  static Set<int> _nonZeroAddressesOf(Map<String, OffHeapChunkRef> refs) {
    return <int>{
      for (final ref in refs.values)
        if (ref.address != 0) ref.address,
    };
  }

  static Map<String, ArchiveEntry> _extractMultiMemberPassthroughEntries({
    required ManifestArtifact artifact,
    required String destPath,
    required List<ManifestArtifact> childArtifacts,
    required Map<String, ManifestArtifact> sourceChildrenByPath,
    required bool archiveClean,
    required TraceRecorder? tracer,
  }) {
    if (!archiveClean) return <String, ArchiveEntry>{};
    final wantedNames = <String>{};
    final expectedSizes = <String, int>{};
    for (final child in childArtifacts) {
      if (_isArchiveChildUnchanged(sourceChildrenByPath[child.path], child)) {
        final cleanInt = sanitizeArchiveEntryName(
          decodeArchivePath(child.path).internalPath,
        );
        if (cleanInt != null) {
          wantedNames.add(cleanInt);
          expectedSizes[cleanInt] = child.finalSize;
        }
      }
    }
    if (wantedNames.isEmpty) return <String, ArchiveEntry>{};
    if (tracer != null) {
      return tracer.traceSync(
        'extract_unchanged_archive_entries',
        () => ArchiveUtil.extractRawCompressedEntriesFromFile(
          File(destPath),
          wantedNames,
          expectedUncompressedSizes: expectedSizes,
        ),
        category: 'archive',
        args: {
          'path': artifact.path,
          'unchanged': wantedNames.length,
          'total': childArtifacts.length,
        },
      );
    }
    return ArchiveUtil.extractRawCompressedEntriesFromFile(
      File(destPath),
      wantedNames,
      expectedUncompressedSizes: expectedSizes,
    );
  }

  static ArchiveMemberAssembleResult _buildPassthroughMemberResult({
    required int fileIndex,
    required int memberIndex,
    required String memberName,
    required ManifestArtifact child,
    required ArchiveEntry passthrough,
  }) {
    final addr = passthrough.precompressedOffHeapAddress;
    final len = passthrough.precompressedOffHeapLength ?? 0;
    final precompRef = (addr != null && addr != 0 && len > 0)
        ? OffHeapChunkRef(addr, len)
        : null;
    return ArchiveMemberAssembleResult(
      fileIndex: fileIndex,
      memberIndex: memberIndex,
      memberName: memberName,
      data: Uint8List(0),
      uncompressedSize:
          passthrough.precomputedUncompressedSize ?? child.finalSize,
      precompressedOffHeap: precompRef,
      precomputedCrc32: passthrough.precomputedCrc32 ?? 0,
      compressionMethod: passthrough.compressionMethod ?? 0,
      mode: child.mode ?? passthrough.mode,
      success: true,
    );
  }

  static _ArchiveRerollTask _buildArchiveRerollTask(
    _ArchiveAssembleContainerInfo info, {
    required bool recordTrace,
  }) {
    final entries = List<ArchiveEntry>.generate(info.totalMembers, (m) {
      final res = info.memberResults[m]!;
      info.memberResults[m] = null;
      return ArchiveEntry.precompressed(
        name: res.memberName,
        data: res.data,
        precompressedData: res.precompressedData,
        precompressedOffHeapAddress: res.precompressedOffHeap?.address,
        precompressedOffHeapLength: res.precompressedOffHeap?.length,
        precomputedCrc32: res.precomputedCrc32,
        compressionMethod: res.compressionMethod,
        mode: res.mode,
        precomputedUncompressedSize: res.uncompressedSize,
      );
    });
    return (
      fileIndex: info.fileIndex,
      parentArtifact: info.parentArtifact,
      targetPath: info.targetPath,
      tempPath: info.tempPath,
      entries: entries,
      allowArchiveSizeMismatch: info.allowArchiveSizeMismatch,
      recordTrace: recordTrace,
    );
  }

  static void _planMultiMemberArchive({
    required int fileIndex,
    required ManifestArtifact artifact,
    required String destPath,
    required String tempPath,
    required List<ManifestArtifact> childArtifacts,
    required Map<String, ManifestArtifact> sourceTopLevelByPath,
    required Map<String, ManifestArtifact> sourceChildrenByPath,
    required FastPathCache? fastCache,
    required bool allowArchiveSizeMismatch,
    required _AssembleDispatchState state,
    required List<WorkUnit> workUnits,
  }) {
    final archiveClean =
        !_hasDuplicateNormalizedEntryNames(childArtifacts) &&
        _isLocalArchiveCleanForPassthrough(
          existing: File(destPath),
          sourceArt: sourceTopLevelByPath[artifact.path],
          fastCache: fastCache,
        );
    final info = _ArchiveAssembleContainerInfo(
      fileIndex: fileIndex,
      parentArtifact: artifact,
      targetPath: destPath,
      tempPath: tempPath,
      totalMembers: childArtifacts.length,
      allowArchiveSizeMismatch: allowArchiveSizeMismatch,
    );
    state.pendingArchives[fileIndex] = info;

    final passthroughEntries = _extractMultiMemberPassthroughEntries(
      artifact: artifact,
      destPath: destPath,
      childArtifacts: childArtifacts,
      sourceChildrenByPath: sourceChildrenByPath,
      archiveClean: archiveClean,
      tracer: state.tracer,
    );

    try {
      for (int m = 0; m < childArtifacts.length; m++) {
        final child = childArtifacts[m];
        final decoded = decodeArchivePath(child.path);
        final cleanInternal = sanitizeArchiveEntryName(decoded.internalPath);
        final passthrough = cleanInternal != null
            ? passthroughEntries.remove(cleanInternal)
            : null;
        if (passthrough != null) {
          if ((passthrough.precomputedUncompressedSize ?? -1) ==
              child.finalSize) {
            info.memberResults[m] = _buildPassthroughMemberResult(
              fileIndex: fileIndex,
              memberIndex: m,
              memberName: cleanInternal!,
              child: child,
              passthrough: passthrough,
            );
            info.completedMembers++;
            continue;
          }
          passthrough.free();
        }

        final requiredChunkRefs = _extractRequiredChunkRefs(
          child,
          state.chunkTable.chunkMap,
        );
        final addrs = _nonZeroAddressesOf(requiredChunkRefs);
        state.archiveMemberChunkAddresses[(fileIndex, m)] = addrs;
        state.retainTaskAddresses(addrs);
        final weight = WorkerPool.computeArchiveMemberWeight(
          decoded.internalPath,
          child.finalSize,
        );
        workUnits.add((
          task: ArchiveMemberAssembleJob(
            fileIndex: fileIndex,
            memberIndex: m,
            memberName: decoded.internalPath,
            childArtifact: child,
            requiredChunkRefs: requiredChunkRefs,
            recordTrace: state.recordTrace,
          ),
          weight: weight,
          fileIndex: fileIndex,
          memberIndex: m,
        ));
      }
    } finally {
      for (final unused in passthroughEntries.values) {
        unused.free();
      }
    }

    if (info.completedMembers == info.totalMembers) {
      state.pendingArchives.remove(fileIndex);
      workUnits.add((
        task: _buildArchiveRerollTask(info, recordTrace: state.recordTrace),
        weight: artifact.finalSize.toDouble(),
        fileIndex: fileIndex,
        memberIndex: -1,
      ));
    }
  }

  static void _enqueueFileAssembleWorkUnit({
    required int fileIndex,
    required ManifestArtifact artifact,
    required String destPath,
    required String tempPath,
    required Map<String, OffHeapChunkRef> requiredChunkRefs,
    required bool allowArchiveSizeMismatch,
    required double weight,
    required _AssembleDispatchState state,
    required List<WorkUnit> workUnits,
    List<ManifestArtifact>? childArtifacts,
    Set<String>? unchangedArchiveMembers,
  }) {
    final addrs = _nonZeroAddressesOf(requiredChunkRefs);
    state.fileChunkAddresses[fileIndex] = addrs;
    state.retainTaskAddresses(addrs);
    workUnits.add((
      task: FileAssembleJob(
        fileIndex: fileIndex,
        artifact: artifact,
        targetPath: destPath,
        tempPath: tempPath,
        requiredChunkRefs: requiredChunkRefs,
        allowArchiveSizeMismatch: allowArchiveSizeMismatch,
        childArtifacts: childArtifacts,
        unchangedArchiveMembers: unchangedArchiveMembers,
        recordTrace: state.recordTrace,
      ),
      weight: weight,
      fileIndex: fileIndex,
      memberIndex: -1,
    ));
  }

  static void _planSingleArtifactWork({
    required int fileIndex,
    required ManifestArtifact artifact,
    required Directory targetDir,
    required Map<String, List<ManifestArtifact>> targetChildrenByArchive,
    required Map<String, ManifestArtifact> sourceTopLevelByPath,
    required Map<String, ManifestArtifact> sourceChildrenByPath,
    required FastPathCache? fastCache,
    required bool allowArchiveSizeMismatch,
    required _AssembleDispatchState state,
    required List<WorkUnit> workUnits,
  }) {
    final String destPath;
    final String tempPath;
    try {
      final resolved = _resolveArtifactPaths(targetDir, artifact, fileIndex);
      destPath = resolved.destPath;
      tempPath = resolved.tempPath;
    } catch (e, st) {
      state.resultsMap[fileIndex] = FileAssembleResult.failure(
        fileIndex: fileIndex,
        artifact: artifact,
        error: e,
        stackTrace: st,
      );
      return;
    }

    if (artifact.route == RoutingType.archive) {
      final childArtifacts =
          targetChildrenByArchive[artifact.path] ?? const <ManifestArtifact>[];
      if (childArtifacts.length > 1) {
        _planMultiMemberArchive(
          fileIndex: fileIndex,
          artifact: artifact,
          destPath: destPath,
          tempPath: tempPath,
          childArtifacts: childArtifacts,
          sourceTopLevelByPath: sourceTopLevelByPath,
          sourceChildrenByPath: sourceChildrenByPath,
          fastCache: fastCache,
          allowArchiveSizeMismatch: allowArchiveSizeMismatch,
          state: state,
          workUnits: workUnits,
        );
        return;
      }

      final reqs = _collectSingleArchiveRequirements(
        artifact: artifact,
        destPath: destPath,
        childArtifacts: childArtifacts,
        sourceTopLevelByPath: sourceTopLevelByPath,
        sourceChildrenByPath: sourceChildrenByPath,
        fastCache: fastCache,
        chunkMap: state.chunkTable.chunkMap,
      );
      _enqueueFileAssembleWorkUnit(
        fileIndex: fileIndex,
        artifact: artifact,
        destPath: destPath,
        tempPath: tempPath,
        requiredChunkRefs: reqs.requiredChunkRefs,
        allowArchiveSizeMismatch: allowArchiveSizeMismatch,
        weight: artifact.finalSize * 2.5,
        state: state,
        workUnits: workUnits,
        childArtifacts: childArtifacts,
        unchangedArchiveMembers: reqs.unchangedArchiveMembers,
      );
      return;
    }

    final requiredChunkRefs = _extractRequiredChunkRefs(
      artifact,
      state.chunkTable.chunkMap,
    );
    _enqueueFileAssembleWorkUnit(
      fileIndex: fileIndex,
      artifact: artifact,
      destPath: destPath,
      tempPath: tempPath,
      requiredChunkRefs: requiredChunkRefs,
      allowArchiveSizeMismatch: allowArchiveSizeMismatch,
      weight: computeAssemblyWeight(artifact),
      state: state,
      workUnits: workUnits,
    );
  }

  static int _estimateTaskBytes(Object task) {
    if (task is FileAssembleJob) {
      return math.max(1, task.artifact.finalSize);
    } else if (task is ArchiveMemberAssembleJob) {
      return math.max(1, task.childArtifact.finalSize);
    } else if (task is _ArchiveRerollTask) {
      return math.max(1, task.parentArtifact.finalSize);
    }
    return 1;
  }

  static (int, int)? _taskChunkKey(Object task) {
    if (task is FileAssembleJob) {
      return (task.fileIndex, -1);
    } else if (task is ArchiveMemberAssembleJob) {
      return (task.fileIndex, task.memberIndex);
    }
    return null;
  }

  static String? _taskStatusLabel(Object task) {
    if (task is FileAssembleJob) {
      return task.artifact.path;
    } else if (task is ArchiveMemberAssembleJob) {
      return task.memberName;
    } else if (task is _ArchiveRerollTask) {
      return task.parentArtifact.path;
    }
    return null;
  }

  static void _handleReleaseTaskChunks(
    _AssembleDispatchState state,
    _ReleaseTaskChunksMsg msg,
  ) {
    if (state.shuttingDown || state.completer.isCompleted) return;
    state.releaseUnconsumedBytes(msg.fileIndex, msg.memberIndex);
    if (msg.memberIndex >= 0) {
      state.releaseTaskAddresses(
        state.archiveMemberChunkAddresses.remove((
          msg.fileIndex,
          msg.memberIndex,
        )),
      );
    } else {
      state.releaseTaskAddresses(
        state.fileChunkAddresses.remove(msg.fileIndex),
      );
    }
    state.pumpDispatches();
  }

  static void _handleFileAssembleResult(
    _AssembleDispatchState state,
    _FileAssembleResultMsg msg,
  ) {
    final res = msg.result;
    state.inFlightRerollTasks.removeWhere((t) => t.fileIndex == res.fileIndex);
    if (state.shuttingDown || state.completer.isCompleted) return;
    state.releaseUnconsumedBytes(res.fileIndex, -1);
    state.releaseTaskAddresses(state.fileChunkAddresses.remove(res.fileIndex));
    state.recordTopLevelResult(res);
    state.onWorkerFree(msg.workerId);
  }

  static void _finalizeArchiveContainer(
    _AssembleDispatchState state,
    _ArchiveAssembleContainerInfo info,
  ) {
    state.pendingArchives.remove(info.fileIndex);
    if (info.hasError) {
      for (final r in info.memberResults) {
        r?.precompressedOffHeap?.free();
      }
      info.memberResults.fillRange(0, info.totalMembers, null);
      final failedRes = FileAssembleResult(
        fileIndex: info.fileIndex,
        path: info.parentArtifact.path,
        bytesWritten: 0,
        xxh3Hex: '',
        sha256: '',
        mode: info.parentArtifact.mode,
        success: false,
        error: info.errorMessage ?? 'Failed to assemble archive members',
      );
      state.recordTopLevelResult(failedRes);
      return;
    }

    final rerollTask = _buildArchiveRerollTask(
      info,
      recordTrace: state.recordTrace,
    );
    state.pendingTasks.addFirst(rerollTask);
  }

  static void _handleArchiveMemberResult(
    _AssembleDispatchState state,
    _ArchiveMemberAssembleResultMsg msg,
  ) {
    final memberRes = msg.result;
    if (state.shuttingDown || state.completer.isCompleted) {
      memberRes.precompressedOffHeap?.free();
      return;
    }
    state.releaseUnconsumedBytes(memberRes.fileIndex, memberRes.memberIndex);
    state.releaseTaskAddresses(
      state.archiveMemberChunkAddresses.remove((
        memberRes.fileIndex,
        memberRes.memberIndex,
      )),
    );
    final info = state.pendingArchives[memberRes.fileIndex];
    if (info == null) {
      memberRes.precompressedOffHeap?.free();
      return;
    }
    info.memberResults[memberRes.memberIndex] = memberRes;
    info.completedMembers++;
    if (!memberRes.success) {
      info.hasError = true;
      info.errorMessage ??= memberRes.error;
    }
    if (state.tracer != null && memberRes.traceEvents != null) {
      for (final ev in memberRes.traceEvents!) {
        state.tracer!.addEvent(ev);
      }
    }
    if (info.completedMembers == info.totalMembers) {
      _finalizeArchiveContainer(state, info);
    }
    state.onWorkerFree(msg.workerId);
  }

  static void _handleWorkerMessage(_AssembleDispatchState state, Object? msg) {
    if (msg is List && msg.length >= 2) {
      if (!state.completer.isCompleted) {
        state.completer.completeError(
          StateError('Uncaught isolate error: ${msg[0]}\n${msg[1]}'),
        );
      }
      return;
    }
    if (msg is _ReleaseTaskChunksMsg) {
      _handleReleaseTaskChunks(state, msg);
    } else if (msg is _FileAssembleResultMsg) {
      _handleFileAssembleResult(state, msg);
    } else if (msg is _ArchiveMemberAssembleResultMsg) {
      _handleArchiveMemberResult(state, msg);
    }
  }

  static void _freeRerollTaskEntries(Iterable<Object> tasks) {
    for (final task in tasks) {
      if (task is _ArchiveRerollTask) {
        for (final entry in task.entries) {
          entry.free();
        }
      }
    }
  }

  static void _freeAssembleResources({
    required List<WorkUnit> workUnits,
    required ListQueue<Object> pendingTasks,
    required Set<_ArchiveRerollTask> inFlightRerollTasks,
    required Map<int, _ArchiveAssembleContainerInfo> pendingArchives,
    required OffHeapChunkTable chunkTable,
    required TraceRecorder? tracer,
  }) {
    _freeRerollTaskEntries(workUnits.map((u) => u.task));
    _freeRerollTaskEntries(pendingTasks);
    _freeRerollTaskEntries(inFlightRerollTasks);
    for (final info in pendingArchives.values) {
      for (final r in info.memberResults) {
        r?.precompressedOffHeap?.free();
      }
    }
    tracer?.instant('chunk_table_free', category: 'memory');
    chunkTable.free();
  }

  Future<void> _runAssembleWorkers(_AssembleDispatchState state) async {
    final responsePort = ReceivePort();
    final responseStream = responsePort.asBroadcastStream();
    final workerSendPorts = <SendPort>[];
    final isolates = <Isolate>[];
    final exitPorts = <ReceivePort>[];
    final exitFutures = <Future<void>>[];
    final activeSubscriptions = <StreamSubscription<dynamic>>[];

    state.workerSendPorts = workerSendPorts;
    state.workerInFlightBytes = List<int>.filled(state.numWorkers, 0);
    state.maxTotalOffHeapBytes = math.max(
      state.chunkTable.currentAllocatedBytes + 1024 * 1024 * 1024,
      2560 * 1024 * 1024,
    );

    try {
      await spawnWorkers(
        numWorkers: state.numWorkers,
        entryPoint: _assembleWorkerEntryPoint,
        responsePort: responsePort,
        responseStream: responseStream,
        workerSendPorts: workerSendPorts,
        isolates: isolates,
        exitPorts: exitPorts,
        exitFutures: exitFutures,
        activeSubscriptions: activeSubscriptions,
        onWorkerExited: (workerId) {
          if (!state.shuttingDown && !state.completer.isCompleted) {
            state.completer.completeError(
              StateError(
                'Assembly worker isolate $workerId terminated unexpectedly',
              ),
            );
          }
        },
      );

      final resultSub = responseStream.listen((msg) {
        try {
          _handleWorkerMessage(state, msg);
        } catch (e, st) {
          if (!state.completer.isCompleted) {
            state.completer.completeError(e, st);
          }
        }
      });
      activeSubscriptions.add(resultSub);

      for (int i = 0; i < state.numWorkers; i++) {
        state.idleWorkers.add(i);
      }
      state.pumpDispatches();
      for (final idleId in state.idleWorkers) {
        state.progress?.setWorkerStatus(idleId, 'Idle');
      }

      await state.completer.future;
    } finally {
      state.shuttingDown = true;
      state.allExited = await shutdownWorkerPool(
        workerSendPorts: workerSendPorts,
        isolates: isolates,
        exitFutures: exitFutures,
        exitPorts: exitPorts,
        activeSubscriptions: activeSubscriptions,
        responsePort: responsePort,
      );
      state.tracer?.instant('worker_isolates_exited', category: 'lifecycle');
    }
  }

  static int _compareWorkUnits(WorkUnit a, WorkUnit b) {
    final cmp = b.weight.compareTo(a.weight);
    if (cmp != 0) return cmp;
    final fCmp = a.fileIndex.compareTo(b.fileIndex);
    if (fCmp != 0) return fCmp;
    return a.memberIndex.compareTo(b.memberIndex);
  }

  static bool _hasMultiEntryArchive(
    List<ManifestArtifact> artifactsToUpdate,
    Map<String, List<ManifestArtifact>> targetChildrenByArchive,
  ) {
    for (final a in artifactsToUpdate) {
      if (a.route == RoutingType.archive &&
          (targetChildrenByArchive[a.path]?.length ?? 0) > 1) {
        return true;
      }
    }
    return false;
  }

  /// Assembles and writes [artifactsToUpdate] to disk in parallel using multi-isolate workers
  /// with Balanced Greedy Min-Heap LPT scheduling and dynamic work-stealing.
  /// For archive containers (.jar, .zip), member entries are assembled and deflated in parallel across
  /// worker isolates before being canonically re-rolled with O(1) header+block assembly.
  /// Results are guaranteed to be sorted by [FileAssembleJob.fileIndex].
  Future<List<FileAssembleResult>> assembleFilesParallel({
    required Directory targetDir,
    required List<ManifestArtifact> artifactsToUpdate,
    required ReleaseManifest targetManifest,
    ReleaseManifest? sourceManifest,
    FastPathCache? fastCache,
    Map<String, Uint8List>? inMemoryChunks,
    Map<String, OffHeapChunkRef>? offHeapChunks,
    bool allowArchiveSizeMismatch = false,
    bool evictFromInMemoryChunks = false,
    bool? evictChunksOnComplete,
    Set<String>? retainInMemoryChunkHashes,
    ProgressViewModel? progress,
    TraceRecorder? tracer,
    void Function(FileAssembleResult result, int completed, int total)?
    onProgress,
  }) async {
    if (artifactsToUpdate.isEmpty) return [];

    final recordTrace = tracer != null;
    final effectiveEvict = evictChunksOnComplete ?? evictFromInMemoryChunks;
    final (:topLevelByPath, :childrenByPath) = _indexSourceArtifacts(
      sourceManifest,
    );
    final targetChildrenByArchive = _indexTargetChildrenByArchive(
      targetManifest,
    );
    final hasMultiEntryArchive = _hasMultiEntryArchive(
      artifactsToUpdate,
      targetChildrenByArchive,
    );

    // Build off-heap chunk lookup table (referencing offHeapChunks zero-copy in place)
    final chunkTable = OffHeapChunkTable.fromMap(
      inMemoryChunks,
      offHeapChunks: offHeapChunks,
      evictFromSourceMap: effectiveEvict,
      retainKeys: retainInMemoryChunkHashes,
    );

    final pendingArchives = <int, _ArchiveAssembleContainerInfo>{};
    final pendingTasks = ListQueue<Object>();
    final inFlightRerollTasks = <_ArchiveRerollTask>{};
    final workUnits = <WorkUnit>[];
    _AssembleDispatchState? state;

    try {
      // Fallback to sequential execution in current isolate if single core or single non-archive file
      if (concurrency <= 1 ||
          (artifactsToUpdate.length == 1 && !hasMultiEntryArchive)) {
        return _assembleFilesSequential(
          targetDir: targetDir,
          artifactsToUpdate: artifactsToUpdate,
          targetChildrenByArchive: targetChildrenByArchive,
          sourceTopLevelByPath: topLevelByPath,
          sourceChildrenByPath: childrenByPath,
          fastCache: fastCache,
          chunkTable: chunkTable,
          allowArchiveSizeMismatch: allowArchiveSizeMismatch,
          recordTrace: recordTrace,
          tracer: tracer,
          progress: progress,
          onProgress: onProgress,
        );
      }

      final totalTopLevelFiles = artifactsToUpdate.length;
      final resultsMap = List<FileAssembleResult?>.filled(
        totalTopLevelFiles,
        null,
      );
      final dispatchState = _AssembleDispatchState(
        chunkTable: chunkTable,
        totalTopLevelFiles: totalTopLevelFiles,
        resultsMap: resultsMap,
        pendingArchives: pendingArchives,
        pendingTasks: pendingTasks,
        inFlightRerollTasks: inFlightRerollTasks,
        recordTrace: recordTrace,
        tracer: tracer,
        progress: progress,
        onProgress: onProgress,
      );
      state = dispatchState;

      for (int i = 0; i < totalTopLevelFiles; i++) {
        _planSingleArtifactWork(
          fileIndex: i,
          artifact: artifactsToUpdate[i],
          targetDir: targetDir,
          targetChildrenByArchive: targetChildrenByArchive,
          sourceTopLevelByPath: topLevelByPath,
          sourceChildrenByPath: childrenByPath,
          fastCache: fastCache,
          allowArchiveSizeMismatch: allowArchiveSizeMismatch,
          state: dispatchState,
          workUnits: workUnits,
        );
      }

      if (workUnits.isEmpty) {
        return resultsMap.whereType<FileAssembleResult>().toList();
      }

      workUnits.sort(_compareWorkUnits);
      dispatchState.numWorkers = concurrency.clamp(1, workUnits.length);
      pendingTasks.addAll(workUnits.map((u) => u.task));
      workUnits.clear();
      dispatchState.completedTopLevelFiles = resultsMap
          .whereType<FileAssembleResult>()
          .length;

      await _runAssembleWorkers(dispatchState);

      return resultsMap.whereType<FileAssembleResult>().toList();
    } finally {
      if (state == null || state.allExited) {
        _freeAssembleResources(
          workUnits: workUnits,
          pendingTasks: pendingTasks,
          inFlightRerollTasks: inFlightRerollTasks,
          pendingArchives: pendingArchives,
          chunkTable: chunkTable,
          tracer: tracer,
        );
      }
    }
  }

  static OffHeapChunkRef? _findChunkRef(
    String hash,
    Map<String, OffHeapChunkRef> chunkMap,
  ) {
    if (chunkMap.containsKey(hash)) return chunkMap[hash];
    final clean = cleanHashPrefix(hash);
    if (chunkMap.containsKey(clean)) return chunkMap[clean];
    if (chunkMap.containsKey('xxh128:$clean')) return chunkMap['xxh128:$clean'];
    if (chunkMap.containsKey('xxh3:$clean')) return chunkMap['xxh3:$clean'];
    if (chunkMap.containsKey('sha256:$clean')) return chunkMap['sha256:$clean'];
    return null;
  }

  static void _grabChunkRef(
    String? hash,
    Map<String, OffHeapChunkRef> chunkMap,
    Map<String, OffHeapChunkRef> out,
  ) {
    if (hash == null || hash.isEmpty) return;
    final ref = _findChunkRef(hash, chunkMap);
    if (ref != null) {
      out[hash] = ref;
      out[cleanHashPrefix(hash)] = ref;
    }
  }

  static Map<String, OffHeapChunkRef> _extractRequiredChunkRefs(
    ManifestArtifact artifact,
    Map<String, OffHeapChunkRef> chunkMap,
  ) {
    final map = <String, OffHeapChunkRef>{};
    if (artifact.chunks != null) {
      for (final c in artifact.chunks!) {
        _grabChunkRef(c.hash, chunkMap, map);
      }
    }
    final norm = artifact.normalization;
    if (norm != null) {
      _grabChunkRef(norm.refsHash, chunkMap, map);
      if (norm.refsChunks != null) {
        for (final rc in norm.refsChunks!) {
          _grabChunkRef(rc.hash, chunkMap, map);
        }
      }
    }
    if (artifact.blob != null) {
      _grabChunkRef(artifact.blob!.blobHash, chunkMap, map);
    }
    return map;
  }

  static void _safeChmod(String path, int mode) {
    if (Platform.isWindows) return;
    try {
      if (!FileSystemEntity.isLinkSync(path)) {
        PosixFfi.chmod(path, mode & 0x1FF);
      }
    } catch (_) {}
  }

  static void _tryDeleteFile(File file) {
    try {
      file.deleteSync();
    } catch (_) {}
  }

  static void _tryDeleteLink(Link link) {
    try {
      link.deleteSync();
    } catch (_) {}
  }

  static void _verifyArchiveMemberIntegrity(
    ManifestArtifact child,
    OffHeapBuffer childBuf,
  ) {
    if (childBuf.length != child.finalSize) {
      throw StateError(
        'Archive member size mismatch for ${child.path}: expected ${child.finalSize}, got ${childBuf.length}',
      );
    }
    if (child.finalHash.isNotEmpty && !child.finalHash.startsWith('symlink:')) {
      if (!CryptoFfi.verifySha256(childBuf.asTypedList(), child.finalHash)) {
        throw StateError(
          'Archive member hash mismatch for ${child.path}: expected ${child.finalHash}',
        );
      }
    }
  }

  static FileAssembleResult _assembleDirectoryJob(
    FileAssembleJob job,
    TraceRecorder? tracer,
  ) {
    final destDir = Directory(job.targetPath);
    if (!destDir.existsSync()) {
      destDir.createSync(recursive: true);
    }
    if (job.artifact.mode != null) {
      _safeChmod(destDir.path, job.artifact.mode!);
    }
    return FileAssembleResult(
      fileIndex: job.fileIndex,
      path: job.artifact.path,
      bytesWritten: 0,
      xxh3Hex: '',
      sha256: '',
      mode: job.artifact.mode,
      success: true,
      traceEvents: tracer?.events,
    );
  }

  static FileAssembleResult _assembleSymlinkJob(
    FileAssembleJob job,
    TraceRecorder? tracer,
  ) {
    final linkTarget = _resolveSymlinkTarget(job.artifact);
    final destLink = Link(job.targetPath);
    if (!destLink.parent.existsSync()) {
      destLink.parent.createSync(recursive: true);
    }
    if (FileSystemEntity.isLinkSync(job.targetPath)) {
      _tryDeleteLink(Link(job.targetPath));
    } else if (FileSystemEntity.isDirectorySync(job.targetPath)) {
      throw StateError(
        'Cannot replace existing directory with symlink at ${job.targetPath}',
      );
    } else if (FileSystemEntity.isFileSync(job.targetPath)) {
      _tryDeleteFile(File(job.targetPath));
    }
    destLink.createSync(linkTarget);
    return FileAssembleResult(
      fileIndex: job.fileIndex,
      path: job.artifact.path,
      bytesWritten: linkTarget.length,
      xxh3Hex: '',
      sha256: job.artifact.finalHash,
      mode: job.artifact.mode,
      success: true,
      traceEvents: tracer?.events,
    );
  }

  static Map<String, ArchiveEntry> _extractSingleArchivePassthroughMap(
    FileAssembleJob job,
    List<ManifestArtifact> sortedChildren, {
    required TraceRecorder? tracer,
    required int tid,
  }) {
    final unchangedMembers = job.unchangedArchiveMembers;
    if (unchangedMembers == null ||
        unchangedMembers.isEmpty ||
        _hasDuplicateNormalizedEntryNames(sortedChildren)) {
      return <String, ArchiveEntry>{};
    }
    if (tracer != null) {
      return tracer.traceSync(
        'extract_raw_passthrough_entries',
        () => ArchiveUtil.extractRawCompressedEntriesFromFile(
          File(job.targetPath),
          unchangedMembers,
        ),
        category: 'archive',
        args: {'path': job.artifact.path, 'requested': unchangedMembers.length},
        tid: tid,
      );
    }
    return ArchiveUtil.extractRawCompressedEntriesFromFile(
      File(job.targetPath),
      unchangedMembers,
    );
  }

  static ArchiveEntry _buildSingleArchiveChildEntry(
    ManifestArtifact child,
    Map<String, OffHeapChunkRef>? requiredChunkRefs,
    Map<String, ArchiveEntry> passthroughMap, {
    required TraceRecorder? tracer,
    required int tid,
  }) {
    final decoded = decodeArchivePath(child.path);
    final cleanInternal = sanitizeArchiveEntryName(decoded.internalPath);
    if (cleanInternal == null) {
      throw ArgumentError.value(
        decoded.internalPath,
        'internalPath',
        'Unsafe internal archive path "${decoded.internalPath}"',
      );
    }
    final passthroughEntry = passthroughMap.remove(cleanInternal);
    if (passthroughEntry != null) {
      if ((passthroughEntry.precomputedUncompressedSize ?? -1) ==
          child.finalSize) {
        return passthroughEntry;
      }
      passthroughEntry.free();
    }
    final childBuf = _assembleToOffHeap(
      artifact: child,
      requiredChunkRefs: requiredChunkRefs,
      tracer: tracer,
      tid: tid,
    );
    try {
      _verifyArchiveMemberIntegrity(child, childBuf);
      return ArchiveEntry.offHeap(
        name: cleanInternal,
        offHeapBuffer: childBuf,
        mode: child.mode ?? ArchiveEntry.kDefaultPosixMode,
      );
    } catch (_) {
      childBuf.free();
      rethrow;
    }
  }

  static OffHeapBuffer _assembleSingleArchiveToOffHeap(
    FileAssembleJob job, {
    required TraceRecorder? tracer,
    required int tid,
    void Function()? onChunksConsumed,
  }) {
    final sortedChildren = job.childArtifacts!.toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    final entries = <ArchiveEntry>[];
    final passthroughMap = _extractSingleArchivePassthroughMap(
      job,
      sortedChildren,
      tracer: tracer,
      tid: tid,
    );
    try {
      for (final child in sortedChildren) {
        entries.add(
          _buildSingleArchiveChildEntry(
            child,
            job.requiredChunkRefs,
            passthroughMap,
            tracer: tracer,
            tid: tid,
          ),
        );
      }
      onChunksConsumed?.call();
      if (tracer != null) {
        return tracer.traceSync(
          'create_deterministic_zip',
          () => ArchiveUtil.createDeterministicZipToOffHeap(entries, level: 9),
          category: 'archive',
          args: {'path': job.artifact.path, 'entries': entries.length},
          tid: tid,
        );
      }
      return ArchiveUtil.createDeterministicZipToOffHeap(entries, level: 9);
    } finally {
      for (final e in passthroughMap.values) {
        e.free();
      }
      for (final e in entries) {
        e.free();
      }
    }
  }

  static void _verifyWrittenTempFile(
    File tmpFile,
    ManifestArtifact artifact,
    int actualSize,
    String actualHash,
  ) {
    if (actualSize != artifact.finalSize) {
      _tryDeleteFile(tmpFile);
      throw StateError(
        'Size mismatch on ${artifact.path}: expected ${artifact.finalSize}, got $actualSize',
      );
    }
    if (actualHash != artifact.finalHash) {
      _tryDeleteFile(tmpFile);
      throw StateError(
        'Hash mismatch on ${artifact.path}: expected ${artifact.finalHash}, got $actualHash',
      );
    }
  }

  static void _writeTempFileBytes(
    File tmpFile,
    Uint8List targetBytes, {
    required String traceName,
    required TraceRecorder? tracer,
    required int tid,
  }) {
    if (!tmpFile.parent.existsSync()) {
      tmpFile.parent.createSync(recursive: true);
    } else {
      _safeChmod(tmpFile.parent.path, 0x1C0);
    }
    if (tracer != null) {
      tracer.traceSync(
        traceName,
        () => tmpFile.writeAsBytesSync(targetBytes),
        category: 'io',
        args: {'path': tmpFile.path, 'bytes': targetBytes.length},
        tid: tid,
      );
    } else {
      tmpFile.writeAsBytesSync(targetBytes);
    }
  }

  static void _commitTempFileToTarget(
    File tmpFile,
    File destFile, {
    required int? mode,
    required String traceName,
    required TraceRecorder? tracer,
    required int tid,
  }) {
    if (!destFile.parent.existsSync()) {
      destFile.parent.createSync(recursive: true);
    }
    if (destFile.existsSync()) {
      _safeChmod(destFile.path, 0x1C0);
    }
    if (tracer != null) {
      tracer.traceSync(
        traceName,
        () => atomicRenameWithTombstone(tmpFile, destFile),
        category: 'io',
        args: {'target': destFile.path},
        tid: tid,
      );
    } else {
      atomicRenameWithTombstone(tmpFile, destFile);
    }
    if (mode != null) {
      _safeChmod(destFile.path, mode);
    }
  }

  static FileAssembleResult _writeVerifyAndCommitTempFile({
    required int fileIndex,
    required ManifestArtifact artifact,
    required String targetPath,
    required String tempPath,
    required Uint8List targetBytes,
    required bool verifyFinalSizeAndHash,
    required String writeTraceName,
    required String renameTraceName,
    required TraceRecorder? tracer,
    required int tid,
  }) {
    if (verifyFinalSizeAndHash && targetBytes.length != artifact.finalSize) {
      throw StateError(
        'Size mismatch on ${artifact.path}: expected ${artifact.finalSize}, got ${targetBytes.length}',
      );
    }

    final tmpFile = File(tempPath);
    _writeTempFileBytes(
      tmpFile,
      targetBytes,
      traceName: writeTraceName,
      tracer: tracer,
      tid: tid,
    );

    final actualSize = tmpFile.lengthSync();
    final actualHash = CryptoFfi.computeSha256(targetBytes);
    if (verifyFinalSizeAndHash) {
      _verifyWrittenTempFile(tmpFile, artifact, actualSize, actualHash);
    }

    final destFile = File(targetPath);
    _commitTempFileToTarget(
      tmpFile,
      destFile,
      mode: artifact.mode,
      traceName: renameTraceName,
      tracer: tracer,
      tid: tid,
    );

    final mtimeUs = destFile.statSync().modified.microsecondsSinceEpoch;
    final xxh3Hex = xxh3_128(targetBytes).toHex();
    return FileAssembleResult(
      fileIndex: fileIndex,
      path: artifact.path,
      bytesWritten: targetBytes.length,
      xxh3Hex: xxh3Hex,
      sha256: actualHash,
      mode: artifact.mode,
      mtimeUs: mtimeUs,
      success: true,
      traceEvents: tracer?.events.toList(),
    );
  }

  static FileAssembleResult _processFileAssembleJob(
    FileAssembleJob job, {
    int tid = 1,
    void Function()? onChunksConsumed,
  }) {
    final tracer = job.recordTrace
        ? TraceRecorder(defaultTid: tid, recordMetadata: false)
        : null;

    if (sanitizeArchiveEntryName(job.artifact.path) == null) {
      onChunksConsumed?.call();
      throw ArgumentError.value(
        job.artifact.path,
        'artifact.path',
        'Unsafe or invalid artifact path "${job.artifact.path}"',
      );
    }

    if (job.artifact.route == RoutingType.dir) {
      onChunksConsumed?.call();
      return _assembleDirectoryJob(job, tracer);
    }

    if (job.artifact.route == RoutingType.symlink) {
      onChunksConsumed?.call();
      return _assembleSymlinkJob(job, tracer);
    }

    OffHeapBuffer? targetBuf;
    try {
      final isNonEmptyArchive =
          job.artifact.route == RoutingType.archive &&
          job.childArtifacts != null &&
          job.childArtifacts!.isNotEmpty;
      if (isNonEmptyArchive) {
        targetBuf = _assembleSingleArchiveToOffHeap(
          job,
          tracer: tracer,
          tid: tid,
          onChunksConsumed: onChunksConsumed,
        );
      } else {
        targetBuf = _assembleToOffHeap(
          artifact: job.artifact,
          requiredChunkRefs: job.requiredChunkRefs,
          tracer: tracer,
          tid: tid,
        );
        onChunksConsumed?.call();
      }

      final verifyFinalSizeAndHash =
          !job.allowArchiveSizeMismatch ||
          job.artifact.route != RoutingType.archive;
      return _writeVerifyAndCommitTempFile(
        fileIndex: job.fileIndex,
        artifact: job.artifact,
        targetPath: job.targetPath,
        tempPath: job.tempPath,
        targetBytes: targetBuf.asTypedList(),
        verifyFinalSizeAndHash: verifyFinalSizeAndHash,
        writeTraceName: 'write_file_tmp',
        renameTraceName: 'rename_atomic',
        tracer: tracer,
        tid: tid,
      );
    } finally {
      targetBuf?.free();
    }
  }

  static int _computeBufferCrc32(OffHeapBuffer buf) {
    if (buf.length > 0 && LibdeflateFfi.isCrc32Available) {
      return LibdeflateFfi.crc32Pointer(buf.pointer, buf.length);
    }
    return ArchiveUtil.computeCrc32(buf.asTypedList());
  }

  static ({
    ({int address, int length})? deflatedOffHeap,
    Uint8List? fallbackDeflated,
  })
  _deflateBufferRaw(OffHeapBuffer childBuf) {
    if (LibdeflateFfi.isAvailable) {
      try {
        final deflated = LibdeflateFfi.deflateCompressToOffHeap(
          childBuf.pointer,
          childBuf.length,
          level: 9,
        );
        return (deflatedOffHeap: deflated, fallbackDeflated: null);
      } catch (_) {}
    }
    final fallback = Uint8List.fromList(
      ZLibEncoder(raw: true, level: 9).convert(childBuf.asTypedList()),
    );
    return (deflatedOffHeap: null, fallbackDeflated: fallback);
  }

  static ({OffHeapChunkRef? ref, int method, bool transferred})
  _compressArchiveMemberBuffer({
    required OffHeapBuffer childBuf,
    required String cleanMemberName,
    required TraceRecorder? tracer,
    required int tid,
  }) {
    final uncompressedSize = childBuf.length;
    if (uncompressedSize == 0) {
      return (ref: null, method: 0, transferred: false);
    }

    final (:deflatedOffHeap, :fallbackDeflated) = tracer != null
        ? tracer.traceSync(
            'deflate_compress_member',
            () => _deflateBufferRaw(childBuf),
            category: 'deflate',
            args: {'member': cleanMemberName, 'size': uncompressedSize},
            tid: tid,
          )
        : _deflateBufferRaw(childBuf);

    if (deflatedOffHeap != null) {
      if (deflatedOffHeap.length < uncompressedSize) {
        return (
          ref: OffHeapChunkRef(deflatedOffHeap.address, deflatedOffHeap.length),
          method: 8,
          transferred: false,
        );
      }
      OffHeapBuffer.fromAddress(
        deflatedOffHeap.address,
        deflatedOffHeap.length,
      ).free();
      return (
        ref: OffHeapChunkRef(childBuf.address, childBuf.length),
        method: 0,
        transferred: true,
      );
    }

    if (fallbackDeflated != null &&
        fallbackDeflated.length < uncompressedSize) {
      final offHeap = OffHeapBuffer.fromBytes(
        fallbackDeflated,
        zeroMemory: false,
      );
      return (
        ref: OffHeapChunkRef(offHeap.address, offHeap.length),
        method: 8,
        transferred: false,
      );
    }

    return (
      ref: OffHeapChunkRef(childBuf.address, childBuf.length),
      method: 0,
      transferred: true,
    );
  }

  static ArchiveMemberAssembleResult _processArchiveMemberAssembleJob(
    ArchiveMemberAssembleJob msg, {
    int tid = 1,
    void Function()? onChunksConsumed,
  }) {
    final cleanMemberName = sanitizeArchiveEntryName(msg.memberName);
    if (cleanMemberName == null) {
      onChunksConsumed?.call();
      throw ArgumentError.value(
        msg.memberName,
        'memberName',
        'Unsafe internal archive path "${msg.memberName}"',
      );
    }

    final tracer = msg.recordTrace
        ? TraceRecorder(defaultTid: tid, recordMetadata: false)
        : null;

    final childBuf = _assembleToOffHeap(
      artifact: msg.childArtifact,
      requiredChunkRefs: msg.requiredChunkRefs,
      tracer: tracer,
      tid: tid,
    );
    onChunksConsumed?.call();

    bool childBufTransferred = false;
    bool succeeded = false;
    OffHeapChunkRef? precompressedOffHeap;
    try {
      _verifyArchiveMemberIntegrity(msg.childArtifact, childBuf);
      final uncompressedSize = childBuf.length;
      final crc = _computeBufferCrc32(childBuf);
      final (:ref, :method, :transferred) = _compressArchiveMemberBuffer(
        childBuf: childBuf,
        cleanMemberName: cleanMemberName,
        tracer: tracer,
        tid: tid,
      );
      precompressedOffHeap = ref;
      childBufTransferred = transferred;

      succeeded = true;
      return ArchiveMemberAssembleResult(
        fileIndex: msg.fileIndex,
        memberIndex: msg.memberIndex,
        memberName: cleanMemberName,
        data: Uint8List(0),
        uncompressedSize: uncompressedSize,
        precompressedOffHeap: precompressedOffHeap,
        precomputedCrc32: crc,
        compressionMethod: method,
        mode: msg.childArtifact.mode ?? ArchiveEntry.kDefaultPosixMode,
        success: true,
        traceEvents: tracer?.events.toList(),
      );
    } finally {
      if (!succeeded) {
        precompressedOffHeap?.free();
      }
      if (!childBufTransferred) {
        childBuf.free();
      }
    }
  }

  static FileAssembleResult _processArchiveRerollJob(
    _ArchiveRerollTask msg, {
    int tid = 1,
  }) {
    final tracer = msg.recordTrace
        ? TraceRecorder(defaultTid: tid, recordMetadata: false)
        : null;

    OffHeapBuffer? targetBuf;
    try {
      targetBuf = tracer != null
          ? tracer.traceSync(
              'create_deterministic_zip_reroll',
              () => ArchiveUtil.createDeterministicZipToOffHeap(
                msg.entries,
                level: 9,
              ),
              category: 'archive',
              args: {
                'path': msg.parentArtifact.path,
                'entries': msg.entries.length,
              },
              tid: tid,
            )
          : ArchiveUtil.createDeterministicZipToOffHeap(msg.entries, level: 9);

      return _writeVerifyAndCommitTempFile(
        fileIndex: msg.fileIndex,
        artifact: msg.parentArtifact,
        targetPath: msg.targetPath,
        tempPath: msg.tempPath,
        targetBytes: targetBuf!.asTypedList(),
        verifyFinalSizeAndHash: !msg.allowArchiveSizeMismatch,
        writeTraceName: 'write_reroll_tmp',
        renameTraceName: 'rename_reroll_atomic',
        tracer: tracer,
        tid: tid,
      );
    } finally {
      for (final e in msg.entries) {
        e.free();
      }
      targetBuf?.free();
    }
  }

  static Uint8List? _lookupChunkBytes(
    String hash,
    Map<String, OffHeapChunkRef>? requiredChunkRefs,
  ) {
    if (requiredChunkRefs == null) return null;
    return _findChunkRef(hash, requiredChunkRefs)?.asTypedList();
  }

  static OffHeapBuffer _copyChunksToOffHeap(
    List<Uint8List> resolved,
    int totalLen,
  ) {
    final outBuf = OffHeapBuffer(totalLen, zeroMemory: false);
    if (totalLen > 0) {
      final outView = outBuf.asTypedList();
      var offset = 0;
      for (int i = 0; i < resolved.length; i++) {
        final chunkBytes = resolved[i];
        outView.setRange(offset, offset + chunkBytes.length, chunkBytes);
        offset += chunkBytes.length;
      }
    }
    return outBuf;
  }

  static OffHeapBuffer _concatChunksToOffHeap(
    List<ManifestChunk>? chunks,
    Map<String, OffHeapChunkRef>? requiredChunkRefs, {
    required String Function(String missingHash) missingErrorMessage,
  }) {
    if (chunks == null || chunks.isEmpty) {
      return OffHeapBuffer(0, zeroMemory: false);
    }
    final resolved = <Uint8List>[];
    var totalLen = 0;
    for (int i = 0; i < chunks.length; i++) {
      final chunkBytes = _lookupChunkBytes(chunks[i].hash, requiredChunkRefs);
      if (chunkBytes == null) {
        throw StateError(missingErrorMessage(chunks[i].hash));
      }
      resolved.add(chunkBytes);
      totalLen += chunkBytes.length;
    }
    return _copyChunksToOffHeap(resolved, totalLen);
  }

  static OffHeapBuffer? _tryConcatChunksToOffHeap(
    List<ManifestChunk>? chunks,
    Map<String, OffHeapChunkRef>? requiredChunkRefs,
  ) {
    if (chunks == null || chunks.isEmpty) return null;
    final resolved = <Uint8List>[];
    var totalLen = 0;
    for (int i = 0; i < chunks.length; i++) {
      final chunkBytes = _lookupChunkBytes(chunks[i].hash, requiredChunkRefs);
      if (chunkBytes == null) return null;
      resolved.add(chunkBytes);
      totalLen += chunkBytes.length;
    }
    return _copyChunksToOffHeap(resolved, totalLen);
  }

  static OffHeapBuffer _resolveNormalizedRefsBuffer(
    ManifestArtifact artifact,
    NormalizationMetadata norm,
    Map<String, OffHeapChunkRef>? requiredChunkRefs,
  ) {
    final fromChunks = _tryConcatChunksToOffHeap(
      norm.refsChunks,
      requiredChunkRefs,
    );
    if (fromChunks != null) return fromChunks;

    final refsHash = norm.refsHash;
    final compressedRefs = refsHash.isNotEmpty
        ? _lookupChunkBytes(refsHash, requiredChunkRefs)
        : null;
    if (compressedRefs == null) {
      if (norm.refsChunks != null && norm.refsChunks!.isNotEmpty) {
        throw StateError('Missing B_refs chunks for ${artifact.path}');
      }
      throw StateError('Missing B_refs chunk ($refsHash) for ${artifact.path}');
    }
    final decomp = TriPathDispatcher.decompressZstdToOffHeap(compressedRefs);
    return OffHeapBuffer.fromAddress(decomp.address, decomp.length);
  }

  static OffHeapBuffer _applyZucchiniMerge(
    ManifestArtifact artifact,
    OffHeapBuffer skelBuf,
    OffHeapBuffer refsBuf, {
    required TraceRecorder? tracer,
    required int tid,
  }) {
    final mergeResult = tracer != null
        ? tracer.traceSync(
            'zucchini_merge',
            () => ZucchiniRunner.mergeInPlacePointer(
              skelBuf.pointer,
              skelBuf.length,
              refsBuf.pointer,
              refsBuf.length,
            ),
            category: 'zucchini',
            args: {'path': artifact.path},
            tid: tid,
          )
        : ZucchiniRunner.mergeInPlacePointer(
            skelBuf.pointer,
            skelBuf.length,
            refsBuf.pointer,
            refsBuf.length,
          );
    if (!mergeResult.success) {
      throw StateError(
        'zucchini merge failed on ${artifact.path}: ${mergeResult.errorMessage}',
      );
    }
    if (mergeResult.outputAddress != 0) {
      final resized = OffHeapBuffer.fromAddress(
        mergeResult.outputAddress,
        mergeResult.outputLength,
      );
      skelBuf.free();
      return resized;
    }
    return skelBuf;
  }

  static OffHeapBuffer _assembleNormalizedCdcToOffHeap({
    required ManifestArtifact artifact,
    required Map<String, OffHeapChunkRef>? requiredChunkRefs,
    required TraceRecorder? tracer,
    required int tid,
  }) {
    var outBuf = _concatChunksToOffHeap(
      artifact.chunks,
      requiredChunkRefs,
      missingErrorMessage: (h) =>
          'Missing skeleton chunk $h for ${artifact.path}',
    );
    try {
      final norm = artifact.normalization;
      final hasRefs =
          norm != null &&
          (norm.refsHash.isNotEmpty ||
              (norm.refsChunks != null && norm.refsChunks!.isNotEmpty));
      if (!hasRefs) {
        return outBuf;
      }

      final refsBuf = _resolveNormalizedRefsBuffer(
        artifact,
        norm,
        requiredChunkRefs,
      );
      try {
        if (refsBuf.length > 0) {
          outBuf = _applyZucchiniMerge(
            artifact,
            outBuf,
            refsBuf,
            tracer: tracer,
            tid: tid,
          );
        }
        return outBuf;
      } finally {
        refsBuf.free();
      }
    } catch (_) {
      outBuf.free();
      rethrow;
    }
  }

  static OffHeapBuffer _assembleBlobToOffHeap(
    ManifestArtifact artifact,
    Map<String, OffHeapChunkRef>? requiredChunkRefs,
  ) {
    final blobHash = artifact.blob?.blobHash ?? '';
    final compressedBlob = _lookupChunkBytes(blobHash, requiredChunkRefs);
    if (compressedBlob == null) {
      throw StateError(
        'Missing compressed blob ($blobHash) for ${artifact.path}',
      );
    }
    final decomp = TriPathDispatcher.decompressZstdToOffHeap(compressedBlob);
    return OffHeapBuffer.fromAddress(decomp.address, decomp.length);
  }

  static OffHeapBuffer _assembleToOffHeap({
    required ManifestArtifact artifact,
    Map<String, OffHeapChunkRef>? requiredChunkRefs,
    TraceRecorder? tracer,
    int tid = 1,
  }) {
    return switch (artifact.route) {
      RoutingType.cdc => _concatChunksToOffHeap(
        artifact.chunks,
        requiredChunkRefs,
        missingErrorMessage: (h) =>
            'Missing chunk $h for cdc artifact ${artifact.path}',
      ),
      RoutingType.normalizedCdc => _assembleNormalizedCdcToOffHeap(
        artifact: artifact,
        requiredChunkRefs: requiredChunkRefs,
        tracer: tracer,
        tid: tid,
      ),
      RoutingType.blob => _assembleBlobToOffHeap(artifact, requiredChunkRefs),
      RoutingType.archive ||
      RoutingType.dir ||
      RoutingType.symlink => throw UnsupportedError(
        'Unknown routing type ${artifact.routingType} on ${artifact.path}',
      ),
    };
  }

  static void _runWorkerFileResultTask(
    SendPort sendPort,
    int workerId, {
    required int fileIndex,
    required ManifestArtifact artifact,
    required FileAssembleResult Function() action,
  }) {
    try {
      final result = action();
      final _FileAssembleResultMsg resMsg = (
        workerId: workerId,
        result: result,
      );
      sendPort.send(resMsg);
    } catch (e, st) {
      final _FileAssembleResultMsg errMsg = (
        workerId: workerId,
        result: FileAssembleResult.failure(
          fileIndex: fileIndex,
          artifact: artifact,
          error: e,
          stackTrace: st,
        ),
      );
      sendPort.send(errMsg);
    }
  }

  static void _handleWorkerFileJob(
    FileAssembleJob message,
    SendPort sendPort,
    int workerId,
    int workerTid,
  ) {
    _runWorkerFileResultTask(
      sendPort,
      workerId,
      fileIndex: message.fileIndex,
      artifact: message.artifact,
      action: () => _processFileAssembleJob(
        message,
        tid: workerTid,
        onChunksConsumed: () {
          final _ReleaseTaskChunksMsg releaseMsg = (
            fileIndex: message.fileIndex,
            memberIndex: -1,
          );
          sendPort.send(releaseMsg);
        },
      ),
    );
  }

  static void _handleWorkerArchiveMemberJob(
    ArchiveMemberAssembleJob message,
    SendPort sendPort,
    int workerId,
    int workerTid,
  ) {
    try {
      final result = _processArchiveMemberAssembleJob(
        message,
        tid: workerTid,
        onChunksConsumed: () {
          final _ReleaseTaskChunksMsg releaseMsg = (
            fileIndex: message.fileIndex,
            memberIndex: message.memberIndex,
          );
          sendPort.send(releaseMsg);
        },
      );
      final _ArchiveMemberAssembleResultMsg resMsg = (
        workerId: workerId,
        result: result,
      );
      sendPort.send(resMsg);
    } catch (e, st) {
      final _ArchiveMemberAssembleResultMsg errMsg = (
        workerId: workerId,
        result: ArchiveMemberAssembleResult(
          fileIndex: message.fileIndex,
          memberIndex: message.memberIndex,
          memberName: message.memberName,
          data: Uint8List(0),
          mode: ArchiveEntry.kDefaultPosixMode,
          success: false,
          error: e.toString(),
          stackTrace: st.toString(),
        ),
      );
      sendPort.send(errMsg);
    }
  }

  static void _handleWorkerArchiveRerollJob(
    _ArchiveRerollTask message,
    SendPort sendPort,
    int workerId,
    int workerTid,
  ) {
    _runWorkerFileResultTask(
      sendPort,
      workerId,
      fileIndex: message.fileIndex,
      artifact: message.parentArtifact,
      action: () => _processArchiveRerollJob(message, tid: workerTid),
    );
  }

  static void _assembleWorkerEntryPoint(WorkerInitMsg init) {
    final (sendPort, workerId) = init;
    final commandPort = ReceivePort();
    sendPort.send((workerId, commandPort.sendPort));
    final workerTid = workerId + 2;

    commandPort.listen((message) {
      if (message is FileAssembleJob) {
        _handleWorkerFileJob(message, sendPort, workerId, workerTid);
      } else if (message is ArchiveMemberAssembleJob) {
        _handleWorkerArchiveMemberJob(message, sendPort, workerId, workerTid);
      } else if (message is _ArchiveRerollTask) {
        _handleWorkerArchiveRerollJob(message, sendPort, workerId, workerTid);
      } else if (message == null) {
        ZstdFfi.freeContext();
        LibdeflateFfi.freeContext();
        commandPort.close();
        Isolate.current.kill();
      }
    });
  }
}
