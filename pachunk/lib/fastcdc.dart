import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'common/schema.dart';
import 'xxh3_128.dart';

typedef ChunkBoundary = (int start, int stop);

class ChunkInfo {
  final XXH128Digest digest;
  final int size;

  ChunkInfo({required this.digest, required this.size});

  /// Backward-compatible 64-bit low integer hash
  int get hash => digest.low;

  /// Full 128-bit hex representation ('xxh128:<32hex>')
  String get hexHash => digest.toString();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ChunkInfo && digest == other.digest && size == other.size;

  @override
  int get hashCode => digest.hashCode ^ size;

  @override
  String toString() => '$hexHash ($size bytes)';
}

/// Fast Content-Defined Chunking (FastCDC) implementation utilizing the Gear rolling hash
/// and dual-mask normalized chunking.
class FastCDC {
  /// Minimum chunk size of the production (`t0`) profile: no cut point is
  /// tested before `start + minSize - 1`.
  static const int defaultMinSize = 4096;

  /// Normalization point (`mid`) of the production (`t0`) profile, where
  /// [computeBoundaries] switches from [defaultMaskS] to [defaultMaskL].
  ///
  /// This is not the mean chunk size. The pairing with [defaultMaskS] =
  /// `0x7fff` (15 bits, not the `b + 2 = 17` bits of textbook FastCDC NC-2) is
  /// intentional: it targets an empirical **~24 KiB** mean chunk size
  /// (24,911 B on uniform random bytes) for the production baseline. Do not
  /// "correct" these constants; every chunk boundary, manifest, and packfile
  /// built with the defaults depends on them. Select a different chunk size
  /// with a non-default `FastCdcConfig` profile instead.
  static const int defaultAvgSize = 32_768;

  /// Maximum chunk size of the production (`t0`) profile: chunks are cut at
  /// `start + maxSize - 1` when no content-defined cut point is found.
  static const int defaultMaxSize = 262_144;

  /// Small-phase (strict) mask of the production (`t0`) profile, tested
  /// between `minSize` and [defaultAvgSize].
  ///
  /// 15 bits give a cut probability of `2^-15` per byte, so many chunks end
  /// before the 32 KiB normalization point. Together with [defaultMinSize] and
  /// [defaultMaskL] this intentionally yields the empirical ~24 KiB mean chunk
  /// size of the production baseline.
  static const int defaultMaskS = 0x7FFF;

  /// Large-phase (loose) mask of the production (`t0`) profile, tested
  /// between [defaultAvgSize] and [defaultMaxSize] (12 bits, `2^-12` per byte).
  static const int defaultMaskL = 0x0FFF;

  /// FastCDC 4KB average profile constants
  static const int fastCdc4kMinSize = 1024;
  static const int fastCdc4kAvgSize = 4096;
  static const int fastCdc4kMaxSize = 16_384;
  static const int fastCdc4kMaskS = 0x0FFF;
  static const int fastCdc4kMaskL = 0x01FF;

  /// FastCDC 64KB average profile constants
  static const int fastCdc64kMinSize = 8192;
  static const int fastCdc64kAvgSize = 65_536;
  static const int fastCdc64kMaxSize = 262_144;
  static const int fastCdc64kMaskS = 0xFFFF;
  static const int fastCdc64kMaskL = 0x1FFF;

  /// MSF fixed page size constants (4096-byte blocks)
  static const int msfPageSize4k = 4096;

  /// Canonical 64-bit SplitMix64 seed used to generate [gearTable].
  static const int defaultGearSeed = 0x853c_49e6_748f_ea9b;

  /// Right shift applied to the Gear fingerprint before masking, so the masks
  /// test entropy-mixed bits `[16, 16 + maskBits)` of the 64-bit hash.
  static const int defaultShift = 16;

  /// [defaultGearSeed] as recorded in `fastcdc.gear_seed`.
  static const String kGearSeedHex = '0x853c49e6748fea9b';

  /// Builds a 256-element 64-bit Gear table from [seed] using unsigned SplitMix64.
  static Uint64List buildGearTable([int seed = defaultGearSeed]) {
    final table = Uint64List(256);
    int state = seed;
    for (int i = 0; i < 256; i++) {
      state = (state + 0x9e37_79b9_7f4a_7c15) & 0xFFFFFFFFFFFFFFFF;
      int z = state;
      z = (z ^ (z >>> 30)) * 0xbf58_476d_1ce4_e5b9;
      z = (z ^ (z >>> 27)) * 0x94d0_49bb_1331_11eb;
      table[i] = z ^ (z >>> 31);
    }
    return table;
  }

  /// Canonical 256-element 64-bit Gear table with uniform bit entropy.
  static final Uint64List gearTable = buildGearTable(defaultGearSeed);

  @pragma('vm:prefer-inline')
  static int _findCutOffset(
    Uint8List data,
    Uint64List table,
    int start,
    int minSize,
    int mid,
    int end,
    int maskS,
    int maskL,
    int shift,
  ) {
    int fp = 0;
    int i = start + minSize - 1;
    // Small phase: [start + minSize - 1, mid] with stricter maskS on entropy-mixed bits
    for (; i <= mid; i++) {
      fp = ((fp << 1) + table[data[i]]) & 0xFFFFFFFFFFFFFFFF;
      if (((fp >>> shift) & maskS) == 0) {
        return i;
      }
    }
    // Large phase: (mid, end) with looser maskL on entropy-mixed bits
    for (; i < end; i++) {
      fp = ((fp << 1) + table[data[i]]) & 0xFFFFFFFFFFFFFFFF;
      if (((fp >>> shift) & maskL) == 0) {
        return i;
      }
    }
    return end;
  }

  /// Computes chunk boundaries using Gear rolling hash with normalized chunking.
  @pragma('vm:prefer-inline')
  static List<ChunkBoundary> computeBoundaries(
    Uint8List data, {
    int minSize = defaultMinSize,
    int? avgSize,
    int maxSize = defaultMaxSize,
    int maskS = defaultMaskS,
    int maskL = defaultMaskL,
    int gearSeed = defaultGearSeed,
    int shift = defaultShift,
    Uint64List? gearTable,
  }) {
    final int resolvedAvg =
        avgSize ??
        (minSize <= maxSize
            ? defaultAvgSize.clamp(minSize, maxSize)
            : defaultAvgSize);
    if (minSize < 1 || resolvedAvg < minSize || maxSize < resolvedAvg) {
      throw ArgumentError(
        'Invalid FastCDC chunk size bounds: minSize=$minSize, avgSize=$resolvedAvg, maxSize=$maxSize '
        '(must satisfy 1 <= minSize <= avgSize <= maxSize)',
      );
    }
    if (shift < 0 || shift >= 64) {
      throw ArgumentError.value(shift, 'shift', 'must be in 0..63');
    }
    if (maskS == 0 || maskL == 0) {
      throw ArgumentError(
        'FastCDC masks must be non-zero (got maskS=$maskS, maskL=$maskL)',
      );
    }
    if (gearTable != null && gearTable.length < 256) {
      throw ArgumentError.value(
        gearTable.length,
        'gearTable',
        'must have 256 entries',
      );
    }
    final List<ChunkBoundary> offsets = [];
    final int length = data.length;
    if (length == 0) return offsets;

    final table =
        gearTable ??
        (gearSeed == defaultGearSeed
            ? FastCDC.gearTable
            : buildGearTable(gearSeed));
    int start = 0;
    while (start < length) {
      if (start + minSize >= length) {
        offsets.add((start, length - 1));
        break;
      }
      final int end = math.min(start + maxSize - 1, length - 1);
      final int mid = math.min(start + resolvedAvg - 1, end);
      final int cut = _findCutOffset(
        data,
        table,
        start,
        minSize,
        mid,
        end,
        maskS,
        maskL,
        shift,
      );
      offsets.add((start, cut));
      start = cut + 1;
    }

    return offsets;
  }

  static List<ChunkInfo> _hashBoundariesSync(
    Uint8List data,
    List<ChunkBoundary> boundaries, {
    int baseOffset = 0,
  }) {
    final chunks = <ChunkInfo>[];
    for (final (start, stop) in boundaries) {
      final chunkView = Uint8List.sublistView(
        data,
        start - baseOffset,
        stop - baseOffset + 1,
      );
      chunks.add(
        ChunkInfo(digest: xxh3_128(chunkView), size: chunkView.length),
      );
    }
    return chunks;
  }

  static Future<List<ChunkInfo>> _hashBoundariesParallel(
    Uint8List bytes,
    List<ChunkBoundary> boundaries, {
    required int cores,
  }) async {
    if (boundaries.isEmpty) return [];
    if (cores <= 1 || boundaries.length < 16) {
      return _hashBoundariesSync(bytes, boundaries);
    }

    final int chunksPerWorker = (boundaries.length / cores).ceil();
    final List<Future<List<ChunkInfo>>> futures = [];

    for (int c = 0; c < cores; c++) {
      final int workerStartIdx = c * chunksPerWorker;
      if (workerStartIdx >= boundaries.length) break;

      final int workerEndIdx = math.min(
        workerStartIdx + chunksPerWorker,
        boundaries.length,
      );
      final workerBoundaries = boundaries.sublist(workerStartIdx, workerEndIdx);
      final int sliceStart = workerBoundaries.first.$1;
      final int sliceEnd = workerBoundaries.last.$2 + 1;
      final transferable = TransferableTypedData.fromList([
        Uint8List.sublistView(bytes, sliceStart, sliceEnd),
      ]);
      futures.add(
        Isolate.run(
          () => _hashWorker(transferable, workerBoundaries, sliceStart),
        ),
      );
    }

    final List<List<ChunkInfo>> results = await Future.wait(futures);
    return results.expand((x) => x).toList();
  }

  /// Chunks an in-memory byte buffer and computes XXH3 hashes for each chunk.
  static List<ChunkInfo> chunkBytes(
    Uint8List data, {
    int minSize = defaultMinSize,
    int? avgSize,
    int maxSize = defaultMaxSize,
    int maskS = defaultMaskS,
    int maskL = defaultMaskL,
    int gearSeed = defaultGearSeed,
    int shift = defaultShift,
    Uint64List? gearTable,
  }) {
    final boundaries = computeBoundaries(
      data,
      minSize: minSize,
      avgSize: avgSize,
      maxSize: maxSize,
      maskS: maskS,
      maskL: maskL,
      gearSeed: gearSeed,
      shift: shift,
      gearTable: gearTable,
    );
    if (boundaries.isEmpty) return [];
    return _hashBoundariesSync(data, boundaries);
  }

  /// Parallel chunking of a file from disk across worker isolates.
  static Future<List<ChunkInfo>> chunkFileParallel(
    String filePath, {
    int cores = 4,
    int minSize = defaultMinSize,
    int? avgSize,
    int maxSize = defaultMaxSize,
    int maskS = defaultMaskS,
    int maskL = defaultMaskL,
    int gearSeed = defaultGearSeed,
    int shift = defaultShift,
    Uint64List? gearTable,
  }) async {
    final file = File(filePath);
    if (!file.existsSync()) return [];
    final bytes = file.readAsBytesSync();
    if (bytes.isEmpty) return [];

    final boundaries = computeBoundaries(
      bytes,
      minSize: minSize,
      avgSize: avgSize,
      maxSize: maxSize,
      maskS: maskS,
      maskL: maskL,
      gearSeed: gearSeed,
      shift: shift,
      gearTable: gearTable,
    );
    return _hashBoundariesParallel(bytes, boundaries, cores: cores);
  }

  /// Computes chunk boundaries using the FastCDC 4KB average profile.
  static List<ChunkBoundary> computeBoundaries4k(Uint8List data) {
    return computeBoundaries(
      data,
      minSize: fastCdc4kMinSize,
      avgSize: fastCdc4kAvgSize,
      maxSize: fastCdc4kMaxSize,
      maskS: fastCdc4kMaskS,
      maskL: fastCdc4kMaskL,
    );
  }

  /// Chunks an in-memory byte buffer using the FastCDC 4KB average profile.
  static List<ChunkInfo> chunkBytes4k(Uint8List data) {
    return chunkBytes(
      data,
      minSize: fastCdc4kMinSize,
      avgSize: fastCdc4kAvgSize,
      maxSize: fastCdc4kMaxSize,
      maskS: fastCdc4kMaskS,
      maskL: fastCdc4kMaskL,
    );
  }

  /// Parallel chunking of a file using FastCDC 4KB average profile across worker isolates.
  static Future<List<ChunkInfo>> chunkFileParallel4k(
    String filePath, {
    int cores = 4,
  }) {
    return chunkFileParallel(
      filePath,
      cores: cores,
      minSize: fastCdc4kMinSize,
      avgSize: fastCdc4kAvgSize,
      maxSize: fastCdc4kMaxSize,
      maskS: fastCdc4kMaskS,
      maskL: fastCdc4kMaskL,
    );
  }

  /// Computes chunk boundaries using the FastCDC 64KB average profile.
  static List<ChunkBoundary> computeBoundaries64k(Uint8List data) {
    return computeBoundaries(
      data,
      minSize: fastCdc64kMinSize,
      avgSize: fastCdc64kAvgSize,
      maxSize: fastCdc64kMaxSize,
      maskS: fastCdc64kMaskS,
      maskL: fastCdc64kMaskL,
    );
  }

  /// Chunks an in-memory byte buffer using the FastCDC 64KB average profile.
  static List<ChunkInfo> chunkBytes64k(Uint8List data) {
    return chunkBytes(
      data,
      minSize: fastCdc64kMinSize,
      avgSize: fastCdc64kAvgSize,
      maxSize: fastCdc64kMaxSize,
      maskS: fastCdc64kMaskS,
      maskL: fastCdc64kMaskL,
    );
  }

  /// Parallel chunking of a file using FastCDC 64KB average profile across worker isolates.
  static Future<List<ChunkInfo>> chunkFileParallel64k(
    String filePath, {
    int cores = 4,
  }) {
    return chunkFileParallel(
      filePath,
      cores: cores,
      minSize: fastCdc64kMinSize,
      avgSize: fastCdc64kAvgSize,
      maxSize: fastCdc64kMaxSize,
      maskS: fastCdc64kMaskS,
      maskL: fastCdc64kMaskL,
    );
  }

  /// Computes chunk boundaries for exact MSF (Microsoft PDB) physical page slicing (4096-byte blocks).
  /// If the input buffer contains a valid MSF 7.0 superblock, the block size is read directly
  /// from the header (defaulting to [pageSize] = 4096 if unspecified or invalid).
  @pragma('vm:prefer-inline')
  static List<ChunkBoundary> computeMsfPageBoundaries(
    Uint8List data, {
    int pageSize = msfPageSize4k,
  }) {
    final List<ChunkBoundary> offsets = [];
    final int length = data.length;
    if (length == 0) return offsets;

    int effectivePageSize = pageSize > 0 ? pageSize : msfPageSize4k;
    if (length >= 56 && hasMsf70Magic(data)) {
      final bd = ByteData.sublistView(data);
      final blockSize = bd.getUint32(32, Endian.little);
      if (blockSize >= 512 &&
          (blockSize & (blockSize - 1)) == 0 &&
          blockSize <= 65536) {
        effectivePageSize = blockSize;
      }
    }

    int start = 0;
    while (start < length) {
      final int end = math.min(start + effectivePageSize - 1, length - 1);
      offsets.add((start, end));
      start = end + 1;
    }
    return offsets;
  }

  /// Chunks an in-memory byte buffer using exact MSF physical page slicing and computes XXH3-128 hashes.
  static List<ChunkInfo> chunkMsfPages(
    Uint8List data, {
    int pageSize = msfPageSize4k,
  }) {
    if (data.isEmpty) return [];
    final boundaries = computeMsfPageBoundaries(data, pageSize: pageSize);
    return _hashBoundariesSync(data, boundaries);
  }

  /// Parallel chunking of a file using exact MSF physical page slicing across worker isolates.
  static Future<List<ChunkInfo>> chunkFileParallelMsf(
    String filePath, {
    int cores = 4,
    int pageSize = msfPageSize4k,
  }) async {
    final file = File(filePath);
    if (!file.existsSync()) return [];
    final bytes = file.readAsBytesSync();
    if (bytes.isEmpty) return [];

    final boundaries = computeMsfPageBoundaries(bytes, pageSize: pageSize);
    return _hashBoundariesParallel(bytes, boundaries, cores: cores);
  }

  static List<ChunkInfo> _hashWorker(
    TransferableTypedData transferable,
    List<ChunkBoundary> boundaries,
    int baseOffset,
  ) {
    final data = transferable.materialize().asUint8List();
    return _hashBoundariesSync(data, boundaries, baseOffset: baseOffset);
  }
}
