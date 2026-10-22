import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../fastcdc.dart';
import '../manifest_model.dart';
import '../src/ffi/libdeflate_ffi.dart';
import '../src/ffi/posix_ffi.dart';
import '../src/ffi/zstd_ffi.dart';
import '../tri_path_dispatcher.dart';
import '../xxh3_128.dart';
import '../zucchini_process.dart';
import 'archive_util.dart';
import 'fast_path_cache.dart';
import 'ingest_worker_pool.dart' show kRefsCdcThresholdBytes;
import 'off_heap_arena.dart';
import 'progress_view_model.dart';
import 'schema.dart';
import 'tracing.dart';
import 'worker_pool.dart';

/// Local file indexing job for extracting pre-computed skeleton chunks and pointer tables.
class LocalIndexingJob {
  final int fileIndex;
  final String filePath;
  final String relativePath;
  final String routingType;
  final ManifestArtifact? artifact;

  /// Members of an archive job.
  ///
  /// With a source [artifact] they describe the local archive: their chunk
  /// lists are trusted and only members with a needed hash are extracted.
  /// Without one (fallback donors, for example in a cross-config upgrade)
  /// they are the target's members: every local member is extracted and
  /// re-chunked from scratch with [fastCdcConfig], and these members only
  /// tell how same-named local members are routed.
  final List<ManifestArtifact>? childArtifacts;
  final Set<String> neededHashes;
  final List<FastPathChunkCoord>? cachedChunkCoords;
  final int zstdLevel;
  final bool recordTrace;
  final bool returnOffHeap;
  final FastCdcConfig fastCdcConfig;

  RoutingType get route => RoutingType.fromString(routingType);

  LocalIndexingJob({
    required this.fileIndex,
    required this.filePath,
    required this.relativePath,
    required this.routingType,
    this.artifact,
    this.childArtifacts,
    Set<String>? neededHashes,
    this.cachedChunkCoords,
    this.zstdLevel = 15,
    this.recordTrace = false,
    this.returnOffHeap = false,
    this.fastCdcConfig = const FastCdcConfig(),
  }) : neededHashes = neededHashes ?? const {};
}

/// Result of local file indexing job.
class LocalIndexingResult {
  final int fileIndex;
  final String relativePath;
  final String routingType;
  final Map<String, Uint8List> chunks;
  final Map<String, OffHeapChunkRef> offHeapChunks;
  final List<LocalChunkSlice> slices;
  final List<FastPathChunkCoord> chunkCoords;
  final String? refsHash;
  final Uint8List? compressedRefs;
  final Map<String, FastPathEntry>? archiveMembers;
  final int fileSize;
  final String xxh3Hex;
  final int? mtimeUs;
  final bool success;
  final String? error;
  final List<TraceEvent>? traceEvents;

  LocalIndexingResult({
    required this.fileIndex,
    required this.relativePath,
    required this.routingType,
    required this.chunks,
    this.offHeapChunks = const {},
    this.slices = const [],
    this.chunkCoords = const [],
    this.refsHash,
    this.compressedRefs,
    this.archiveMembers,
    this.fileSize = 0,
    this.xxh3Hex = '',
    this.mtimeUs,
    this.success = true,
    this.error,
    this.traceEvents,
  });
}

typedef _LocalIndexingResultMsg = ({int workerId, LocalIndexingResult result});

/// Stateful helper that encapsulates per-file indexing buffers and verified CAS insertion.
class _LocalIndexJobContext {
  final LocalIndexingJob job;
  final int tid;
  final TraceRecorder? tracer;
  final Map<String, Uint8List> chunks = <String, Uint8List>{};
  final Map<String, OffHeapChunkRef> offHeapChunks =
      <String, OffHeapChunkRef>{};
  final List<LocalChunkSlice> slices = <LocalChunkSlice>[];
  final List<FastPathChunkCoord> chunkCoords = <FastPathChunkCoord>[];
  String? refsHash;
  Uint8List? compressedRefs;
  Map<String, FastPathEntry>? archiveMembers;

  _LocalIndexJobContext({
    required this.job,
    required this.tid,
    required this.tracer,
  });

  bool isHashNeeded(String cleanHex, String rawHash) {
    final needed = job.neededHashes;
    return needed.isEmpty ||
        needed.contains(cleanHex) ||
        needed.contains(rawHash);
  }

  /// Verifies that the slice at `[offset, offset + length)` hashes to [hash]
  /// via `xxh3_128` before inserting into [offHeapChunks] or [chunks].
  bool addChunkSlice(
    String hash,
    Uint8List sourceView,
    int offset,
    int length, {
    String? verifiedCleanHex,
  }) {
    if (offset < 0 || length < 0 || offset + length > sourceView.length) {
      return false;
    }
    final clean = cleanHashPrefix(hash.toLowerCase()).toLowerCase();
    if (clean.isEmpty) return false;

    final sliceView = Uint8List.sublistView(
      sourceView,
      offset,
      offset + length,
    );
    final actualHex =
        verifiedCleanHex ?? xxh3_128(sliceView).toHex().toLowerCase();
    if (actualHex != clean) {
      return false;
    }

    if (job.returnOffHeap) {
      final existing = offHeapChunks[clean];
      if (existing != null && existing.address != 0) {
        return true;
      }
      final buf = OffHeapBuffer.fromBytes(sliceView);
      offHeapChunks[clean] = OffHeapChunkRef(buf.address, buf.length);
      return true;
    }

    final existing = chunks[clean] ?? chunks[hash];
    final payload = existing ?? Uint8List.fromList(sliceView);
    chunks[hash] = payload;
    chunks[clean] = payload;
    chunks['xxh128:$clean'] = payload;
    chunks['xxh3:$clean'] = payload;
    return true;
  }

  bool addChunk(String hash, Uint8List data, {String? verifiedCleanHex}) {
    return addChunkSlice(
      hash,
      data,
      0,
      data.length,
      verifiedCleanHex: verifiedCleanHex,
    );
  }

  List<ChunkBoundary> computeCdcBoundaries(
    Uint8List bytes, {
    required bool isPdb,
  }) {
    final cdc = job.fastCdcConfig;
    if (isPdb) {
      return FastCDC.computeMsfPageBoundaries(bytes, pageSize: cdc.pdbPageSize);
    }
    return FastCDC.computeBoundaries(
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

  void _indexSliceIfNeeded(
    String rawHash,
    String cleanHex,
    Uint8List source,
    int offset,
    int length,
  ) {
    if (isHashNeeded(cleanHex, rawHash)) {
      addChunkSlice(
        rawHash,
        source,
        offset,
        length,
        verifiedCleanHex: cleanHex,
      );
    }
  }

  void _harvestCdcBoundariesToMemory(
    Uint8List source, {
    required bool isPdb,
    List<FastPathChunkCoord>? targetCoords,
  }) {
    final boundaries = computeCdcBoundaries(source, isPdb: isPdb);
    for (final (start, end) in boundaries) {
      final len = end - start + 1;
      final slice = Uint8List.sublistView(source, start, end + 1);
      final hex = xxh3_128(slice).toHex().toLowerCase();
      targetCoords?.add(
        FastPathChunkCoord(hash: hex, offset: start, length: len),
      );
      _indexSliceIfNeeded(hex, hex, source, start, len);
    }
  }

  static ({
    List<({int offset, int length, String rawHash, String cleanHash})> verified,
    bool allMatched,
  })
  _verifyManifestSlices(Uint8List source, List<ManifestChunk> manifestChunks) {
    final verified =
        <({int offset, int length, String rawHash, String cleanHash})>[];
    var offset = 0;
    var allMatched = true;
    for (final c in manifestChunks) {
      final clean = cleanHashPrefix(c.hash.toLowerCase()).toLowerCase();
      final inBounds = c.size >= 0 && offset + c.size <= source.length;
      if (inBounds) {
        final slice = Uint8List.sublistView(source, offset, offset + c.size);
        final actualHex = xxh3_128(slice).toHex().toLowerCase();
        if (actualHex == clean) {
          verified.add((
            offset: offset,
            length: c.size,
            rawHash: c.hash,
            cleanHash: clean,
          ));
        } else {
          allMatched = false;
        }
      } else {
        allMatched = false;
      }
      offset += c.size;
    }
    return (
      verified: verified,
      allMatched: allMatched && offset == source.length,
    );
  }

  static ({
    List<({int offset, int length, String rawHash, String cleanHash})> verified,
    bool allMatched,
  })
  _verifyCachedCoordSlices(
    Uint8List source,
    List<FastPathChunkCoord> cachedCoords,
  ) {
    final verified =
        <({int offset, int length, String rawHash, String cleanHash})>[];
    var allMatched = true;
    for (final coord in cachedCoords) {
      final clean = cleanHashPrefix(coord.hash.toLowerCase()).toLowerCase();
      final inBounds =
          coord.offset >= 0 &&
          coord.length >= 0 &&
          coord.offset + coord.length <= source.length;
      if (inBounds) {
        final slice = Uint8List.sublistView(
          source,
          coord.offset,
          coord.offset + coord.length,
        );
        final actualHex = xxh3_128(slice).toHex().toLowerCase();
        if (actualHex == clean) {
          verified.add((
            offset: coord.offset,
            length: coord.length,
            rawHash: coord.hash,
            cleanHash: clean,
          ));
        } else {
          allMatched = false;
        }
      } else {
        allMatched = false;
      }
    }
    return (verified: verified, allMatched: allMatched);
  }

  ({
    List<({int offset, int length, String rawHash, String cleanHash})> verified,
    bool allMatched,
  })?
  _tryVerifyPrecomputedSlices(
    Uint8List source, {
    List<ManifestChunk>? manifestChunks,
    List<FastPathChunkCoord>? cachedCoords,
  }) {
    if (manifestChunks != null) {
      return _verifyManifestSlices(source, manifestChunks);
    }
    if (cachedCoords != null && cachedCoords.isNotEmpty) {
      return _verifyCachedCoordSlices(source, cachedCoords);
    }
    return null;
  }

  List<FastPathChunkCoord> indexBytesToMemory(
    Uint8List source, {
    required bool isPdb,
    List<ManifestChunk>? manifestChunks,
    List<FastPathChunkCoord>? cachedCoords,
  }) {
    final coords = <FastPathChunkCoord>[];
    final precomputed = _tryVerifyPrecomputedSlices(
      source,
      manifestChunks: manifestChunks,
      cachedCoords: cachedCoords,
    );
    if (precomputed != null) {
      for (final s in precomputed.verified) {
        coords.add(
          FastPathChunkCoord(
            hash: s.cleanHash,
            offset: s.offset,
            length: s.length,
          ),
        );
        _indexSliceIfNeeded(s.rawHash, s.cleanHash, source, s.offset, s.length);
      }
      if (!precomputed.allMatched) {
        _harvestCdcBoundariesToMemory(
          source,
          isPdb: isPdb,
          targetCoords: coords.isEmpty ? coords : null,
        );
      }
      return coords;
    }

    _harvestCdcBoundariesToMemory(source, isPdb: isPdb, targetCoords: coords);
    return coords;
  }

  void _indexRefsSubChunks(
    Uint8List refsBytes,
    List<ManifestChunk>? expRefsChunks,
  ) {
    if (expRefsChunks != null && expRefsChunks.isNotEmpty) {
      final (:verified, :allMatched) = _verifyManifestSlices(
        refsBytes,
        expRefsChunks,
      );
      for (final s in verified) {
        _indexSliceIfNeeded(
          s.rawHash,
          s.cleanHash,
          refsBytes,
          s.offset,
          s.length,
        );
      }
      if (!allMatched && refsBytes.isNotEmpty) {
        _harvestCdcBoundariesToMemory(refsBytes, isPdb: false);
      }
      return;
    }

    if (refsBytes.isNotEmpty) {
      _harvestCdcBoundariesToMemory(refsBytes, isPdb: false);
    }
  }

  bool _shouldCompressRefs(
    Uint8List splitRefs,
    String? expClean,
    String? expRefsHash,
    NormalizationMetadata? norm,
  ) {
    final hasRefsChunks =
        norm?.refsChunks != null && norm!.refsChunks!.isNotEmpty;
    if (hasRefsChunks) {
      return false;
    }
    if (norm == null && splitRefs.length > kRefsCdcThresholdBytes) {
      return false;
    }
    if (job.neededHashes.isEmpty) return true;
    if (expClean == null && norm == null) return true;
    if (expClean != null && isHashNeeded(expClean, expRefsHash!)) return true;
    return false;
  }

  String? indexRefsPayload(
    Uint8List splitRefs,
    NormalizationMetadata? norm, {
    required bool storeTopLevelCompressedRefs,
  }) {
    _indexRefsSubChunks(splitRefs, norm?.refsChunks);

    final expRefsHash = norm?.refsHash;
    final expClean = (expRefsHash != null && expRefsHash.isNotEmpty)
        ? cleanHashPrefix(expRefsHash.toLowerCase()).toLowerCase()
        : null;

    if (!_shouldCompressRefs(splitRefs, expClean, expRefsHash, norm)) {
      if (expRefsHash != null && expRefsHash.isNotEmpty) {
        return expRefsHash;
      }
      return splitRefs.length > kRefsCdcThresholdBytes
          ? xxh3_128(splitRefs).toHex().toLowerCase()
          : null;
    }

    final zLevel = splitRefs.length > 50 * 1024 * 1024 ? 9 : job.zstdLevel;
    final compRefs = TriPathDispatcher.compressZstd(splitRefs, level: zLevel);
    final calcHex = xxh3_128(compRefs).toHex().toLowerCase();
    addChunk(calcHex, compRefs, verifiedCleanHex: calcHex);
    if (expClean != null && expClean == calcHex) {
      addChunk(expClean, compRefs, verifiedCleanHex: calcHex);
    }
    if (storeTopLevelCompressedRefs && !job.returnOffHeap) {
      compressedRefs = compRefs;
    }
    return (expClean != null && expClean == calcHex) ? expRefsHash : calcHex;
  }

  ZucchiniPointerSplitResult? _splitExecutableOffHeap(
    OffHeapBuffer buf,
    Uint8List bytes, {
    required String traceName,
    required Map<String, Object?> traceArgs,
  }) {
    if (buf.length <= 0 || !TriPathDispatcher.hasExecutableMagic(bytes)) {
      return null;
    }
    if (tracer != null) {
      return tracer!.traceSync(
        traceName,
        () => ZucchiniRunner.splitInPlacePointer(buf.pointer, buf.length),
        category: 'zucchini',
        args: traceArgs,
        tid: tid,
      );
    }
    return ZucchiniRunner.splitInPlacePointer(buf.pointer, buf.length);
  }

  void indexNormalizedCdcFile(
    OffHeapBuffer fileBuf,
    Uint8List fileBytes,
    int fileSize,
  ) {
    final split = _splitExecutableOffHeap(
      fileBuf,
      fileBytes,
      traceName: 'zucchini_split_index',
      traceArgs: {'path': job.relativePath, 'size': fileSize},
    );
    final refsBuf = (split != null && split.success && split.refsAddress != 0)
        ? OffHeapBuffer.fromAddress(split.refsAddress, split.refsLength)
        : null;
    final skelBuf =
        (split != null && split.success && split.skeletonAddress != 0)
        ? OffHeapBuffer.fromAddress(split.skeletonAddress, split.skeletonLength)
        : null;
    try {
      final splitOk = split != null && split.success;
      if (!splitOk &&
          (job.artifact == null || job.artifact!.route == RoutingType.cdc)) {
        indexCdcFile(fileBytes);
        return;
      }
      final skel = splitOk
          ? (skelBuf?.asTypedList() ?? fileBytes)
          : (job.artifact?.normalization?.skeletonSize == fileSize
                ? fileBytes
                : null);
      if (skel == null) return;

      final splitRefs = splitOk
          ? (refsBuf?.asTypedList() ?? Uint8List(0))
          : Uint8List(0);
      final isPdb = job.relativePath.toLowerCase().endsWith('.pdb');
      chunkCoords.addAll(
        indexBytesToMemory(
          skel,
          isPdb: isPdb,
          manifestChunks: job.artifact?.chunks,
          cachedCoords: job.cachedChunkCoords,
        ),
      );
      refsHash = indexRefsPayload(
        splitRefs,
        job.artifact?.normalization,
        storeTopLevelCompressedRefs: true,
      );
    } finally {
      refsBuf?.free();
      skelBuf?.free();
    }
  }

  void _populateCdcSlicesFromBoundaries(Uint8List fileBytes, bool isPdb) {
    final boundaries = computeCdcBoundaries(fileBytes, isPdb: isPdb);
    for (final (start, end) in boundaries) {
      final len = end - start + 1;
      final slice = Uint8List.sublistView(fileBytes, start, end + 1);
      final hex = xxh3_128(slice).toHex().toLowerCase();
      chunkCoords.add(
        FastPathChunkCoord(hash: hex, offset: start, length: len),
      );
      slices.add(
        LocalChunkSlice(
          filePath: job.filePath,
          offset: start,
          size: len,
          hash: hex,
        ),
      );
    }
  }

  void indexCdcFile(Uint8List fileBytes) {
    final isPdb = job.relativePath.toLowerCase().endsWith('.pdb');
    final precomputed = _tryVerifyPrecomputedSlices(
      fileBytes,
      manifestChunks: job.artifact?.chunks,
      cachedCoords: job.cachedChunkCoords,
    );
    if (precomputed != null) {
      for (final s in precomputed.verified) {
        chunkCoords.add(
          FastPathChunkCoord(
            hash: s.cleanHash,
            offset: s.offset,
            length: s.length,
          ),
        );
        slices.add(
          LocalChunkSlice(
            filePath: job.filePath,
            offset: s.offset,
            size: s.length,
            hash: s.rawHash,
          ),
        );
      }
      if (!precomputed.allMatched && chunkCoords.isEmpty) {
        _populateCdcSlicesFromBoundaries(fileBytes, isPdb);
      }
      return;
    }

    _populateCdcSlicesFromBoundaries(fileBytes, isPdb);
  }

  Map<String, ManifestArtifact> _buildArchiveChildMap() {
    final childMap = <String, ManifestArtifact>{};
    if (job.childArtifacts == null) return childMap;
    for (final c in job.childArtifacts!) {
      childMap[c.path] = c;
      if (isArchivePath(c.path)) {
        childMap[decodeArchivePath(c.path).internalPath] = c;
      }
    }
    return childMap;
  }

  bool _childHasNeededHash(ManifestArtifact child) {
    final chunksList = child.chunks;
    if (chunksList != null) {
      for (final c in chunksList) {
        final clean = cleanHashPrefix(c.hash.toLowerCase()).toLowerCase();
        if (isHashNeeded(clean, c.hash)) return true;
      }
    }
    final norm = child.normalization;
    if (norm == null) return false;
    final cleanRefs = cleanHashPrefix(norm.refsHash.toLowerCase())
        .toLowerCase();
    if (isHashNeeded(cleanRefs, norm.refsHash)) return true;
    final refsChunks = norm.refsChunks;
    if (refsChunks == null) return false;
    for (final rc in refsChunks) {
      final clean = cleanHashPrefix(rc.hash.toLowerCase()).toLowerCase();
      if (isHashNeeded(clean, rc.hash)) return true;
    }
    return false;
  }

  /// Whether [LocalIndexingJob.childArtifacts] describe the bytes of the
  /// local archive (see [LocalIndexingJob.childArtifacts]).
  bool get _childrenDescribeLocalArchive => job.artifact != null;

  bool _shouldExtractArchiveMember(
    String entryName,
    Map<String, ManifestArtifact> childMap,
  ) {
    // Without a source artifact, renamed or changed members can still donate
    // chunks, and names say nothing about which chunks they hold.
    if (job.neededHashes.isEmpty || !_childrenDescribeLocalArchive) {
      return true;
    }
    final doubleEncoded = encodeArchivePath(job.relativePath, entryName);
    final child = childMap[doubleEncoded] ?? childMap[entryName];
    if (child == null) {
      return job.childArtifacts == null;
    }
    return _childHasNeededHash(child);
  }

  (List<FastPathChunkCoord>, String?) _indexNormalizedArchiveMember(
    ArchiveEntry entry, {
    required List<ManifestChunk>? manifestChunks,
    required NormalizationMetadata? normalization,
  }) {
    final offHeap = entry.offHeapBuffer;
    if (offHeap == null) {
      return (const <FastPathChunkCoord>[], null);
    }
    final split = _splitExecutableOffHeap(
      offHeap,
      entry.data,
      traceName: 'zucchini_split_member_index',
      traceArgs: {'member': entry.name, 'size': entry.data.length},
    );
    if (split == null || !split.success) {
      if (normalization == null) {
        final isPdb = entry.name.toLowerCase().endsWith('.pdb');
        return (
          indexBytesToMemory(
            entry.data,
            isPdb: isPdb,
            manifestChunks: manifestChunks,
          ),
          null,
        );
      }
      return (const <FastPathChunkCoord>[], null);
    }
    final refsBuf = split.refsAddress != 0
        ? OffHeapBuffer.fromAddress(split.refsAddress, split.refsLength)
        : null;
    final skelBuf = split.skeletonAddress != 0
        ? OffHeapBuffer.fromAddress(split.skeletonAddress, split.skeletonLength)
        : null;
    try {
      final isPdb = entry.name.toLowerCase().endsWith('.pdb');
      final coords = indexBytesToMemory(
        skelBuf?.asTypedList() ?? entry.data,
        isPdb: isPdb,
        manifestChunks: manifestChunks,
      );
      final childRefsBytes = refsBuf?.asTypedList() ?? Uint8List(0);
      final memberRefsHash = indexRefsPayload(
        childRefsBytes,
        normalization,
        storeTopLevelCompressedRefs: false,
      );
      return (coords, memberRefsHash);
    } finally {
      refsBuf?.free();
      skelBuf?.free();
    }
  }

  void _processArchiveEntry(
    ArchiveEntry entry,
    Map<String, ManifestArtifact> childMap,
  ) {
    final doubleEncoded = encodeArchivePath(job.relativePath, entry.name);
    final child = childMap[doubleEncoded] ?? childMap[entry.name];
    final memberXxh3 = xxh3_128(entry.data).toHex().toLowerCase();
    final isPdb = entry.name.toLowerCase().endsWith('.pdb');

    List<FastPathChunkCoord> memberChunkCoords;
    String? memberRefsHash;

    // Target members' chunk lists describe other bytes, so fallback archives
    // re-chunk every member from scratch (complete coordinates even when the
    // member changed), and members unknown to the target are routed by magic.
    final trustChild = _childrenDescribeLocalArchive;
    final isNormalized = child != null
        ? child.route == RoutingType.normalizedCdc
        : !trustChild && TriPathDispatcher.hasExecutableMagic(entry.data);
    final manifestChunks = trustChild ? child?.chunks : null;
    if (isNormalized) {
      (memberChunkCoords, memberRefsHash) = _indexNormalizedArchiveMember(
        entry,
        manifestChunks: manifestChunks,
        normalization: child?.normalization,
      );
    } else {
      memberChunkCoords = indexBytesToMemory(
        entry.data,
        isPdb: isPdb,
        manifestChunks: manifestChunks,
      );
    }

    archiveMembers![entry.name] = FastPathEntry(
      path: entry.name,
      size: entry.data.length,
      xxh3Hex: memberXxh3,
      mode: entry.mode,
      chunkCoords: memberChunkCoords,
      refsHash: memberRefsHash,
    );
  }

  void indexArchiveFile(OffHeapBuffer fileBuf, int fileSize) {
    final childMap = _buildArchiveChildMap();
    archiveMembers = <String, FastPathEntry>{};

    void runUnroll() {
      ArchiveUtil.forEachEntryOffHeap(
        fileBuf.pointer,
        fileBuf.length,
        shouldExtract: (name, _) => _shouldExtractArchiveMember(name, childMap),
        onEntry: (entry) => _processArchiveEntry(entry, childMap),
      );
    }

    if (tracer != null) {
      tracer!.traceSync(
        'unroll_archive_index',
        runUnroll,
        category: 'archive',
        args: {'path': job.relativePath, 'size': fileSize},
        tid: tid,
      );
    } else {
      runUnroll();
    }
  }
}

/// Multi-isolate local file indexing routines for [WorkerPool].
extension IndexWorkerPool on WorkerPool {
  static double _computeIndexJobWeight(LocalIndexingJob job) {
    final multiplier = switch (job.route) {
      RoutingType.archive => 2.5,
      RoutingType.normalizedCdc => 1.8,
      RoutingType.cdc ||
      RoutingType.blob ||
      RoutingType.dir ||
      RoutingType.symlink => 1.0,
    };
    final sizeBytes = job.artifact?.finalSize ?? 1024;
    return sizeBytes.clamp(1, 0x7FFFFFFFFFFFFFFF) * multiplier;
  }

  static List<ListQueue<LocalIndexingJob>> _buildLptWorkerQueues(
    List<LocalIndexingJob> jobs,
    int numWorkers,
  ) {
    final sortedJobs = List<LocalIndexingJob>.from(jobs)
      ..sort((a, b) {
        final cmp = _computeIndexJobWeight(b)
            .compareTo(_computeIndexJobWeight(a));
        return cmp != 0 ? cmp : a.fileIndex.compareTo(b.fileIndex);
      });

    final workerQueues = List.generate(
      numWorkers,
      (_) => ListQueue<LocalIndexingJob>(),
    );
    final bucketLoads = List<double>.filled(numWorkers, 0.0);

    for (final job in sortedJobs) {
      var minWorker = 0;
      var minLoad = bucketLoads[0];
      for (int w = 1; w < numWorkers; w++) {
        if (bucketLoads[w] < minLoad) {
          minLoad = bucketLoads[w];
          minWorker = w;
        }
      }
      workerQueues[minWorker].addLast(job);
      bucketLoads[minWorker] += _computeIndexJobWeight(job);
    }
    return workerQueues;
  }

  static LocalIndexingJob? _popOrStealJob(
    List<ListQueue<LocalIndexingJob>> workerQueues,
    int workerId,
  ) {
    if (workerQueues[workerId].isNotEmpty) {
      return workerQueues[workerId].removeFirst();
    }
    var maxPending = 0;
    var maxPendingIdx = -1;
    for (int w = 0; w < workerQueues.length; w++) {
      if (workerQueues[w].length > maxPending) {
        maxPending = workerQueues[w].length;
        maxPendingIdx = w;
      }
    }
    if (maxPendingIdx != -1 && maxPending > 0) {
      return workerQueues[maxPendingIdx].removeLast();
    }
    return null;
  }

  static void _freeOffHeapChunkMap(
    Map<String, OffHeapChunkRef> offHeapChunks, [
    Set<int>? freedAddresses,
  ]) {
    if (offHeapChunks.isEmpty) return;
    final freed = freedAddresses ?? <int>{};
    for (final ref in offHeapChunks.values) {
      if (ref.address != 0 && freed.add(ref.address)) {
        ref.free();
      }
    }
    offHeapChunks.clear();
  }

  static List<LocalIndexingResult> _indexFilesSequential(
    List<LocalIndexingJob> jobs, {
    ProgressViewModel? progress,
    TraceRecorder? tracer,
    void Function(LocalIndexingResult result, int completed, int total)?
    onProgress,
  }) {
    final results = <LocalIndexingResult>[];
    for (int i = 0; i < jobs.length; i++) {
      final job = jobs[i];
      LocalIndexingResult res;
      try {
        res = _processLocalIndexingJob(job, tid: 1);
      } catch (e, st) {
        res = LocalIndexingResult(
          fileIndex: job.fileIndex,
          relativePath: job.relativePath,
          routingType: job.routingType,
          chunks: const {},
          success: false,
          error: '$e\n$st',
        );
      }
      if (tracer != null && res.traceEvents != null) {
        for (final ev in res.traceEvents!) {
          tracer.addEvent(ev);
        }
      }
      results.add(res);
      onProgress?.call(res, i + 1, jobs.length);
      progress?.incrementItems(1, res.fileSize, res.relativePath);
    }
    return results;
  }

  static void _recordIndexResultTrace(
    TraceRecorder? tracer,
    LocalIndexingResult result,
    int completedJobs,
  ) {
    if (tracer == null) return;
    if (result.traceEvents != null) {
      for (final ev in result.traceEvents!) {
        tracer.addEvent(ev);
      }
    }
    tracer.counter('memory', {
      'rss_mb': ProcessInfo.currentRss ~/ (1024 * 1024),
      'indexed_jobs': completedJobs,
    });
  }

  static void _freeResultsOffHeapMaps(List<LocalIndexingResult?> resultsMap) {
    final freed = <int>{};
    for (final r in resultsMap) {
      if (r != null) {
        _freeOffHeapChunkMap(r.offHeapChunks, freed);
      }
    }
  }

  static void _handleIndexWorkerMessage({
    required Object? msg,
    required Completer<void> completer,
    required bool Function() isShuttingDown,
    required List<LocalIndexingResult?> resultsMap,
    required int Function() incrementCompletedJobs,
    required int totalJobs,
    required void Function(int workerId) dispatchNext,
    TraceRecorder? tracer,
    ProgressViewModel? progress,
    void Function(LocalIndexingResult result, int completed, int total)?
    onProgress,
  }) {
    if (msg is List && msg.length >= 2) {
      if (!completer.isCompleted) {
        completer.completeError(
          StateError('Uncaught isolate error: ${msg[0]}\n${msg[1]}'),
        );
      }
      return;
    }
    if (msg is! _LocalIndexingResultMsg) return;
    if (isShuttingDown() || completer.isCompleted) {
      _freeOffHeapChunkMap(msg.result.offHeapChunks);
      return;
    }

    final completedJobs = incrementCompletedJobs();
    _recordIndexResultTrace(tracer, msg.result, completedJobs);
    resultsMap[msg.result.fileIndex] = msg.result;

    onProgress?.call(msg.result, completedJobs, totalJobs);
    progress?.incrementItems(1, msg.result.fileSize, msg.result.relativePath);

    dispatchNext(msg.workerId);
    if (completedJobs == totalJobs && !completer.isCompleted) {
      completer.complete();
    }
  }

  static void _dispatchNextIndexJob({
    required int workerId,
    required bool shuttingDown,
    required bool isCompleted,
    required List<ListQueue<LocalIndexingJob>> workerQueues,
    required List<SendPort> workerSendPorts,
    required Set<int> retiredWorkers,
    ProgressViewModel? progress,
  }) {
    if (shuttingDown || isCompleted) return;
    final nextJob = _popOrStealJob(workerQueues, workerId);
    if (nextJob == null) {
      retiredWorkers.add(workerId);
    }
    workerSendPorts[workerId].send(nextJob);
    progress?.setWorkerStatus(workerId, nextJob?.relativePath ?? 'Idle');
  }

  /// Indexes [jobs] in parallel across worker isolates using Greedy Min-Heap LPT scheduling.
  Future<List<LocalIndexingResult>> indexFilesParallel(
    List<LocalIndexingJob> jobs, {
    ProgressViewModel? progress,
    TraceRecorder? tracer,
    void Function(LocalIndexingResult result, int completed, int total)?
    onProgress,
  }) async {
    if (jobs.isEmpty) return [];
    if (concurrency <= 1 || jobs.length <= 1) {
      return _indexFilesSequential(
        jobs,
        progress: progress,
        tracer: tracer,
        onProgress: onProgress,
      );
    }

    final totalJobs = jobs.length;
    final resultsMap = List<LocalIndexingResult?>.filled(totalJobs, null);
    final numWorkers = concurrency.clamp(1, 8).clamp(1, totalJobs);
    final workerQueues = _buildLptWorkerQueues(jobs, numWorkers);

    final responsePort = ReceivePort();
    final responseStream = responsePort.asBroadcastStream();
    final workerSendPorts = <SendPort>[];
    final isolates = <Isolate>[];
    final exitPorts = <ReceivePort>[];
    final exitFutures = <Future<void>>[];
    final activeSubscriptions = <StreamSubscription<dynamic>>[];
    final retiredWorkers = <int>{};
    final completer = Completer<void>();
    var completedJobs = 0;
    var shuttingDown = false;
    var succeeded = false;

    void dispatchNext(int workerId) => _dispatchNextIndexJob(
      workerId: workerId,
      shuttingDown: shuttingDown,
      isCompleted: completer.isCompleted,
      workerQueues: workerQueues,
      workerSendPorts: workerSendPorts,
      retiredWorkers: retiredWorkers,
      progress: progress,
    );

    try {
      await spawnWorkers(
        numWorkers: numWorkers,
        entryPoint: _indexingWorkerEntryPoint,
        responsePort: responsePort,
        responseStream: responseStream,
        workerSendPorts: workerSendPorts,
        isolates: isolates,
        exitPorts: exitPorts,
        exitFutures: exitFutures,
        activeSubscriptions: activeSubscriptions,
        onWorkerExited: (workerId) {
          if (!shuttingDown &&
              !completer.isCompleted &&
              !retiredWorkers.contains(workerId)) {
            completer.completeError(
              StateError(
                'Indexing worker isolate $workerId terminated unexpectedly',
              ),
            );
          }
        },
      );

      final resultSub = responseStream.listen((msg) {
        try {
          _handleIndexWorkerMessage(
            msg: msg,
            completer: completer,
            isShuttingDown: () => shuttingDown,
            resultsMap: resultsMap,
            incrementCompletedJobs: () => ++completedJobs,
            totalJobs: totalJobs,
            dispatchNext: dispatchNext,
            tracer: tracer,
            progress: progress,
            onProgress: onProgress,
          );
        } catch (e, st) {
          if (!completer.isCompleted) {
            completer.completeError(e, st);
          }
        }
      });
      activeSubscriptions.add(resultSub);

      for (int i = 0; i < numWorkers; i++) {
        dispatchNext(i);
      }

      await completer.future;
      succeeded = true;
    } finally {
      shuttingDown = true;
      final allExited = await shutdownWorkerPool(
        workerSendPorts: workerSendPorts,
        isolates: isolates,
        exitFutures: exitFutures,
        exitPorts: exitPorts,
        activeSubscriptions: activeSubscriptions,
        responsePort: responsePort,
      );
      if (!succeeded && allExited) {
        _freeResultsOffHeapMaps(resultsMap);
      }
    }

    return [for (final r in resultsMap) ?r];
  }

  static LocalIndexingResult _processLocalIndexingJob(
    LocalIndexingJob job, {
    int tid = 1,
  }) {
    final tracer = job.recordTrace
        ? TraceRecorder(defaultTid: tid, recordMetadata: false)
        : null;
    tracer?.begin(
      'local_index_file',
      category: 'indexing',
      args: {'path': job.relativePath, 'route': job.routingType},
      tid: tid,
    );

    final file = File(job.filePath);
    if (!file.existsSync()) {
      tracer?.end('local_index_file', category: 'indexing', tid: tid);
      return LocalIndexingResult(
        fileIndex: job.fileIndex,
        relativePath: job.relativePath,
        routingType: job.routingType,
        chunks: const {},
        success: false,
        error: 'File not found: ${job.filePath}',
        traceEvents: tracer?.events.toList(),
      );
    }

    final mtimeUs = file.statSync().modified.microsecondsSinceEpoch;
    final fileBuf = OffHeapBuffer.fromFile(file);
    final ctx = _LocalIndexJobContext(job: job, tid: tid, tracer: tracer);
    var succeeded = false;
    try {
      final fileBytes = fileBuf.asTypedList();
      final fileSize = fileBuf.length;
      final fileXxh3 = xxh3_128(fileBytes).toHex();

      switch (job.route) {
        case RoutingType.normalizedCdc:
          ctx.indexNormalizedCdcFile(fileBuf, fileBytes, fileSize);
        case RoutingType.archive:
          ctx.indexArchiveFile(fileBuf, fileSize);
        case RoutingType.cdc:
          ctx.indexCdcFile(fileBytes);
        case RoutingType.blob || RoutingType.dir || RoutingType.symlink:
          break;
      }

      tracer?.end('local_index_file', category: 'indexing', tid: tid);
      succeeded = true;
      return LocalIndexingResult(
        fileIndex: job.fileIndex,
        relativePath: job.relativePath,
        routingType: job.routingType,
        chunks: ctx.chunks,
        offHeapChunks: ctx.offHeapChunks,
        slices: ctx.slices,
        chunkCoords: ctx.chunkCoords,
        refsHash: ctx.refsHash,
        compressedRefs: ctx.compressedRefs,
        archiveMembers: ctx.archiveMembers,
        fileSize: fileSize,
        xxh3Hex: fileXxh3,
        mtimeUs: mtimeUs,
        success: true,
        traceEvents: tracer?.events.toList(),
      );
    } finally {
      if (!succeeded) {
        _freeOffHeapChunkMap(ctx.offHeapChunks);
      }
      fileBuf.free();
    }
  }

  static void _indexingWorkerEntryPoint(WorkerInitMsg init) {
    final (sendPort, workerId) = init;
    final commandPort = ReceivePort();
    sendPort.send((workerId, commandPort.sendPort));

    commandPort.listen((message) {
      if (message is LocalIndexingJob) {
        try {
          final result = _processLocalIndexingJob(message, tid: workerId + 2);
          final _LocalIndexingResultMsg resMsg = (
            workerId: workerId,
            result: result,
          );
          sendPort.send(resMsg);
        } catch (e, st) {
          final _LocalIndexingResultMsg errMsg = (
            workerId: workerId,
            result: LocalIndexingResult(
              fileIndex: message.fileIndex,
              relativePath: message.relativePath,
              routingType: message.routingType,
              chunks: const {},
              success: false,
              error: '$e\n$st',
            ),
          );
          sendPort.send(errMsg);
        }
      } else if (message == null) {
        ZstdFfi.freeContext();
        LibdeflateFfi.freeContext();
        PosixFfi.trimNativeHeap(0);
        commandPort.close();
        Isolate.current.kill();
      }
    });
  }
}
