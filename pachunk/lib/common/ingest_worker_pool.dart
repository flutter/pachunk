import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../cas_storage.dart';
import '../fastcdc.dart';
import '../manifest_model.dart';
import '../src/ffi/libdeflate_ffi.dart';
import '../src/ffi/posix_ffi.dart';
import '../src/ffi/zstd_ffi.dart';
import '../tri_path_dispatcher.dart';
import '../xxh3_128.dart';
import '../zucchini_process.dart';
import 'archive_util.dart';
import 'binary_partition_util.dart';
import 'progress_view_model.dart';
import 'project_profile.dart';
import 'schema.dart';
import 'tracing.dart';
import 'worker_pool.dart';

/// Represents an individual processed FastCDC / CAS chunk payload.
class ProcessedChunk {
  final Uint8List hashBlob;
  final String hashHex;
  final Uint8List data;
  final int size;
  final bool stagedInCas;

  ProcessedChunk({
    required this.hashBlob,
    required this.hashHex,
    required this.data,
    required this.size,
    this.stagedInCas = false,
  });
}

/// Threshold (256 KB) above which a normalized binary's pointer table (B_refs)
/// is FastCDC-chunked for sub-table delta deduplication.
const int kRefsCdcThresholdBytes = 256 * 1024;

/// Represents the processed ingestion result for a single artifact payload.
class ProcessedArtifactPayload {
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

  // Normalized CDC fields
  final String? engineName;
  final int? skeletonSize;
  final String? skeletonHash;
  final int? refsSize;
  final String? refsHash;
  final String? refsUrl;
  final Uint8List? compressedRefs;
  final bool refsStagedInCas;
  final List<ProcessedChunk>? refsChunks;

  // Blob fields
  final int? compressedSize;
  final String? compressionAlgorithm;
  final String? blobHash;
  final String? blobUrl;
  final Uint8List? compressedBlob;
  final bool blobStagedInCas;

  // CDC / Normalized CDC chunks
  final List<ProcessedChunk>? chunks;

  RoutingType get route => RoutingType.fromString(routingType);

  ProcessedArtifactPayload({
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
    this.engineName,
    this.skeletonSize,
    this.skeletonHash,
    this.refsSize,
    this.refsHash,
    this.refsUrl,
    this.compressedRefs,
    this.refsStagedInCas = false,
    this.refsChunks,
    this.compressedSize,
    this.compressionAlgorithm,
    this.blobHash,
    this.blobUrl,
    this.compressedBlob,
    this.blobStagedInCas = false,
    this.chunks,
  });

  ManifestArtifact toManifestArtifact() {
    return ManifestArtifact(
      path: path,
      routingType: routingType,
      finalSize: finalSize,
      finalHash: finalHash,
      mode: mode,
      component: component,
      subComponent: subComponent,
      hostOs: hostOs,
      hostArch: hostArch,
      targetAbi: targetAbi,
      buildMode: buildMode,
      isRequired: isRequired,
      isDebugSymbol: isDebugSymbol,
      normalization: engineName != null
          ? NormalizationMetadata(
              engine: engineName!,
              skeletonSize: skeletonSize ?? 0,
              skeletonHash: skeletonHash ?? '',
              refsSize: refsSize ?? 0,
              refsHash: refsHash ?? '',
              refsUrl: refsUrl ?? '',
              refsChunks: refsChunks
                  ?.map((c) => ManifestChunk(hash: c.hashHex, size: c.size))
                  .toList(),
            )
          : null,
      chunks: chunks
          ?.map((c) => ManifestChunk(hash: c.hashHex, size: c.size))
          .toList(),
      blob: blobHash != null
          ? BlobMetadata(
              compressedSize: compressedSize ?? 0,
              compressionAlgorithm: compressionAlgorithm ?? 'zstd',
              blobHash: blobHash!,
              blobUrl: blobUrl ?? '',
            )
          : null,
    );
  }
}

/// Ingestion job for a single file on disk to be processed across worker isolates.
class FileIngestJob {
  final int fileIndex;
  final String filePath;
  final String relativePath;
  final String cdnBaseUrl;
  final String version;
  final bool recordTrace;
  final int? fileSize;
  final int? offHeapAddress;
  final int? offHeapLength;
  final int zstdLevel;
  final int deflateLevel;
  final String? hostOs;
  final String? hostArch;
  final String profileId;
  final FastCdcConfig fastCdcConfig;
  final String? casDirPath;

  FileIngestJob({
    required this.fileIndex,
    required this.filePath,
    required this.relativePath,
    required this.cdnBaseUrl,
    required this.version,
    this.recordTrace = false,
    this.fileSize,
    this.offHeapAddress,
    this.offHeapLength,
    this.zstdLevel = 15,
    this.deflateLevel = 9,
    this.hostOs,
    this.hostArch,
    this.profileId = 'flutter',
    this.fastCdcConfig = const FastCdcConfig(),
    this.casDirPath,
  });

  /// Creates a file ingestion job from an in-memory [OffHeapBuffer].
  factory FileIngestJob.fromOffHeap({
    required int fileIndex,
    required String relativePath,
    required String cdnBaseUrl,
    required String version,
    required OffHeapBuffer buffer,
    bool recordTrace = false,
    int zstdLevel = 15,
    int deflateLevel = 9,
    String? hostOs,
    String? hostArch,
    String profileId = 'flutter',
    FastCdcConfig fastCdcConfig = const FastCdcConfig(),
    String? casDirPath,
  }) {
    return FileIngestJob(
      fileIndex: fileIndex,
      filePath: '',
      relativePath: relativePath,
      cdnBaseUrl: cdnBaseUrl,
      version: version,
      recordTrace: recordTrace,
      fileSize: buffer.length,
      offHeapAddress: buffer.address,
      offHeapLength: buffer.length,
      zstdLevel: zstdLevel,
      deflateLevel: deflateLevel,
      hostOs: hostOs,
      hostArch: hostArch,
      profileId: profileId,
      fastCdcConfig: fastCdcConfig,
      casDirPath: casDirPath,
    );
  }
}

/// Result of processing a file ingestion job across worker isolates.
class FileIngestResult {
  final int fileIndex;
  final String relativePath;
  final int originalFileSize;
  final List<ProcessedArtifactPayload> artifacts;
  final List<TraceEvent>? traceEvents;
  final int normalizedCdcCount;
  final int directCdcCount;
  final int blobCount;

  FileIngestResult({
    required this.fileIndex,
    required this.relativePath,
    required this.originalFileSize,
    required this.artifacts,
    this.traceEvents,
    this.normalizedCdcCount = 0,
    this.directCdcCount = 0,
    this.blobCount = 0,
  });
}

typedef _FileIngestResultMsg = ({
  int workerId,
  FileIngestResult? result,
  String? error,
  String? stackTrace,
});

typedef _ArchiveMemberIngestTask = ({
  int fileIndex,
  int memberIndex,
  String path,
  int? memberBytesAddress,
  int? memberBytesLength,
  Uint8List? bytes,
  int? mode,
  String cdnBaseUrl,
  String version,
  int zstdLevel,
  int deflateLevel,
  String? hostOs,
  String? hostArch,
  String profileId,
  FastCdcConfig fastCdcConfig,
  String? casDirPath,
});

typedef _ArchiveMemberIngestResultMsg = ({
  int workerId,
  int fileIndex,
  int memberIndex,
  ProcessedArtifactPayload? payload,
  Uint8List? precompressedData,
  int? precomputedCrc32,
  int? compressionMethod,
  String? error,
  String? stackTrace,
});

typedef _BinarySectionIngestTask = ({
  int fileIndex,
  int sectionIndex,
  String path,
  Uint8List data,
  List<(int, int)>? boundaries,
  FastCdcConfig fastCdcConfig,
  String? casDirPath,
});

typedef _BinarySectionIngestResultMsg = ({
  int workerId,
  int fileIndex,
  int sectionIndex,
  List<ProcessedChunk> chunks,
  String? error,
  String? stackTrace,
});

class _ArchiveContainerInfo {
  final FileIngestJob job;
  final int originalFileSize;
  final List<ArchiveEntry> sortedEntries;
  final List<ProcessedArtifactPayload?> memberResults;
  int completedMembers = 0;
  int get totalMembers => sortedEntries.length;

  _ArchiveContainerInfo({
    required this.job,
    required this.originalFileSize,
    required this.sortedEntries,
  }) : memberResults = List<ProcessedArtifactPayload?>.filled(
         sortedEntries.length,
         null,
       );
}

class _PartitionedBinaryInfo {
  final FileIngestJob job;
  final OffHeapBuffer offHeap;
  final bool hasOffHeapInput;
  final int fileMode;
  final int totalSections;
  final bool isNormalized;
  final Uint8List skeletonBytes;
  final Uint8List refsBytes;
  final List<_BinarySectionIngestResultMsg?> sectionResults;
  int completedSections = 0;

  _PartitionedBinaryInfo({
    required this.job,
    required this.offHeap,
    required this.hasOffHeapInput,
    required this.fileMode,
    required this.totalSections,
    required this.isNormalized,
    required this.skeletonBytes,
    required this.refsBytes,
  }) : sectionResults = List<_BinarySectionIngestResultMsg?>.filled(
         totalSections,
         null,
       );
}

const int _kMaxMainUnrollBytes = 256 * 1024 * 1024;

class _IngestPoolState {
  final int totalJobs;
  final List<FileIngestResult?> resultsMap;
  final Map<int, _ArchiveContainerInfo> archiveContainers = {};
  final Map<int, _PartitionedBinaryInfo> partitionedBinaries = {};
  final List<WorkUnit> workUnits = [];
  final ListQueue<Object> pendingTasks = ListQueue<Object>();
  final List<SendPort> workerSendPorts = [];
  final Completer<void> completer = Completer<void>();
  final ProgressViewModel? progress;
  final void Function(FileIngestResult result, int completed, int total)?
  onProgress;
  final Set<String> seenChunkHashes = <String>{};
  final Set<int> retiredWorkers = <int>{};

  int activeUnrolledBytes = 0;
  int completedJobs = 0;
  int totalChunks = 0;
  int uniqueChunks = 0;
  int dedupedBytes = 0;
  bool shuttingDown = false;

  _IngestPoolState({
    required this.totalJobs,
    required int maxFileIndex,
    this.progress,
    this.onProgress,
  }) : resultsMap = List<FileIngestResult?>.filled(maxFileIndex + 1, null);

  static ({int totalChunks, int uniqueChunks, int dedupedBytes})
  accumulateArtifactChunkStats(
    FileIngestResult res,
    Set<String> seenHashes, {
    required int currentTotalChunks,
    required int currentUniqueChunks,
    required int currentDedupedBytes,
  }) {
    var total = currentTotalChunks;
    var unique = currentUniqueChunks;
    var deduped = currentDedupedBytes;

    void recordHashAndSize(String hashHex, int size) {
      total++;
      if (seenHashes.add(CasPool.sanitizeHash(hashHex))) {
        unique++;
      } else {
        deduped += size;
      }
    }

    for (final artifact in res.artifacts) {
      final rChunks = artifact.refsChunks;
      if (rChunks != null && rChunks.isNotEmpty) {
        for (final c in rChunks) {
          recordHashAndSize(c.hashHex, c.size);
        }
      } else if (artifact.refsHash != null &&
          artifact.refsHash!.isNotEmpty &&
          (artifact.compressedRefs != null || artifact.refsStagedInCas)) {
        recordHashAndSize(
          artifact.refsHash!,
          artifact.refsSize ?? artifact.compressedRefs?.length ?? 0,
        );
      }

      final pChunks = artifact.chunks;
      if (pChunks != null && pChunks.isNotEmpty) {
        for (final c in pChunks) {
          recordHashAndSize(c.hashHex, c.size);
        }
      }

      if (artifact.route == RoutingType.blob &&
          artifact.blobHash != null &&
          artifact.blobHash!.isNotEmpty &&
          (artifact.compressedBlob != null || artifact.blobStagedInCas)) {
        recordHashAndSize(
          artifact.blobHash!,
          artifact.compressedSize ?? artifact.compressedBlob?.length ?? 0,
        );
      }
    }

    return (totalChunks: total, uniqueChunks: unique, dedupedBytes: deduped);
  }

  void recordCompletedFile(FileIngestResult res) {
    resultsMap[res.fileIndex] = res;
    completedJobs++;
    final updated = accumulateArtifactChunkStats(
      res,
      seenChunkHashes,
      currentTotalChunks: totalChunks,
      currentUniqueChunks: uniqueChunks,
      currentDedupedBytes: dedupedBytes,
    );
    totalChunks = updated.totalChunks;
    uniqueChunks = updated.uniqueChunks;
    dedupedBytes = updated.dedupedBytes;
    onProgress?.call(res, completedJobs, totalJobs);
    progress?.recordIngestProgress(
      items: 1,
      bytes: res.originalFileSize,
      totalChunks: totalChunks,
      uniqueChunks: uniqueChunks,
      dedupedBytes: dedupedBytes,
      detail: res.relativePath,
    );
  }

  void completeIfDone() {
    if (completedJobs == totalJobs && !completer.isCompleted) {
      completer.complete();
    }
  }

  void failWithError(Object error, [StackTrace? stackTrace]) {
    if (!completer.isCompleted) {
      completer.completeError(error, stackTrace);
    }
  }

  void dispatchNext(int workerId) {
    if (shuttingDown || completer.isCompleted) return;
    if (pendingTasks.isNotEmpty) {
      final nextTask = pendingTasks.removeFirst();
      workerSendPorts[workerId].send(nextTask);
      progress?.setWorkerStatus(workerId, _describeIngestTask(nextTask));
    } else {
      retiredWorkers.add(workerId);
      workerSendPorts[workerId].send(null);
      progress?.setWorkerStatus(workerId, 'Idle');
    }
  }

  static String _describeIngestTask(Object task) => switch (task) {
    FileIngestJob(:final relativePath) => relativePath,
    _ArchiveMemberIngestTask(:final path) => path,
    _BinarySectionIngestTask(:final path, :final sectionIndex) =>
      '$path [$sectionIndex]',
    _ => '',
  };
}

/// Multi-isolate ingestion worker pool operations on [WorkerPool].
extension IngestWorkerPool on WorkerPool {
  static ({int size, Uint8List? headerBytes}) _readJobSizeAndHeader(
    FileIngestJob job,
  ) {
    final offHeapAddr = job.offHeapAddress;
    final offHeapLen = job.offHeapLength ?? 0;
    if (offHeapAddr != null && offHeapAddr != 0) {
      final headerBytes = offHeapLen > 0
          ? Pointer<Uint8>.fromAddress(offHeapAddr)
                .asTypedList(offHeapLen < 64 ? offHeapLen : 64)
          : null;
      final size = (job.fileSize != null && job.fileSize! > 0)
          ? job.fileSize!
          : offHeapLen;
      return (size: size, headerBytes: headerBytes);
    }
    return _probeFileSizeAndHeader(
      job.filePath,
      job.relativePath,
      job.fileSize ?? 0,
    );
  }

  static ({int size, Uint8List? headerBytes}) _probeFileSizeAndHeader(
    String filePath,
    String relativePath,
    int initialSize,
  ) {
    if (filePath.isEmpty) return (size: initialSize, headerBytes: null);
    final lowerRel = relativePath.toLowerCase();
    if (initialSize > 0 &&
        (lowerRel.endsWith('.jar') ||
            lowerRel.endsWith('.zip') ||
            isKnownTextOrSourcePath(relativePath))) {
      return (size: initialSize, headerBytes: null);
    }
    RandomAccessFile? raf;
    var size = initialSize;
    Uint8List? headerBytes;
    try {
      raf = File(filePath).openSync(mode: FileMode.read);
      if (size == 0) size = raf.lengthSync();
      headerBytes = raf.readSync(64);
    } catch (_) {
      // Fall back to initialSize and null headerBytes.
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
    }
    return (size: size, headerBytes: headerBytes);
  }

  /// Computes the estimated processing weight for a file job using multiplier weights:
  /// - Archive containers: 2.5x
  /// - Binaries (PE/ELF/Mach-O): 1.8x
  /// - Other: 1.0x
  static double computeJobWeight(FileIngestJob job) {
    final (:size, :headerBytes) = _readJobSizeAndHeader(job);
    final classifier = ProjectProfile.byId(job.profileId).classifier;
    final routing = classifier.classifyRoutingType(
      job.relativePath,
      headerBytes: headerBytes,
    );
    final multiplier = switch (routing) {
      RoutingType.archive => 2.5,
      RoutingType.normalizedCdc => 1.8,
      _ => 1.0,
    };
    return size * multiplier;
  }

  static bool _hasOffHeapInput(FileIngestJob job) {
    return job.offHeapAddress != null &&
        job.offHeapAddress != 0 &&
        job.offHeapLength != null;
  }

  static OffHeapBuffer _openJobOffHeap(
    FileIngestJob job, {
    required bool checkExists,
  }) {
    if (_hasOffHeapInput(job)) {
      return OffHeapBuffer.fromAddress(job.offHeapAddress!, job.offHeapLength!);
    }
    if (job.filePath.isNotEmpty &&
        (!checkExists || File(job.filePath).existsSync())) {
      return OffHeapBuffer.fromFile(File(job.filePath));
    }
    return OffHeapBuffer(0);
  }

  static int _resolveJobSize(FileIngestJob job) {
    final knownSize = job.fileSize ?? job.offHeapLength ?? 0;
    if (knownSize > 0 || job.filePath.isEmpty) return knownSize;
    final file = File(job.filePath);
    if (!file.existsSync()) return 0;
    try {
      return file.lengthSync();
    } catch (_) {
      return 0;
    }
  }

  static int _resolveEffectiveFileMode(
    String filePath,
    String relativePath,
    Uint8List headerBytes,
  ) {
    final rawMode = (filePath.isNotEmpty && File(filePath).existsSync())
        ? File(filePath).statSync().mode
        : ArchiveEntry.kDefaultPosixMode;
    return ArchiveUtil.determineEffectiveMode(
      relativePath,
      headerBytes,
      rawMode,
    );
  }

  static bool _hasValidUniqueArchiveEntryNames(List<ArchiveEntry> entries) {
    final seenNames = <String>{};
    for (final entry in entries) {
      final cleanName = sanitizeArchiveEntryName(entry.name);
      if (cleanName == null || !seenNames.add(cleanName)) {
        return false;
      }
    }
    return true;
  }

  static String _encodeUrlPath(String relPath) {
    return relPath
        .replaceAll(kPathSeparatorUnit, '/')
        .split('/')
        .map(Uri.encodeComponent)
        .join('/');
  }

  static List<ProcessedChunk> _sliceChunksFromBoundaries(
    Uint8List bytes,
    List<(int, int)> boundaries, {
    String? casDirPath,
    Set<String>? knownStagedHashes,
  }) {
    final chunks = <ProcessedChunk>[];
    for (final (start, end) in boundaries) {
      final chunkSlice = Uint8List.sublistView(bytes, start, end + 1);
      final digest = xxh3_128(chunkSlice);
      final hashHex = digest.toString();
      if (casDirPath != null) {
        CasPool.stageBytesToDir(
          casDirPath,
          hashHex,
          chunkSlice,
          knownStagedHashes: knownStagedHashes,
        );
        chunks.add(
          ProcessedChunk(
            hashBlob: digest.toBytes(),
            hashHex: hashHex,
            data: Uint8List(0),
            size: chunkSlice.length,
            stagedInCas: true,
          ),
        );
      } else {
        final isolated = Uint8List.fromList(chunkSlice);
        chunks.add(
          ProcessedChunk(
            hashBlob: digest.toBytes(),
            hashHex: hashHex,
            data: isolated,
            size: isolated.length,
          ),
        );
      }
    }
    return chunks;
  }

  /// Content-defined boundaries of [bytes] under [cdc] (MSF page slicing for
  /// `.pdb`). [cdc] is required so no ingestion route can silently fall back
  /// to the production defaults.
  static List<(int, int)> _computeCdcBoundaries(
    String path,
    Uint8List bytes,
    FastCdcConfig cdc,
  ) {
    return path.toLowerCase().endsWith('.pdb')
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
  }

  static ArtifactClassification _classifyJobTag({
    required String profileId,
    required String relativePath,
    String? hostOs,
    String? hostArch,
  }) {
    final classifier = ProjectProfile.byId(profileId).classifier;
    final baseTag = classifier.classifyArtifact(relativePath);
    return (
      component: baseTag.component,
      subComponent: baseTag.subComponent,
      hostOs: hostOs ?? baseTag.hostOs,
      hostArch: hostArch ?? baseTag.hostArch,
      targetAbi: baseTag.targetAbi,
      buildMode: baseTag.buildMode,
      isRequired: baseTag.isRequired,
      isDebugSymbol: baseTag.isDebugSymbol,
    );
  }

  static ({int normCdc, int dirCdc, int blbCount}) _countRoutingTypes(
    Iterable<ProcessedArtifactPayload> artifacts,
  ) {
    var normCdc = 0;
    var dirCdc = 0;
    var blbCount = 0;
    for (final m in artifacts) {
      switch (m.route) {
        case RoutingType.normalizedCdc:
          normCdc++;
        case RoutingType.cdc:
          dirCdc++;
        case RoutingType.blob:
          blbCount++;
        case RoutingType.archive || RoutingType.dir || RoutingType.symlink:
          break;
      }
    }
    return (normCdc: normCdc, dirCdc: dirCdc, blbCount: blbCount);
  }

  static ({
    Uint8List? compressedRefs,
    bool refsStagedInCas,
    int refsSize,
    String refsHashHex,
    String refsUrl,
    List<ProcessedChunk>? refsChunks,
  })
  _compressRefsMetadata({
    required String path,
    required Uint8List rawRefsBytes,
    required String cdnBaseUrl,
    required String version,
    required int zstdLevel,
    required FastCdcConfig fastCdcConfig,
    String? casDirPath,
    Set<String>? knownStagedHashes,
  }) {
    final refsRelPath = '$path.refs.zstd';
    final refsUrl = '$cdnBaseUrl/refs/$version/${_encodeUrlPath(refsRelPath)}';
    if (rawRefsBytes.length > kRefsCdcThresholdBytes) {
      final refsChunks = _sliceChunksFromBoundaries(
        rawRefsBytes,
        FastCDC.computeBoundaries(
          rawRefsBytes,
          minSize: fastCdcConfig.minSize,
          avgSize: fastCdcConfig.avgSize,
          maxSize: fastCdcConfig.maxSize,
          maskS: fastCdcConfig.maskS,
          maskL: fastCdcConfig.maskL,
          gearSeed: fastCdcConfig.gearSeed,
          shift: fastCdcConfig.shift,
          gearTable: fastCdcConfig.gearTable,
        ),
        casDirPath: casDirPath,
        knownStagedHashes: knownStagedHashes,
      );
      final refsHashHex = xxh3_128(rawRefsBytes).toString();
      return (
        compressedRefs: null,
        refsStagedInCas: false,
        refsSize: rawRefsBytes.length,
        refsHashHex: refsHashHex,
        refsUrl: refsUrl,
        refsChunks: refsChunks,
      );
    }

    final zLevel = rawRefsBytes.length > 50 * 1024 * 1024 ? 9 : zstdLevel;
    final compressedRefs = TriPathDispatcher.compressZstd(
      rawRefsBytes,
      level: zLevel,
    );
    final refsSize = compressedRefs.length;
    final refsHashHex = xxh3_128(compressedRefs).toString();
    if (casDirPath != null) {
      CasPool.stageBytesToDir(
        casDirPath,
        refsHashHex,
        compressedRefs,
        knownStagedHashes: knownStagedHashes,
      );
      return (
        compressedRefs: null,
        refsStagedInCas: true,
        refsSize: refsSize,
        refsHashHex: refsHashHex,
        refsUrl: refsUrl,
        refsChunks: null,
      );
    }
    return (
      compressedRefs: compressedRefs,
      refsStagedInCas: false,
      refsSize: refsSize,
      refsHashHex: refsHashHex,
      refsUrl: refsUrl,
      refsChunks: null,
    );
  }

  static bool _isMultiEntryArchiveOrLargeBinaryCandidate(FileIngestJob job) {
    final classifier = ProjectProfile.byId(job.profileId).classifier;
    final routing = classifier.classifyRoutingType(job.relativePath);
    final size = _resolveJobSize(job);
    if (routing == RoutingType.archive) {
      return size > 0 ||
          (job.filePath.isNotEmpty && File(job.filePath).existsSync());
    }
    return size >= BinaryPartitionUtil.kLargeBinaryThreshold;
  }

  static List<FileIngestResult> _processFilesSequential(
    List<FileIngestJob> jobs, {
    ProgressViewModel? progress,
    void Function(FileIngestResult result, int completed, int total)?
    onProgress,
  }) {
    final results = <FileIngestResult>[];
    final knownStagedHashes = <String>{};
    final seenChunkHashes = <String>{};
    var totalChunks = 0;
    var uniqueChunks = 0;
    var dedupedBytes = 0;

    for (int i = 0; i < jobs.length; i++) {
      final res = _processFileJob(
        jobs[i],
        tid: 1,
        knownStagedHashes: knownStagedHashes,
      );
      results.add(res);
      final updated = _IngestPoolState.accumulateArtifactChunkStats(
        res,
        seenChunkHashes,
        currentTotalChunks: totalChunks,
        currentUniqueChunks: uniqueChunks,
        currentDedupedBytes: dedupedBytes,
      );
      totalChunks = updated.totalChunks;
      uniqueChunks = updated.uniqueChunks;
      dedupedBytes = updated.dedupedBytes;
      onProgress?.call(res, i + 1, jobs.length);
      progress?.recordIngestProgress(
        items: 1,
        bytes: res.originalFileSize,
        totalChunks: totalChunks,
        uniqueChunks: uniqueChunks,
        dedupedBytes: dedupedBytes,
        detail: res.relativePath,
      );
    }
    return results;
  }

  static void _addWholeFileWorkUnit(_IngestPoolState state, FileIngestJob job) {
    state.workUnits.add((
      task: job,
      weight: computeJobWeight(job),
      fileIndex: job.fileIndex,
      memberIndex: -1,
    ));
  }

  static void _planArchiveJob(_IngestPoolState state, FileIngestJob job) {
    final hasOffHeap = _hasOffHeapInput(job);
    final offHeap = _openJobOffHeap(job, checkExists: true);
    final originalFileSize = offHeap.length;

    final List<ArchiveEntry> entries;
    try {
      entries = ArchiveUtil.unrollArchiveFromPointer(
        offHeap.pointer,
        offHeap.length,
      );
    } finally {
      if (!hasOffHeap) {
        offHeap.free();
      }
    }
    final sortedEntries = entries.toList()
      ..sort((a, b) => a.name.compareTo(b.name));

    if (sortedEntries.length <= 1 ||
        !_hasValidUniqueArchiveEntryNames(sortedEntries)) {
      for (final e in sortedEntries) {
        e.free();
      }
      _addWholeFileWorkUnit(state, job);
      return;
    }

    state.archiveContainers[job.fileIndex] = _ArchiveContainerInfo(
      job: job,
      originalFileSize: originalFileSize,
      sortedEntries: sortedEntries,
    );

    for (int m = 0; m < sortedEntries.length; m++) {
      final member = sortedEntries[m];
      final memberLength = member.offHeapLength ?? member.data.length;
      state.activeUnrolledBytes += memberLength;
      final weight = WorkerPool.computeArchiveMemberWeight(
        member.name,
        memberLength,
      );
      final _ArchiveMemberIngestTask task = (
        fileIndex: job.fileIndex,
        memberIndex: m,
        path: encodeArchivePath(job.relativePath, member.name),
        memberBytesAddress: member.offHeapAddress,
        memberBytesLength: memberLength,
        bytes: member.offHeapBuffer != null ? null : member.data,
        mode: member.mode,
        cdnBaseUrl: job.cdnBaseUrl,
        version: job.version,
        zstdLevel: job.zstdLevel,
        deflateLevel: job.deflateLevel,
        hostOs: job.hostOs,
        hostArch: job.hostArch,
        profileId: job.profileId,
        fastCdcConfig: job.fastCdcConfig,
        casDirPath: job.casDirPath,
      );
      state.workUnits.add((
        task: task,
        weight: weight,
        fileIndex: job.fileIndex,
        memberIndex: m,
      ));
    }
  }

  static bool _isPartitionableBinaryBytes(Uint8List fileBytes) {
    return BinaryPartitionUtil.isLargeElfOrMacho(fileBytes) ||
        BinaryPartitionUtil.isPe(fileBytes) ||
        hasMsf70Magic(fileBytes);
  }

  static List<_BinarySectionIngestTask> _buildBinarySectionTasks({
    required FileIngestJob job,
    required Uint8List skeletonBytes,
    required List<(int, int)> allBoundaries,
    required int concurrency,
  }) {
    final numSections = concurrency.clamp(2, allBoundaries.length);
    final boundariesPerSec = (allBoundaries.length / numSections).ceil();
    final sectionTasks = <_BinarySectionIngestTask>[];

    var secIdx = 0;
    for (int bIdx = 0; bIdx < allBoundaries.length; bIdx += boundariesPerSec) {
      final bEnd = (bIdx + boundariesPerSec < allBoundaries.length)
          ? bIdx + boundariesPerSec
          : allBoundaries.length;
      final sliceStart = allBoundaries[bIdx].$1;
      final sliceEnd = allBoundaries[bEnd - 1].$2 + 1;
      final sliceData = Uint8List.fromList(
        Uint8List.sublistView(skeletonBytes, sliceStart, sliceEnd),
      );
      final relBoundaries = <(int, int)>[
        for (int k = bIdx; k < bEnd; k++)
          (allBoundaries[k].$1 - sliceStart, allBoundaries[k].$2 - sliceStart),
      ];
      sectionTasks.add((
        fileIndex: job.fileIndex,
        sectionIndex: secIdx,
        path: job.relativePath,
        data: sliceData,
        boundaries: relBoundaries,
        fastCdcConfig: job.fastCdcConfig,
        casDirPath: job.casDirPath,
      ));
      secIdx++;
    }
    return sectionTasks;
  }

  void _planLargeBinaryJob(_IngestPoolState state, FileIngestJob job) {
    final hasOffHeap = _hasOffHeapInput(job);
    final offHeap = _openJobOffHeap(job, checkExists: true);
    final fileBytes = offHeap.asTypedList();
    final classifier = ProjectProfile.byId(job.profileId).classifier;
    final route = classifier.classifyRoutingType(
      job.relativePath,
      headerBytes: fileBytes,
    );
    if ((route != RoutingType.normalizedCdc && route != RoutingType.cdc) ||
        !_isPartitionableBinaryBytes(fileBytes)) {
      if (!hasOffHeap) offHeap.free();
      _addWholeFileWorkUnit(state, job);
      return;
    }

    final splitResult = ZucchiniRunner.splitBytes(fileBytes);
    final isNormalized =
        splitResult.success &&
        splitResult.skeletonBytes != null &&
        splitResult.refsBytes != null;
    if (!isNormalized && route == RoutingType.normalizedCdc) {
      final tag = _classifyJobTag(
        profileId: job.profileId,
        relativePath: job.relativePath,
        hostOs: job.hostOs,
        hostArch: job.hostArch,
      );
      if (tag.isDebugSymbol) {
        if (!hasOffHeap) offHeap.free();
        _addWholeFileWorkUnit(state, job);
        return;
      }
    }
    final skeletonBytes = isNormalized ? splitResult.skeletonBytes! : fileBytes;
    final refsBytes = isNormalized ? splitResult.refsBytes! : Uint8List(0);
    final allBoundaries = _computeCdcBoundaries(
      job.relativePath,
      skeletonBytes,
      job.fastCdcConfig,
    );

    if (allBoundaries.length <= 1) {
      if (!hasOffHeap) offHeap.free();
      _addWholeFileWorkUnit(state, job);
      return;
    }

    final fileMode = _resolveEffectiveFileMode(
      job.filePath,
      job.relativePath,
      fileBytes,
    );
    final sectionTasks = _buildBinarySectionTasks(
      job: job,
      skeletonBytes: skeletonBytes,
      allBoundaries: allBoundaries,
      concurrency: concurrency,
    );

    state.partitionedBinaries[job.fileIndex] = _PartitionedBinaryInfo(
      job: job,
      offHeap: offHeap,
      hasOffHeapInput: hasOffHeap,
      fileMode: fileMode,
      totalSections: sectionTasks.length,
      isNormalized: isNormalized,
      skeletonBytes: skeletonBytes,
      refsBytes: refsBytes,
    );

    for (int s = 0; s < sectionTasks.length; s++) {
      final task = sectionTasks[s];
      state.workUnits.add((
        task: task,
        weight: task.data.length * 1.8,
        fileIndex: job.fileIndex,
        memberIndex: s,
      ));
    }
  }

  void _planIngestWorkUnits(_IngestPoolState state, List<FileIngestJob> jobs) {
    for (final job in jobs) {
      final classifier = ProjectProfile.byId(job.profileId).classifier;
      final route = classifier.classifyRoutingType(job.relativePath);
      final size = _resolveJobSize(job);

      if (route == RoutingType.archive &&
          state.activeUnrolledBytes < _kMaxMainUnrollBytes) {
        _planArchiveJob(state, job);
      } else if (jobs.length == 1 &&
          size >= BinaryPartitionUtil.kLargeBinaryThreshold) {
        _planLargeBinaryJob(state, job);
      } else {
        _addWholeFileWorkUnit(state, job);
      }
    }
  }

  static void _sortWorkUnitsByWeightDesc(List<WorkUnit> workUnits) {
    workUnits.sort((a, b) {
      final cmp = b.weight.compareTo(a.weight);
      if (cmp != 0) return cmp;
      final fCmp = a.fileIndex.compareTo(b.fileIndex);
      if (fCmp != 0) return fCmp;
      return a.memberIndex.compareTo(b.memberIndex);
    });
  }

  static FileIngestResult _finalizeCompletedArchiveContainer(
    _ArchiveContainerInfo info,
  ) {
    final canonicalZipSummary = ArchiveUtil.computeDeterministicZipSummary(
      info.sortedEntries,
      level: info.job.deflateLevel,
    );
    final fileMode = _resolveEffectiveFileMode(
      info.job.filePath,
      info.job.relativePath,
      Uint8List(0),
    );
    final tag = _classifyJobTag(
      profileId: info.job.profileId,
      relativePath: info.job.relativePath,
      hostOs: info.job.hostOs,
      hostArch: info.job.hostArch,
    );
    final parentArtifact = ProcessedArtifactPayload(
      path: info.job.relativePath,
      routingType: RoutingType.archive.value,
      finalSize: canonicalZipSummary.finalSize,
      finalHash: canonicalZipSummary.finalHash,
      mode: fileMode,
      component: tag.component,
      subComponent: tag.subComponent,
      hostOs: tag.hostOs,
      hostArch: tag.hostArch,
      targetAbi: tag.targetAbi,
      buildMode: tag.buildMode,
      isRequired: tag.isRequired,
      isDebugSymbol: tag.isDebugSymbol,
    );
    final memberArtifacts = info.memberResults.cast<ProcessedArtifactPayload>();
    final (:normCdc, :dirCdc, :blbCount) = _countRoutingTypes(memberArtifacts);
    for (final e in info.sortedEntries) {
      e.free();
    }
    PosixFfi.trimNativeHeap(0);
    return FileIngestResult(
      fileIndex: info.job.fileIndex,
      relativePath: info.job.relativePath,
      originalFileSize: info.originalFileSize,
      artifacts: [parentArtifact, ...memberArtifacts],
      normalizedCdcCount: normCdc,
      directCdcCount: dirCdc,
      blobCount: blbCount,
    );
  }

  static FileIngestResult _finalizeCompletedPartitionedBinary(
    _PartitionedBinaryInfo info,
  ) {
    final allChunks = <ProcessedChunk>[
      for (int s = 0; s < info.totalSections; s++)
        ...info.sectionResults[s]!.chunks,
    ];
    final tag = _classifyJobTag(
      profileId: info.job.profileId,
      relativePath: info.job.relativePath,
      hostOs: info.job.hostOs,
      hostArch: info.job.hostArch,
    );
    final fileBytes = info.offHeap.asTypedList();
    final finalSize = info.offHeap.length;
    final finalHash = WorkerPool.computeSha256(fileBytes);

    final ProcessedArtifactPayload payload;
    if (info.isNormalized) {
      final skeletonBytes = info.skeletonBytes;
      final (
        :compressedRefs,
        :refsStagedInCas,
        :refsSize,
        :refsHashHex,
        :refsUrl,
        :refsChunks,
      ) = _compressRefsMetadata(
        path: info.job.relativePath,
        rawRefsBytes: info.refsBytes,
        cdnBaseUrl: info.job.cdnBaseUrl,
        version: info.job.version,
        zstdLevel: info.job.zstdLevel,
        fastCdcConfig: info.job.fastCdcConfig,
        casDirPath: info.job.casDirPath,
      );
      final engineName = inferBinaryEngineName(
        info.job.relativePath,
        fileBytes,
        hostArch: tag.hostArch,
        targetAbi: tag.targetAbi,
      );
      payload = ProcessedArtifactPayload(
        path: info.job.relativePath,
        routingType: RoutingType.normalizedCdc.value,
        finalSize: finalSize,
        finalHash: finalHash,
        mode: info.fileMode,
        component: tag.component,
        subComponent: tag.subComponent,
        hostOs: tag.hostOs,
        hostArch: tag.hostArch,
        targetAbi: tag.targetAbi,
        buildMode: tag.buildMode,
        isRequired: tag.isRequired,
        isDebugSymbol: tag.isDebugSymbol,
        engineName: engineName,
        skeletonSize: skeletonBytes.length,
        skeletonHash: WorkerPool.computeSha256(skeletonBytes),
        refsSize: refsSize,
        refsHash: refsHashHex,
        refsUrl: refsUrl,
        compressedRefs: compressedRefs,
        refsStagedInCas: refsStagedInCas,
        refsChunks: refsChunks,
        chunks: allChunks,
      );
    } else {
      payload = ProcessedArtifactPayload(
        path: info.job.relativePath,
        routingType: RoutingType.cdc.value,
        finalSize: finalSize,
        finalHash: finalHash,
        mode: info.fileMode,
        component: tag.component,
        subComponent: tag.subComponent,
        hostOs: tag.hostOs,
        hostArch: tag.hostArch,
        targetAbi: tag.targetAbi,
        buildMode: tag.buildMode,
        isRequired: tag.isRequired,
        isDebugSymbol: tag.isDebugSymbol,
        chunks: allChunks,
      );
    }

    if (!info.hasOffHeapInput) {
      info.offHeap.free();
    }

    return FileIngestResult(
      fileIndex: info.job.fileIndex,
      relativePath: info.job.relativePath,
      originalFileSize: finalSize,
      artifacts: [payload],
      normalizedCdcCount: info.isNormalized ? 1 : 0,
      directCdcCount: info.isNormalized ? 0 : 1,
      blobCount: 0,
    );
  }

  static void _handleFileIngestMessage(
    _IngestPoolState state,
    _FileIngestResultMsg msg,
  ) {
    if (msg.error != null) {
      state.failWithError(
        StateError(
          'Worker ${msg.workerId} failed: ${msg.error}\n${msg.stackTrace ?? ""}',
        ),
      );
      return;
    }
    state.recordCompletedFile(msg.result!);
    state.dispatchNext(msg.workerId);
    state.completeIfDone();
  }

  static void _handleArchiveMemberIngestMessage(
    _IngestPoolState state,
    _ArchiveMemberIngestResultMsg msg,
  ) {
    if (msg.error != null) {
      state.failWithError(
        StateError(
          'Worker ${msg.workerId} failed on archive member ${msg.fileIndex}:${msg.memberIndex}: ${msg.error}\n${msg.stackTrace ?? ""}',
        ),
      );
      return;
    }

    final info = state.archiveContainers[msg.fileIndex];
    if (info == null) return;
    info.memberResults[msg.memberIndex] = msg.payload;
    final oldEntry = info.sortedEntries[msg.memberIndex];
    final uncompressedLen =
        oldEntry.offHeapLength ??
        oldEntry.precomputedUncompressedSize ??
        oldEntry.data.length;
    if (msg.precompressedData != null && msg.precomputedCrc32 != null) {
      info.sortedEntries[msg.memberIndex] = ArchiveEntry.precompressed(
        name: oldEntry.name,
        data: Uint8List(0),
        precompressedData: msg.precompressedData!,
        precomputedCrc32: msg.precomputedCrc32!,
        compressionMethod: msg.compressionMethod ?? 0,
        mode: oldEntry.mode,
        lastModTime: oldEntry.lastModTime,
        precomputedUncompressedSize: uncompressedLen,
      );
    }
    oldEntry.free();
    state.activeUnrolledBytes -= uncompressedLen;
    info.completedMembers++;

    if (info.completedMembers == info.totalMembers) {
      state.archiveContainers.remove(msg.fileIndex);
      state.recordCompletedFile(_finalizeCompletedArchiveContainer(info));
    }

    state.dispatchNext(msg.workerId);
    state.completeIfDone();
  }

  static void _handleBinarySectionIngestMessage(
    _IngestPoolState state,
    _BinarySectionIngestResultMsg msg,
  ) {
    if (msg.error != null) {
      state.failWithError(
        StateError(
          'Worker ${msg.workerId} failed on binary section ${msg.fileIndex}:${msg.sectionIndex}: ${msg.error}\n${msg.stackTrace ?? ""}',
        ),
      );
      return;
    }

    final info = state.partitionedBinaries[msg.fileIndex];
    if (info == null) return;
    info.sectionResults[msg.sectionIndex] = msg;
    info.completedSections++;

    if (info.completedSections == info.totalSections) {
      state.partitionedBinaries.remove(msg.fileIndex);
      state.recordCompletedFile(_finalizeCompletedPartitionedBinary(info));
    }

    state.dispatchNext(msg.workerId);
    state.completeIfDone();
  }

  static void _handleIngestWorkerMessage(_IngestPoolState state, Object? msg) {
    if (msg is List && msg.length >= 2) {
      state.failWithError(
        StateError('Uncaught isolate error: ${msg[0]}\n${msg[1]}'),
      );
      return;
    }
    if (state.shuttingDown || state.completer.isCompleted) return;

    if (msg is _FileIngestResultMsg) {
      _handleFileIngestMessage(state, msg);
    } else if (msg is _ArchiveMemberIngestResultMsg) {
      _handleArchiveMemberIngestMessage(state, msg);
    } else if (msg is _BinarySectionIngestResultMsg) {
      _handleBinarySectionIngestMessage(state, msg);
    }
  }

  static void _freeRemainingContainers(
    Map<int, _ArchiveContainerInfo> archiveContainers,
    Map<int, _PartitionedBinaryInfo> partitionedBinaries,
  ) {
    for (final info in archiveContainers.values) {
      for (final e in info.sortedEntries) {
        e.free();
      }
    }
    for (final info in partitionedBinaries.values) {
      if (!info.hasOffHeapInput) {
        info.offHeap.free();
      }
    }
  }

  /// Processes [jobs] in parallel using multi-isolate workers with Balanced Greedy Min-Heap LPT
  /// (Longest Processing Time first) scheduling and dynamic work-stealing across all CPU cores.
  /// For large archive containers (.jar, .zip), member entries are partitioned across worker isolates
  /// using greedy min-heap LPT scheduling to parallelize member deflation across all CPU cores.
  /// Results are guaranteed to be sorted by [FileIngestJob.fileIndex].
  Future<List<FileIngestResult>> processFilesParallel(
    List<FileIngestJob> jobs, {
    ProgressViewModel? progress,
    void Function(FileIngestResult result, int completed, int total)?
    onProgress,
  }) async {
    if (jobs.isEmpty) return [];

    if (concurrency <= 1 ||
        (jobs.length == 1 &&
            !jobs.any(_isMultiEntryArchiveOrLargeBinaryCandidate))) {
      return _processFilesSequential(
        jobs,
        progress: progress,
        onProgress: onProgress,
      );
    }

    final maxFileIndex = jobs.fold<int>(
      -1,
      (maxIdx, job) => job.fileIndex > maxIdx ? job.fileIndex : maxIdx,
    );
    final state = _IngestPoolState(
      totalJobs: jobs.length,
      maxFileIndex: maxFileIndex,
      progress: progress,
      onProgress: onProgress,
    );

    final responsePort = ReceivePort();
    final responseStream = responsePort.asBroadcastStream();
    final isolates = <Isolate>[];
    final exitPorts = <ReceivePort>[];
    final exitFutures = <Future<void>>[];
    final activeSubscriptions = <StreamSubscription<dynamic>>[];

    try {
      _planIngestWorkUnits(state, jobs);
      if (state.workUnits.isEmpty) return [];

      _sortWorkUnitsByWeightDesc(state.workUnits);
      final numWorkers = concurrency.clamp(1, state.workUnits.length);
      state.pendingTasks.addAll(state.workUnits.map((u) => u.task));

      await spawnWorkers(
        numWorkers: numWorkers,
        entryPoint: _ingestWorkerEntryPoint,
        responsePort: responsePort,
        responseStream: responseStream,
        workerSendPorts: state.workerSendPorts,
        isolates: isolates,
        exitPorts: exitPorts,
        exitFutures: exitFutures,
        activeSubscriptions: activeSubscriptions,
        onWorkerExited: (workerId) {
          if (!state.shuttingDown &&
              !state.completer.isCompleted &&
              !state.retiredWorkers.contains(workerId)) {
            state.failWithError(
              StateError(
                'Ingest worker isolate $workerId terminated unexpectedly',
              ),
            );
          }
        },
        progress: progress,
        workerKindLabel: 'ingest',
      );

      final resultSub = responseStream.listen((msg) {
        try {
          _handleIngestWorkerMessage(state, msg);
        } catch (e, st) {
          state.failWithError(e, st);
        }
      });
      activeSubscriptions.add(resultSub);

      for (int i = 0; i < numWorkers; i++) {
        state.dispatchNext(i);
      }

      await state.completer.future;
    } finally {
      state.shuttingDown = true;
      final allExited = await shutdownWorkerPool(
        workerSendPorts: state.workerSendPorts,
        isolates: isolates,
        exitFutures: exitFutures,
        exitPorts: exitPorts,
        activeSubscriptions: activeSubscriptions,
        responsePort: responsePort,
      );
      if (allExited) {
        _freeRemainingContainers(
          state.archiveContainers,
          state.partitionedBinaries,
        );
      }
      PosixFfi.trimNativeHeap(0);
    }

    return [for (final res in state.resultsMap) ?res];
  }

  static FileIngestResult _ingestArchiveEntriesSequentially({
    required FileIngestJob job,
    required List<ArchiveEntry> sortedEntries,
    required int finalSize,
    required int fileMode,
    required TraceRecorder? tracer,
    required int tid,
    Set<String>? knownStagedHashes,
  }) {
    final canonicalZipSummary = tracer != null
        ? tracer.traceSync(
            'create_deterministic_zip',
            () => ArchiveUtil.computeDeterministicZipSummary(
              sortedEntries,
              level: job.deflateLevel,
            ),
            category: 'archive',
            args: {'path': job.relativePath, 'entries': sortedEntries.length},
            tid: tid,
          )
        : ArchiveUtil.computeDeterministicZipSummary(
            sortedEntries,
            level: job.deflateLevel,
          );
    final tag = _classifyJobTag(
      profileId: job.profileId,
      relativePath: job.relativePath,
      hostOs: job.hostOs,
      hostArch: job.hostArch,
    );
    final parentArtifact = ProcessedArtifactPayload(
      path: job.relativePath,
      routingType: RoutingType.archive.value,
      finalSize: canonicalZipSummary.finalSize,
      finalHash: canonicalZipSummary.finalHash,
      mode: fileMode,
      component: tag.component,
      subComponent: tag.subComponent,
      hostOs: tag.hostOs,
      hostArch: tag.hostArch,
      targetAbi: tag.targetAbi,
      buildMode: tag.buildMode,
      isRequired: tag.isRequired,
      isDebugSymbol: tag.isDebugSymbol,
    );

    final memberArtifacts = <ProcessedArtifactPayload>[];
    for (int i = 0; i < sortedEntries.length; i++) {
      final entry = sortedEntries[i];
      final doubleEncodedPath = encodeArchivePath(job.relativePath, entry.name);
      final memberPayload = _processSinglePayload(
        path: doubleEncodedPath,
        bytes: entry.bytes,
        offHeapAddress: entry.offHeapAddress,
        offHeapLength: entry.offHeapLength,
        mode: entry.mode,
        cdnBaseUrl: job.cdnBaseUrl,
        version: job.version,
        zstdLevel: job.zstdLevel,
        hostOs: job.hostOs,
        hostArch: job.hostArch,
        profileId: job.profileId,
        fastCdcConfig: job.fastCdcConfig,
        casDirPath: job.casDirPath,
        knownStagedHashes: knownStagedHashes,
        tracer: tracer,
        tid: tid,
      );
      memberArtifacts.add(memberPayload);
      sortedEntries[i] = ArchiveEntry(name: '', data: Uint8List(0));
      entry.free();
    }

    final (:normCdc, :dirCdc, :blbCount) = _countRoutingTypes(memberArtifacts);
    return FileIngestResult(
      fileIndex: job.fileIndex,
      relativePath: job.relativePath,
      originalFileSize: finalSize,
      artifacts: [parentArtifact, ...memberArtifacts],
      traceEvents: tracer?.events.toList(),
      normalizedCdcCount: normCdc,
      directCdcCount: dirCdc,
      blobCount: blbCount,
    );
  }

  static FileIngestResult? _tryProcessArchiveFileJob({
    required FileIngestJob job,
    required OffHeapBuffer offHeap,
    required int finalSize,
    required int fileMode,
    required TraceRecorder? tracer,
    required int tid,
    Set<String>? knownStagedHashes,
  }) {
    final entries = tracer != null
        ? tracer.traceSync(
            'unroll_archive',
            () => ArchiveUtil.unrollArchiveFromPointer(
              offHeap.pointer,
              offHeap.length,
            ),
            category: 'archive',
            args: {'path': job.relativePath, 'size': finalSize},
            tid: tid,
          )
        : ArchiveUtil.unrollArchiveFromPointer(offHeap.pointer, offHeap.length);
    final sortedEntries = entries.toList()
      ..sort((a, b) => a.name.compareTo(b.name));

    try {
      if (!_hasValidUniqueArchiveEntryNames(sortedEntries)) {
        return null;
      }
      return _ingestArchiveEntriesSequentially(
        job: job,
        sortedEntries: sortedEntries,
        finalSize: finalSize,
        fileMode: fileMode,
        tracer: tracer,
        tid: tid,
        knownStagedHashes: knownStagedHashes,
      );
    } finally {
      for (final e in sortedEntries) {
        e.free();
      }
    }
  }

  static FileIngestResult _processFileJob(
    FileIngestJob job, {
    int tid = 1,
    Set<String>? knownStagedHashes,
  }) {
    final tracer = job.recordTrace
        ? TraceRecorder(defaultTid: tid, recordMetadata: false)
        : null;
    final hasOffHeapInput = _hasOffHeapInput(job);
    final offHeap = _openJobOffHeap(job, checkExists: false);
    final fileMode = _resolveEffectiveFileMode(
      job.filePath,
      job.relativePath,
      offHeap.asTypedList(),
    );

    try {
      final fileBytes = offHeap.asTypedList();
      final finalSize = offHeap.length;
      final classifier = ProjectProfile.byId(job.profileId).classifier;
      final route = classifier.classifyRoutingType(
        job.relativePath,
        headerBytes: fileBytes,
      );

      if (route == RoutingType.archive) {
        final archiveResult = _tryProcessArchiveFileJob(
          job: job,
          offHeap: offHeap,
          finalSize: finalSize,
          fileMode: fileMode,
          tracer: tracer,
          tid: tid,
          knownStagedHashes: knownStagedHashes,
        );
        if (archiveResult != null) return archiveResult;
      }

      final payload = _processSinglePayload(
        path: job.relativePath,
        bytes: hasOffHeapInput ? Uint8List.fromList(fileBytes) : fileBytes,
        offHeapAddress: hasOffHeapInput ? null : offHeap.address,
        offHeapLength: hasOffHeapInput ? null : offHeap.length,
        mode: fileMode,
        cdnBaseUrl: job.cdnBaseUrl,
        version: job.version,
        zstdLevel: job.zstdLevel,
        hostOs: job.hostOs,
        hostArch: job.hostArch,
        profileId: job.profileId,
        fastCdcConfig: job.fastCdcConfig,
        casDirPath: job.casDirPath,
        knownStagedHashes: knownStagedHashes,
        tracer: tracer,
        tid: tid,
      );

      final (:normCdc, :dirCdc, :blbCount) = _countRoutingTypes([payload]);
      return FileIngestResult(
        fileIndex: job.fileIndex,
        relativePath: job.relativePath,
        originalFileSize: finalSize,
        artifacts: [payload],
        traceEvents: tracer?.events.toList(),
        normalizedCdcCount: normCdc,
        directCdcCount: dirCdc,
        blobCount: blbCount,
      );
    } finally {
      if (!hasOffHeapInput) {
        offHeap.free();
      }
    }
  }

  static ({
    bool success,
    Uint8List? skeletonBytes,
    Uint8List? refsBytes,
    OffHeapBuffer? refsOffHeap,
    OffHeapBuffer? skeletonOffHeap,
  })
  _runZucchiniSplit({
    required String path,
    required Uint8List bytes,
    required int? offHeapAddress,
    required int? offHeapLength,
    required TraceRecorder? tracer,
    required int tid,
  }) {
    final hasNativeBuffer =
        offHeapAddress != null &&
        offHeapAddress != 0 &&
        (offHeapLength ?? 0) > 0;
    if (hasNativeBuffer) {
      final dataPtr = Pointer<Uint8>.fromAddress(offHeapAddress);
      final dataLen = offHeapLength!;
      final ptrResult = tracer != null
          ? tracer.traceSync(
              'zucchini_split',
              () => ZucchiniRunner.splitInPlacePointer(dataPtr, dataLen),
              category: 'zucchini',
              args: {'path': path},
              tid: tid,
            )
          : ZucchiniRunner.splitInPlacePointer(dataPtr, dataLen);
      if (!ptrResult.success) {
        return (
          success: false,
          skeletonBytes: null,
          refsBytes: null,
          refsOffHeap: null,
          skeletonOffHeap: null,
        );
      }
      OffHeapBuffer? refsOffHeap;
      final Uint8List refsBytes;
      if (ptrResult.refsAddress != 0 && ptrResult.refsLength > 0) {
        refsOffHeap = OffHeapBuffer.fromAddress(
          ptrResult.refsAddress,
          ptrResult.refsLength,
        );
        refsBytes = refsOffHeap.asTypedList();
      } else {
        refsBytes = Uint8List(0);
      }
      OffHeapBuffer? skeletonOffHeap;
      final Uint8List skelBytes;
      if (ptrResult.skeletonAddress != 0 && ptrResult.skeletonLength > 0) {
        skeletonOffHeap = OffHeapBuffer.fromAddress(
          ptrResult.skeletonAddress,
          ptrResult.skeletonLength,
        );
        skelBytes = skeletonOffHeap.asTypedList();
      } else {
        skelBytes = bytes;
      }
      return (
        success: true,
        skeletonBytes: skelBytes,
        refsBytes: refsBytes,
        refsOffHeap: refsOffHeap,
        skeletonOffHeap: skeletonOffHeap,
      );
    }

    final splitResult = tracer != null
        ? tracer.traceSync(
            'zucchini_split',
            () => ZucchiniRunner.splitInPlace(bytes),
            category: 'zucchini',
            args: {'path': path},
            tid: tid,
          )
        : ZucchiniRunner.splitInPlace(bytes);
    if (splitResult.success &&
        splitResult.skeletonBytes != null &&
        splitResult.refsBytes != null) {
      return (
        success: true,
        skeletonBytes: splitResult.skeletonBytes!,
        refsBytes: splitResult.refsBytes!,
        refsOffHeap: null,
        skeletonOffHeap: null,
      );
    }
    return (
      success: false,
      skeletonBytes: null,
      refsBytes: null,
      refsOffHeap: null,
      skeletonOffHeap: null,
    );
  }

  static ProcessedArtifactPayload? _tryProcessNormalizedCdcPayload({
    required String path,
    required Uint8List bytes,
    required int finalSize,
    required String finalHash,
    required int? mode,
    required ArtifactClassification tag,
    required String cdnBaseUrl,
    required String version,
    required int? offHeapAddress,
    required int? offHeapLength,
    required int zstdLevel,
    required FastCdcConfig fastCdcConfig,
    required TraceRecorder? tracer,
    required int tid,
    String? casDirPath,
    Set<String>? knownStagedHashes,
  }) {
    if (!TriPathDispatcher.hasExecutableMagic(bytes)) return null;

    final engineName = inferBinaryEngineName(
      path,
      bytes,
      hostArch: tag.hostArch,
      targetAbi: tag.targetAbi,
    );

    OffHeapBuffer? refsOffHeap;
    OffHeapBuffer? skeletonOffHeap;
    try {
      final split = _runZucchiniSplit(
        path: path,
        bytes: bytes,
        offHeapAddress: offHeapAddress,
        offHeapLength: offHeapLength,
        tracer: tracer,
        tid: tid,
      );
      refsOffHeap = split.refsOffHeap;
      skeletonOffHeap = split.skeletonOffHeap;
      if (!split.success ||
          split.skeletonBytes == null ||
          split.refsBytes == null) {
        return null;
      }

      final skeletonBytes = split.skeletonBytes!;
      final (
        :compressedRefs,
        :refsStagedInCas,
        :refsSize,
        :refsHashHex,
        :refsUrl,
        :refsChunks,
      ) = _compressRefsMetadata(
        path: path,
        rawRefsBytes: split.refsBytes!,
        cdnBaseUrl: cdnBaseUrl,
        version: version,
        zstdLevel: zstdLevel,
        fastCdcConfig: fastCdcConfig,
        casDirPath: casDirPath,
        knownStagedHashes: knownStagedHashes,
      );
      refsOffHeap?.free();
      refsOffHeap = null;

      final skeletonBoundaries = _computeCdcBoundaries(
        path,
        skeletonBytes,
        fastCdcConfig,
      );
      final chunks = _sliceChunksFromBoundaries(
        skeletonBytes,
        skeletonBoundaries,
        casDirPath: casDirPath,
        knownStagedHashes: knownStagedHashes,
      );
      final skeletonHash = WorkerPool.computeSha256(skeletonBytes);
      final skeletonLength = skeletonBytes.length;

      return ProcessedArtifactPayload(
        path: path,
        routingType: RoutingType.normalizedCdc.value,
        finalSize: finalSize,
        finalHash: finalHash,
        mode: mode,
        component: tag.component,
        subComponent: tag.subComponent,
        hostOs: tag.hostOs,
        hostArch: tag.hostArch,
        targetAbi: tag.targetAbi,
        buildMode: tag.buildMode,
        isRequired: tag.isRequired,
        isDebugSymbol: tag.isDebugSymbol,
        engineName: engineName,
        skeletonSize: skeletonLength,
        skeletonHash: skeletonHash,
        refsSize: refsSize,
        refsHash: refsHashHex,
        refsUrl: refsUrl,
        compressedRefs: compressedRefs,
        refsStagedInCas: refsStagedInCas,
        refsChunks: refsChunks,
        chunks: chunks,
      );
    } finally {
      refsOffHeap?.free();
      skeletonOffHeap?.free();
    }
  }

  static ProcessedArtifactPayload _processCdcPayload({
    required String path,
    required Uint8List bytes,
    required int finalSize,
    required String finalHash,
    required int? mode,
    required ArtifactClassification tag,
    required FastCdcConfig fastCdcConfig,
    required TraceRecorder? tracer,
    required int tid,
    String? casDirPath,
    Set<String>? knownStagedHashes,
  }) {
    final boundaries = tracer != null
        ? tracer.traceSync(
            'fastcdc_chunk',
            () => _computeCdcBoundaries(path, bytes, fastCdcConfig),
            category: 'cdc',
            args: {'path': path, 'size': bytes.length},
            tid: tid,
          )
        : _computeCdcBoundaries(path, bytes, fastCdcConfig);
    final chunks = _sliceChunksFromBoundaries(
      bytes,
      boundaries,
      casDirPath: casDirPath,
      knownStagedHashes: knownStagedHashes,
    );

    return ProcessedArtifactPayload(
      path: path,
      routingType: RoutingType.cdc.value,
      finalSize: finalSize,
      finalHash: finalHash,
      mode: mode,
      component: tag.component,
      subComponent: tag.subComponent,
      hostOs: tag.hostOs,
      hostArch: tag.hostArch,
      targetAbi: tag.targetAbi,
      buildMode: tag.buildMode,
      isRequired: tag.isRequired,
      isDebugSymbol: tag.isDebugSymbol,
      chunks: chunks,
    );
  }

  static ProcessedArtifactPayload _processBlobPayload({
    required String path,
    required Uint8List bytes,
    required int finalSize,
    required String finalHash,
    required int? mode,
    required ArtifactClassification tag,
    required String cdnBaseUrl,
    required String version,
    required int zstdLevel,
    required TraceRecorder? tracer,
    required int tid,
    String? casDirPath,
    Set<String>? knownStagedHashes,
  }) {
    final blobLevel = bytes.length > 50 * 1024 * 1024 ? 9 : zstdLevel;
    final compressedBlob = tracer != null
        ? tracer.traceSync(
            'compress_zstd_blob',
            () => TriPathDispatcher.compressZstd(bytes, level: blobLevel),
            category: 'io',
            args: {'path': path, 'orig_size': bytes.length, 'level': blobLevel},
            tid: tid,
          )
        : TriPathDispatcher.compressZstd(bytes, level: blobLevel);

    final compressedSize = compressedBlob.length;
    final blobHashHex = xxh3_128(compressedBlob).toString();
    final blobRelPath = '$path.zstd';
    final blobUrl = '$cdnBaseUrl/blobs/$version/${_encodeUrlPath(blobRelPath)}';

    final bool stagedInCas;
    final Uint8List? payloadBlob;
    if (casDirPath != null) {
      CasPool.stageBytesToDir(
        casDirPath,
        blobHashHex,
        compressedBlob,
        knownStagedHashes: knownStagedHashes,
      );
      stagedInCas = true;
      payloadBlob = null;
    } else {
      stagedInCas = false;
      payloadBlob = compressedBlob;
    }

    return ProcessedArtifactPayload(
      path: path,
      routingType: RoutingType.blob.value,
      finalSize: finalSize,
      finalHash: finalHash,
      mode: mode,
      component: tag.component,
      subComponent: tag.subComponent,
      hostOs: tag.hostOs,
      hostArch: tag.hostArch,
      targetAbi: tag.targetAbi,
      buildMode: tag.buildMode,
      isRequired: tag.isRequired,
      isDebugSymbol: tag.isDebugSymbol,
      compressedSize: compressedSize,
      compressionAlgorithm: 'zstd-$blobLevel',
      blobHash: blobHashHex,
      blobUrl: blobUrl,
      compressedBlob: payloadBlob,
      blobStagedInCas: stagedInCas,
    );
  }

  static ProcessedArtifactPayload _processSinglePayload({
    required String path,
    required Uint8List bytes,
    required int? mode,
    required String cdnBaseUrl,
    required String version,
    int? offHeapAddress,
    int? offHeapLength,
    int zstdLevel = 15,
    String? hostOs,
    String? hostArch,
    String profileId = 'flutter',
    required FastCdcConfig fastCdcConfig,
    String? casDirPath,
    Set<String>? knownStagedHashes,
    TraceRecorder? tracer,
    int tid = 1,
  }) {
    final finalSize = bytes.length;
    final finalHash = WorkerPool.computeSha256(bytes);
    final classifier = ProjectProfile.byId(profileId).classifier;
    var route = classifier.classifyRoutingType(path, headerBytes: bytes);
    final tag = _classifyJobTag(
      profileId: profileId,
      relativePath: path,
      hostOs: hostOs,
      hostArch: hostArch,
    );

    if (route == RoutingType.normalizedCdc) {
      final normalizedPayload = _tryProcessNormalizedCdcPayload(
        path: path,
        bytes: bytes,
        finalSize: finalSize,
        finalHash: finalHash,
        mode: mode,
        tag: tag,
        cdnBaseUrl: cdnBaseUrl,
        version: version,
        offHeapAddress: offHeapAddress,
        offHeapLength: offHeapLength,
        zstdLevel: zstdLevel,
        fastCdcConfig: fastCdcConfig,
        casDirPath: casDirPath,
        knownStagedHashes: knownStagedHashes,
        tracer: tracer,
        tid: tid,
      );
      if (normalizedPayload != null) return normalizedPayload;
      route = tag.isDebugSymbol ? RoutingType.blob : RoutingType.cdc;
    }

    if (route == RoutingType.cdc) {
      return _processCdcPayload(
        path: path,
        bytes: bytes,
        finalSize: finalSize,
        finalHash: finalHash,
        mode: mode,
        tag: tag,
        fastCdcConfig: fastCdcConfig,
        casDirPath: casDirPath,
        knownStagedHashes: knownStagedHashes,
        tracer: tracer,
        tid: tid,
      );
    }

    return _processBlobPayload(
      path: path,
      bytes: bytes,
      finalSize: finalSize,
      finalHash: finalHash,
      mode: mode,
      tag: tag,
      cdnBaseUrl: cdnBaseUrl,
      version: version,
      zstdLevel: zstdLevel,
      casDirPath: casDirPath,
      knownStagedHashes: knownStagedHashes,
      tracer: tracer,
      tid: tid,
    );
  }

  static ({Uint8List compressedData, int compressionMethod})
  _deflateArchiveMemberBytes(Uint8List memberBytes, int deflateLevel) {
    final uncompressedSize = memberBytes.length;
    if (uncompressedSize == 0) {
      return (compressedData: Uint8List(0), compressionMethod: 0);
    }
    Uint8List? deflated;
    if (LibdeflateFfi.isAvailable) {
      try {
        deflated = LibdeflateFfi.deflateCompress(
          memberBytes,
          level: deflateLevel,
        );
      } catch (_) {}
    }
    deflated ??= Uint8List.fromList(
      ZLibEncoder(
        raw: true,
        level: deflateLevel.clamp(1, 9),
      ).convert(memberBytes),
    );
    if (deflated.length < uncompressedSize) {
      return (compressedData: deflated, compressionMethod: 8);
    }
    return (
      compressedData: Uint8List.fromList(memberBytes),
      compressionMethod: 0,
    );
  }

  static _ArchiveMemberIngestResultMsg _processSingleArchiveMemberTask(
    _ArchiveMemberIngestTask message, {
    required int workerId,
    Set<String>? knownStagedHashes,
  }) {
    final hasNativePtr =
        message.memberBytesAddress != null &&
        message.memberBytesAddress != 0 &&
        (message.memberBytesLength ?? 0) > 0;
    final Uint8List memberBytes = hasNativePtr
        ? Pointer<Uint8>.fromAddress(message.memberBytesAddress!)
              .asTypedList(message.memberBytesLength!)
        : (message.bytes ?? Uint8List(0));
    final uncompressedSize = memberBytes.length;
    final int crc = (hasNativePtr && LibdeflateFfi.isAvailable)
        ? LibdeflateFfi.crc32Pointer(
            Pointer<Uint8>.fromAddress(message.memberBytesAddress!),
            uncompressedSize,
          )
        : ArchiveUtil.computeCrc32(memberBytes);
    final (:compressedData, :compressionMethod) = _deflateArchiveMemberBytes(
      memberBytes,
      message.deflateLevel,
    );
    final payload = _processSinglePayload(
      path: message.path,
      bytes: memberBytes,
      offHeapAddress: message.memberBytesAddress,
      offHeapLength: message.memberBytesLength,
      mode: message.mode,
      cdnBaseUrl: message.cdnBaseUrl,
      version: message.version,
      zstdLevel: message.zstdLevel,
      hostOs: message.hostOs,
      hostArch: message.hostArch,
      profileId: message.profileId,
      fastCdcConfig: message.fastCdcConfig,
      casDirPath: message.casDirPath,
      knownStagedHashes: knownStagedHashes,
      tid: workerId + 2,
    );
    return (
      workerId: workerId,
      fileIndex: message.fileIndex,
      memberIndex: message.memberIndex,
      payload: payload,
      precompressedData: compressedData,
      precomputedCrc32: crc,
      compressionMethod: compressionMethod,
      error: null,
      stackTrace: null,
    );
  }

  static _BinarySectionIngestResultMsg _processBinarySectionTask(
    _BinarySectionIngestTask message, {
    required int workerId,
    Set<String>? knownStagedHashes,
  }) {
    final skeletonSlice = message.data;
    final boundaries =
        message.boundaries ??
        _computeCdcBoundaries(
          message.path,
          skeletonSlice,
          message.fastCdcConfig,
        );
    final chunks = _sliceChunksFromBoundaries(
      skeletonSlice,
      boundaries,
      casDirPath: message.casDirPath,
      knownStagedHashes: knownStagedHashes,
    );
    return (
      workerId: workerId,
      fileIndex: message.fileIndex,
      sectionIndex: message.sectionIndex,
      chunks: chunks,
      error: null,
      stackTrace: null,
    );
  }

  static void _handleWorkerTask(
    Object? message,
    SendPort sendPort,
    ReceivePort commandPort,
    int workerId,
    Set<String> knownStagedHashes,
  ) {
    if (message is FileIngestJob) {
      try {
        final result = _processFileJob(
          message,
          tid: workerId + 2,
          knownStagedHashes: knownStagedHashes,
        );
        sendPort.send((
          workerId: workerId,
          result: result,
          error: null,
          stackTrace: null,
        ));
      } catch (e, st) {
        sendPort.send((
          workerId: workerId,
          result: null,
          error: e.toString(),
          stackTrace: st.toString(),
        ));
      }
    } else if (message is _ArchiveMemberIngestTask) {
      try {
        sendPort.send(
          _processSingleArchiveMemberTask(
            message,
            workerId: workerId,
            knownStagedHashes: knownStagedHashes,
          ),
        );
      } catch (e, st) {
        sendPort.send((
          workerId: workerId,
          fileIndex: message.fileIndex,
          memberIndex: message.memberIndex,
          payload: null,
          precompressedData: null,
          precomputedCrc32: null,
          compressionMethod: null,
          error: e.toString(),
          stackTrace: st.toString(),
        ));
      }
    } else if (message is _BinarySectionIngestTask) {
      try {
        sendPort.send(
          _processBinarySectionTask(
            message,
            workerId: workerId,
            knownStagedHashes: knownStagedHashes,
          ),
        );
      } catch (e, st) {
        sendPort.send((
          workerId: workerId,
          fileIndex: message.fileIndex,
          sectionIndex: message.sectionIndex,
          chunks: const <ProcessedChunk>[],
          error: e.toString(),
          stackTrace: st.toString(),
        ));
      }
    } else if (message == null) {
      ZstdFfi.freeContext();
      LibdeflateFfi.freeContext();
      commandPort.close();
      Isolate.current.kill();
    }
  }

  static void _ingestWorkerEntryPoint(WorkerInitMsg init) {
    final (sendPort, workerId) = init;
    final commandPort = ReceivePort();
    final knownStagedHashes = <String>{};
    sendPort.send((workerId, commandPort.sendPort));

    commandPort.listen((message) {
      _handleWorkerTask(
        message,
        sendPort,
        commandPort,
        workerId,
        knownStagedHashes,
      );
    });
  }
}
