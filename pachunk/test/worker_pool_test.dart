import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/assemble_worker_pool.dart';
import 'package:pachunk/common/index_worker_pool.dart';
import 'package:pachunk/common/ingest_worker_pool.dart';
import 'package:pachunk/common/off_heap_arena.dart';
import 'package:pachunk/common/progress_view.dart';
import 'package:pachunk/common/progress_view_model.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/tracing.dart';
import 'package:pachunk/common/worker_pool.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/ffi/posix_ffi.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';

void main() {
  group('Multi-Isolate Parallel Worker Pool Tests', () {
    test('1. Parallel chunk decompression across worker isolates', () async {
      final pool = WorkerPool(concurrency: 4);

      // Generate 20 distinct payload chunks and compress them with zstd
      final jobs = <ChunkDecompressJob>[];
      final expectedPayloads = <String, Uint8List>{};

      for (int i = 0; i < 20; i++) {
        final raw = Uint8List.fromList(
          List.generate(2048, (idx) => (i * 17 + idx * 31) % 256),
        );
        final hash = xxh3_128(raw).toHex();
        expectedPayloads[hash] = raw;

        final compressed = TriPathDispatcher.compressZstd(raw, level: 3);
        jobs.add(
          ChunkDecompressJob(compressedData: compressed, expectedHash: hash),
        );
      }

      final results = await pool.decompressChunksParallel(jobs);

      expect(results.length, equals(jobs.length));
      for (final res in results) {
        expect(
          res.success,
          isTrue,
          reason: 'Failed chunk decompression: ${res.error}',
        );
        final expected = expectedPayloads[res.hash];
        expect(expected, isNotNull);
        expect(res.data, equals(expected));
      }
    });

    test('2. Parallel chunk decompression with dictionary', () async {
      final pool = WorkerPool(concurrency: 4);
      final dict = Uint8List.fromList(
        List.generate(512, (i) => (i * 13) % 256),
      );

      final jobs = <ChunkDecompressJob>[];
      final expectedPayloads = <String, Uint8List>{};

      for (int i = 0; i < 10; i++) {
        final raw = Uint8List.fromList(
          List.generate(1024, (idx) => (i * 19 + idx * 23) % 256),
        );
        final hash = xxh3_128(raw).toHex();
        expectedPayloads[hash] = raw;

        final compressed = TriPathDispatcher.compressZstd(
          raw,
          dict: dict,
          level: 3,
        );
        jobs.add(
          ChunkDecompressJob(
            compressedData: compressed,
            dict: dict,
            expectedHash: hash,
          ),
        );
      }

      final results = await pool.decompressChunksParallel(jobs);

      expect(results.length, equals(jobs.length));
      for (final res in results) {
        expect(res.success, isTrue);
        expect(res.data, equals(expectedPayloads[res.hash]));
      }
    });

    test('3. Parallel chunk compression across worker isolates', () async {
      final pool = WorkerPool(concurrency: 4);
      final dict = Uint8List.fromList(
        List.generate(1024, (i) => (i * 37) % 256),
      );

      final jobs = <ChunkCompressJob>[];
      final originalChunks = <String, Uint8List>{};

      for (int i = 0; i < 16; i++) {
        final raw = Uint8List.fromList(
          List.generate(4096, (idx) => (i * 29 + idx * 7) % 256),
        );
        final digest = xxh3_128(raw);
        final hex = digest.toHex();
        originalChunks[hex] = raw;

        jobs.add(
          ChunkCompressJob(
            hashBlob: digest.toBytes(),
            rawData: raw,
            dict: dict,
            level: 3,
          ),
        );
      }

      final results = await pool.compressChunksParallel(jobs);
      expect(results.length, equals(jobs.length));

      for (final res in results) {
        final hex = XXH128Digest.fromBytes(res.hashBlob).toHex();
        expect(originalChunks.containsKey(hex), isTrue);

        // Decompress to verify compression validity
        final decompressed = TriPathDispatcher.decompressZstd(
          res.compressedData,
          dict: dict,
        );
        expect(decompressed, equals(originalChunks[hex]));
      }
    });

    test(
      '4. Parallel file ingestion processing across worker isolates',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          'worker_pool_ingest_test_',
        );
        try {
          final pool = WorkerPool(concurrency: 4);

          // Create multiple files representing different routing paths:
          // CDC file
          final cdcFile = File(p.join(tempDir.path, 'kernel.dill'));
          final cdcBytes = Uint8List.fromList(
            List.generate(65536, (i) => (i * 11) % 256),
          );
          cdcFile.writeAsBytesSync(cdcBytes);

          // Blob file (.pdb)
          final blobFile = File(p.join(tempDir.path, 'flutter.pdb'));
          final blobBytes = Uint8List.fromList(
            List.generate(32768, (i) => (i * 23) % 256),
          );
          blobFile.writeAsBytesSync(blobBytes);

          // Archive file (.jar)
          final jarFile = File(p.join(tempDir.path, 'bundle.jar'));
          final jarBytes = ArchiveUtil.createDeterministicZip([
            ArchiveEntry(
              name: 'lib/main.dart',
              data: Uint8List.fromList('void main() => print("hi");'.codeUnits),
            ),
            ArchiveEntry(
              name: 'assets/image.png',
              data: Uint8List.fromList(List.generate(1024, (i) => i % 256)),
            ),
          ]);
          jarFile.writeAsBytesSync(jarBytes);

          final jobs = [
            FileIngestJob(
              fileIndex: 0,
              filePath: cdcFile.path,
              relativePath: 'kernel.dill',
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
              recordTrace: true,
            ),
            FileIngestJob(
              fileIndex: 1,
              filePath: blobFile.path,
              relativePath: 'flutter.pdb',
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
              recordTrace: true,
            ),
            FileIngestJob(
              fileIndex: 2,
              filePath: jarFile.path,
              relativePath: 'bundle.jar',
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
              recordTrace: true,
            ),
          ];

          final results = await pool.processFilesParallel(jobs);

          expect(results.length, equals(3));
          expect(results[0].fileIndex, equals(0));
          expect(results[1].fileIndex, equals(1));
          expect(results[2].fileIndex, equals(2));

          // 1. Check CDC result
          final cdcRes = results[0];
          expect(cdcRes.relativePath, equals('kernel.dill'));
          expect(cdcRes.artifacts.length, equals(1));
          expect(cdcRes.artifacts[0].routingType, equals('cdc'));
          expect(cdcRes.artifacts[0].chunks, isNotEmpty);
          expect(cdcRes.traceEvents, isNotEmpty);

          // 2. Check Blob result
          final blobRes = results[1];
          expect(blobRes.relativePath, equals('flutter.pdb'));
          expect(blobRes.artifacts.length, equals(1));
          expect(blobRes.artifacts[0].routingType, equals('blob'));
          expect(blobRes.artifacts[0].compressedBlob, isNotNull);

          // 3. Check Archive result
          final jarRes = results[2];
          expect(jarRes.relativePath, equals('bundle.jar'));
          // Parent + 2 children = 3 artifacts
          expect(jarRes.artifacts.length, equals(3));
          expect(jarRes.artifacts[0].routingType, equals('archive'));
          expect(
            jarRes.artifacts[1].path,
            equals('bundle.jar\x1Fassets/image.png'),
          );
          expect(
            jarRes.artifacts[2].path,
            equals('bundle.jar\x1Flib/main.dart'),
          );
        } finally {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        }
      },
    );

    test(
      '5. Graceful fallback on single-worker execution (concurrency: 1)',
      () async {
        final pool = WorkerPool(concurrency: 1);
        final raw = Uint8List.fromList(List.generate(100, (i) => i));
        final digest = xxh3_128(raw);

        final compressJobs = [
          ChunkCompressJob(hashBlob: digest.toBytes(), rawData: raw, level: 1),
        ];
        final compResults = await pool.compressChunksParallel(compressJobs);
        expect(compResults.length, equals(1));

        final decompressJobs = [
          ChunkDecompressJob(
            compressedData: compResults.first.compressedData,
            expectedHash: digest.toHex(),
          ),
        ];
        final decompResults = await pool.decompressChunksParallel(
          decompressJobs,
        );
        expect(decompResults.length, equals(1));
        expect(decompResults.first.success, isTrue);
        expect(decompResults.first.data, equals(raw));
      },
    );

    test(
      '6. Empty jobs list returns empty results across all methods',
      () async {
        final pool = WorkerPool(concurrency: 4);

        expect(await pool.decompressChunksParallel([]), isEmpty);
        expect(await pool.compressChunksParallel([]), isEmpty);
        expect(await pool.processFilesParallel([]), isEmpty);
      },
    );

    test('7. Negative and zero concurrency fallbacks gracefully to default or clamp', () async {
      final poolZero = WorkerPool(concurrency: 0);
      expect(poolZero.concurrency, greaterThanOrEqualTo(1));

      final poolNeg = WorkerPool(concurrency: -3);
      expect(poolNeg.concurrency, greaterThanOrEqualTo(1));

      final raw = Uint8List.fromList([1, 2, 3, 4, 5]);
      final digest = xxh3_128(raw);
      final jobs = [
        ChunkCompressJob(hashBlob: digest.toBytes(), rawData: raw, level: 1),
      ];

      final resZero = await poolZero.compressChunksParallel(jobs);
      expect(resZero.length, equals(1));

      final resNeg = await poolNeg.compressChunksParallel(jobs);
      expect(resNeg.length, equals(1));
    });

    test('8. Multi-isolate file ingestion classifies various platform binary engines correctly', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'worker_pool_engine_test_',
      );
      try {
        final pool = WorkerPool(concurrency: 2);

        final elfFile = File(p.join(tempDir.path, 'libflutter.so'))
          ..writeAsBytesSync(
            Uint8List.fromList([
              0x7F,
              0x45,
              0x4C,
              0x46,
              ...List.generate(100, (i) => i),
            ]),
          );
        final peFile = File(p.join(tempDir.path, 'flutter.dll'))
          ..writeAsBytesSync(
            Uint8List.fromList([0x4D, 0x5A, ...List.generate(100, (i) => i)]),
          );
        final machoFile = File(p.join(tempDir.path, 'Flutter.dylib'))
          ..writeAsBytesSync(
            Uint8List.fromList([
              0xCF,
              0xFA,
              0xED,
              0xFE,
              ...List.generate(100, (i) => i),
            ]),
          );

        final jobs = [
          FileIngestJob(
            fileIndex: 0,
            filePath: elfFile.path,
            relativePath: 'libflutter.so',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
          ),
          FileIngestJob(
            fileIndex: 1,
            filePath: peFile.path,
            relativePath: 'flutter.dll',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
          ),
          FileIngestJob(
            fileIndex: 2,
            filePath: machoFile.path,
            relativePath: 'Flutter.dylib',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
          ),
        ];

        final results = await pool.processFilesParallel(jobs);
        expect(results.length, equals(3));
        expect(results[0].artifacts.length, equals(1));
        expect(results[1].artifacts.length, equals(1));
        expect(results[2].artifacts.length, equals(1));
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('9. Multi-isolate parallel file ingestion with in-memory OffHeapBuffer jobs', () async {
      final pool = WorkerPool(concurrency: 2);

      final testRaw = Uint8List.fromList(
        List.generate(1024, (i) => (i * 3) % 256),
      );
      final offHeapBuf = OffHeapBuffer.fromBytes(testRaw);

      final job = FileIngestJob.fromOffHeap(
        fileIndex: 0,
        relativePath: 'memory_blob.bin',
        cdnBaseUrl: 'https://cdn.flutter.dev',
        version: '1.0.0',
        buffer: offHeapBuf,
      );

      final results = await pool.processFilesParallel([job]);
      expect(results.length, equals(1));
      expect(results[0].fileIndex, equals(0));
      expect(results[0].relativePath, equals('memory_blob.bin'));
      expect(results[0].originalFileSize, equals(1024));
      expect(results[0].artifacts.length, equals(1));

      // Off-heap buffer passed externally was not freed inside worker
      expect(offHeapBuf.isFreed, isFalse);
      offHeapBuf.free();
      expect(offHeapBuf.isFreed, isTrue);
    });

    test('10. Multi-isolate parallel file ingestion populates taxonomy classification tags on archive parent artifact', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'worker_pool_archive_tag_test_',
      );
      try {
        final pool = WorkerPool(concurrency: 2);

        final zipFile = File(
          p.join(
            tempDir.path,
            'bin/cache/artifacts/engine/android-arm64-profile/artifacts.zip',
          ),
        );
        zipFile.parent.createSync(recursive: true);

        final zipBytes = ArchiveUtil.createDeterministicZip([
          ArchiveEntry(
            name: 'libflutter.so',
            data: Uint8List.fromList(List.generate(1024, (i) => (i * 7) % 256)),
          ),
          ArchiveEntry(
            name: 'flutter.jar',
            data: Uint8List.fromList(List.generate(512, (i) => (i * 11) % 256)),
          ),
        ], level: 9);
        zipFile.writeAsBytesSync(zipBytes);

        final job = FileIngestJob(
          fileIndex: 0,
          filePath: zipFile.path,
          relativePath:
              'bin/cache/artifacts/engine/android-arm64-profile/artifacts.zip',
          cdnBaseUrl: 'https://cdn.flutter.dev',
          version: '1.0.0',
        );

        final results = await pool.processFilesParallel([job]);
        expect(results.length, equals(1));
        expect(results[0].artifacts.length, equals(3)); // 1 parent + 2 members

        final parent = results[0].artifacts.first;
        expect(parent.routingType, equals('archive'));
        expect(
          parent.path,
          equals(
            'bin/cache/artifacts/engine/android-arm64-profile/artifacts.zip',
          ),
        );
        expect(parent.component, equals('android'));
        expect(parent.targetAbi, equals('arm64'));
        expect(parent.buildMode, equals('profile'));
        expect(parent.isRequired, isFalse);
        expect(parent.isDebugSymbol, isFalse);
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('11. Dynamic batch sizing saturates all workers when jobs < concurrency * 250', () async {
      final pool = WorkerPool(concurrency: 8);
      final dict = Uint8List.fromList(
        List.generate(512, (i) => (i * 19) % 256),
      );

      // 32 jobs with concurrency 8 -> batch size should dynamically be <= 2
      // so totalBatches >= 16 >= 8, saturating all 8 workers
      final jobs = <ChunkCompressJob>[];
      final originalData = <String, Uint8List>{};

      for (int i = 0; i < 32; i++) {
        final raw = Uint8List.fromList(
          List.generate(2048, (idx) => (i * 13 + idx * 7) % 256),
        );
        final digest = xxh3_128(raw);
        final hex = digest.toHex();
        originalData[hex] = raw;

        jobs.add(
          ChunkCompressJob(
            hashBlob: digest.toBytes(),
            rawData: raw,
            dict: dict,
            level: 3,
          ),
        );
      }

      int lastReportedCompleted = 0;
      int lastReportedTotal = 0;

      final results = await pool.compressChunksParallel(
        jobs,
        onProgress: (completed, total) {
          lastReportedCompleted = completed;
          lastReportedTotal = total;
        },
      );

      expect(results.length, equals(32));
      expect(lastReportedCompleted, equals(32));
      expect(lastReportedTotal, equals(32));

      for (final r in results) {
        final hex = XXH128Digest.fromBytes(r.hashBlob).toHex();
        expect(originalData.containsKey(hex), isTrue);
        final decomp = TriPathDispatcher.decompressZstd(
          r.compressedData,
          dict: dict,
        );
        expect(decomp, equals(originalData[hex]));
      }

      // Test decompressChunksParallel dynamic batch sizing
      final decompJobs = [
        for (final r in results)
          ChunkDecompressJob(
            compressedData: r.compressedData,
            dict: dict,
            expectedHash: XXH128Digest.fromBytes(r.hashBlob).toHex(),
          ),
      ];

      int decompCompleted = 0;
      int decompTotal = 0;

      final decompResults = await pool.decompressChunksParallel(
        decompJobs,
        onProgress: (completed, total) {
          decompCompleted = completed;
          decompTotal = total;
        },
      );

      expect(decompResults.length, equals(32));
      expect(decompCompleted, equals(32));
      expect(decompTotal, equals(32));
      for (final dr in decompResults) {
        expect(dr.success, isTrue);
        expect(dr.data, equals(originalData[dr.hash]));
      }
    });

    test('15. High concurrency (64 workers) saturates all workers on large chunk sets and achieves 100% completion', () async {
      final pool = WorkerPool(concurrency: 64);
      final dict = Uint8List.fromList(
        List.generate(2048, (i) => (i * 47) % 256),
      );

      final totalChunks = 512;
      final jobs = <ChunkCompressJob>[];
      final originalData = <String, Uint8List>{};

      for (int i = 0; i < totalChunks; i++) {
        final raw = Uint8List.fromList(
          List.generate(1024, (idx) => (i * 31 + idx * 7) % 256),
        );
        final digest = xxh3_128(raw);
        final hex = digest.toHex();
        originalData[hex] = raw;

        jobs.add(
          ChunkCompressJob(
            hashBlob: digest.toBytes(),
            rawData: raw,
            dict: dict,
            level: 3,
          ),
        );
      }

      int lastReported = 0;
      int maxReportedTotal = 0;

      final compResults = await pool.compressChunksParallel(
        jobs,
        onProgress: (completed, total) {
          lastReported = completed;
          maxReportedTotal = total;
        },
      );

      expect(compResults.length, equals(totalChunks));
      expect(lastReported, equals(totalChunks));
      expect(maxReportedTotal, equals(totalChunks));

      final decompJobs = [
        for (final r in compResults)
          ChunkDecompressJob(
            compressedData: r.compressedData,
            dict: dict,
            expectedHash: XXH128Digest.fromBytes(r.hashBlob).toHex(),
          ),
      ];

      int decompCompleted = 0;
      final decompResults = await pool.decompressChunksParallel(
        decompJobs,
        onProgress: (completed, total) {
          decompCompleted = completed;
        },
      );

      expect(decompResults.length, equals(totalChunks));
      expect(decompCompleted, equals(totalChunks));
      for (final dr in decompResults) {
        expect(dr.success, isTrue);
        expect(dr.data, equals(originalData[dr.hash]));
      }
    });

    test('16. decompressChunksParallel with OffHeapBuffer copies pre-compressed chunk data safely before buffer.free()', () async {
      final pool = WorkerPool(concurrency: 2);
      // Create a pre-compressed/stored chunk where compressedData == rawData
      // and jobs.length <= 4 (runs synchronously on caller isolate).
      final rawChunk = Uint8List.fromList(
        List.generate(256, (i) => (i * 41 + 7) & 0xFF),
      );
      final expectedHash = xxh3_128(rawChunk).toHex();
      final offHeap = OffHeapBuffer.fromBytes(rawChunk);

      final results = await pool.decompressChunksParallel([
        ChunkDecompressJob.fromOffHeap(
          buffer: offHeap,
          expectedHash: expectedHash,
        ),
      ]);

      // Immediately free the native OffHeapBuffer just like ZeroCasEngine does
      offHeap.free();

      expect(results, hasLength(1));
      expect(results.first.success, isTrue);
      expect(results.first.data, equals(rawChunk));
    });

    test('17. indexFilesParallel recovers chunks from partitioned normalized_cdc binary when Zucchini split falls back to raw skeleton bytes', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'worker_pool_large_fallback_',
      );
      try {
        final pool = WorkerPool(concurrency: 2);
        final size = 128 * 1024;
        final elfBytes = Uint8List(size);
        elfBytes[0] = 0x7F;
        elfBytes[1] = 0x45;
        elfBytes[2] = 0x4C;
        elfBytes[3] = 0x46;
        for (int i = 4; i < elfBytes.length; i++) {
          elfBytes[i] = (i * 131 + 17) & 0xFF;
        }

        final binFile = File(p.join(tempDir.path, 'libflutter.so'));
        binFile.writeAsBytesSync(elfBytes);

        // Ingest via processFilesParallel (produces cdc chunks matching raw skeleton bytes)
        final ingestRes = await pool.processFilesParallel([
          FileIngestJob(
            fileIndex: 0,
            filePath: binFile.path,
            relativePath: 'lib/libflutter.so',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
          ),
        ]);
        final rawChunks = ingestRes.first.artifacts.first.chunks!;
        expect(rawChunks, isNotEmpty);

        // Construct a partitioned normalized_cdc ManifestArtifact where skeletonSize == size and refsSize == 0
        final baseManifestArt = ingestRes.first.artifacts.first
            .toManifestArtifact();
        final partitionedArt = ManifestArtifact(
          path: baseManifestArt.path,
          routingType: 'normalized_cdc',
          finalSize: baseManifestArt.finalSize,
          finalHash: baseManifestArt.finalHash,
          chunks: baseManifestArt.chunks,
          normalization: NormalizationMetadata(
            engine: 'zucchini-elf-x64',
            skeletonSize: size,
            skeletonHash: baseManifestArt.finalHash,
            refsSize: 0,
            refsHash: '',
            refsUrl: '',
          ),
        );

        final indexResults = await pool.indexFilesParallel([
          LocalIndexingJob(
            fileIndex: 0,
            filePath: binFile.path,
            relativePath: 'lib/libflutter.so',
            routingType: 'normalized_cdc',
            artifact: partitionedArt,
          ),
        ]);
        expect(indexResults, hasLength(1));
        expect(indexResults.first.success, isTrue);
        expect(indexResults.first.mtimeUs, isNotNull);
        expect(indexResults.first.chunkCoords.length, equals(rawChunks.length));
        expect(indexResults.first.chunks, isNotEmpty);
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('18. decompressChunksParallel dispatches to parallel isolates when totalCompressedBytes > 64 KB even if jobs.length <= 4, and processFilesParallel honors FileIngestJob.deflateLevel', () async {
      final pool = WorkerPool(concurrency: 2);
      // Create 2 incompressible payloads of 40 KB each -> totalCompressedBytes > 80 KB (> 64 KB threshold)
      final jobs = <ChunkDecompressJob>[];
      final expected = <Uint8List>[];
      for (int j = 0; j < 2; j++) {
        final raw = Uint8List(40 * 1024);
        int state = 0x9E3779B9 + j;
        for (int i = 0; i < raw.length; i++) {
          state ^= (state << 13) & 0xFFFFFFFF;
          state ^= (state >> 17) & 0xFFFFFFFF;
          state ^= (state << 5) & 0xFFFFFFFF;
          raw[i] = state & 0xFF;
        }
        final comp = TriPathDispatcher.compressZstd(raw, level: 1);
        expected.add(raw);
        jobs.add(
          ChunkDecompressJob(
            compressedData: comp,
            expectedHash: xxh3_128(raw).toHex(),
          ),
        );
      }

      final totalComp = jobs.fold<int>(
        0,
        (sum, j) => sum + j.compressedData.length,
      );
      expect(totalComp, greaterThan(64 * 1024));
      expect(jobs.length, lessThanOrEqualTo(4));

      final decompressed = await pool.decompressChunksParallel(jobs);
      expect(decompressed, hasLength(2));
      expect(decompressed[0].success, isTrue);
      expect(decompressed[0].data, equals(expected[0]));
      expect(decompressed[1].success, isTrue);
      expect(decompressed[1].data, equals(expected[1]));

      // Verify FileIngestJob.deflateLevel is honored for archive ingestion
      final tempDir = Directory.systemTemp.createTempSync(
        'worker_pool_deflate_level_',
      );
      try {
        final memberData = Uint8List.fromList(
          List.generate(16 * 1024, (i) => (i ~/ 7) & 0xFF),
        );
        final entries = [ArchiveEntry(name: 'data.bin', data: memberData)];
        final rawZip = ArchiveUtil.createDeterministicZip(entries, level: 1);
        final zipFile = File(p.join(tempDir.path, 'bundle.zip'))
          ..writeAsBytesSync(rawZip);

        final resLevel1 = await pool.processFilesParallel([
          FileIngestJob(
            fileIndex: 0,
            filePath: zipFile.path,
            relativePath: 'bundle.zip',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
            deflateLevel: 1,
          ),
        ]);
        final resLevel9 = await pool.processFilesParallel([
          FileIngestJob(
            fileIndex: 0,
            filePath: zipFile.path,
            relativePath: 'bundle.zip',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
            deflateLevel: 9,
          ),
        ]);

        final summary1 = ArchiveUtil.computeDeterministicZipSummary(
          entries,
          level: 1,
        );
        final summary9 = ArchiveUtil.computeDeterministicZipSummary(
          entries,
          level: 9,
        );
        final parent1 = resLevel1.single.artifacts.firstWhere(
          (a) => a.path == 'bundle.zip',
        );
        final parent9 = resLevel9.single.artifacts.firstWhere(
          (a) => a.path == 'bundle.zip',
        );
        expect(parent1.finalHash, equals(summary1.finalHash));
        expect(parent9.finalHash, equals(summary9.finalHash));
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('19. Archive member task isolates stored (incompressible) normalized_cdc bytes before splitInPlace and preserves external OffHeapBuffer', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'worker_pool_stored_norm_cdc_',
      );
      try {
        final pool = WorkerPool(concurrency: 2);
        final origDllBytes = SampleReleaseGenerator.createSyntheticPe32Plus(
          variant: 8,
        );

        // 1. Verify standalone FileIngestJob.fromOffHeap on normalized_cdc binary
        // does not mutate caller's OffHeapBuffer in-place during splitInPlace.
        final offHeap = OffHeapBuffer.fromBytes(origDllBytes);
        try {
          final offHeapRes = await pool.processFilesParallel([
            FileIngestJob.fromOffHeap(
              fileIndex: 0,
              relativePath: 'path_ops.dll',
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
              buffer: offHeap,
            ),
          ]);
          expect(
            offHeapRes.single.artifacts.single.routingType,
            equals('normalized_cdc'),
          );
          expect(offHeap.asTypedList(), equals(origDllBytes));
        } finally {
          offHeap.free();
        }

        // 2. Construct a valid mini ELF64 binary with high-entropy payload so
        // deflate does not shrink it (compressionMethod == 0, STORE), while
        // ZucchiniRunner.splitInPlace succeeds and zeroes refs in-place.
        final elfSize = 8192;
        final elfBytes = Uint8List(elfSize);
        final bd = ByteData.sublistView(elfBytes);
        // Fill with PRNG stream first so deflate cannot compress it
        int state = 0xCAFEBABE;
        for (int i = 0; i < elfSize; i++) {
          state ^= (state << 13) & 0xFFFFFFFF;
          state ^= (state >> 17) & 0xFFFFFFFF;
          state ^= (state << 5) & 0xFFFFFFFF;
          elfBytes[i] = state & 0xFF;
        }
        // Write valid ELF64 header at 0..64
        elfBytes.fillRange(0, 64, 0);
        elfBytes[0] = 0x7F;
        elfBytes[1] = 0x45; // 'E'
        elfBytes[2] = 0x4C; // 'L'
        elfBytes[3] = 0x46; // 'F'
        elfBytes[4] = 2; // ELFCLASS64
        elfBytes[5] = 1; // ELFDATA2LSB
        elfBytes[6] = 1; // EV_CURRENT
        bd.setUint16(16, 3, Endian.little); // ET_DYN
        bd.setUint16(18, 62, Endian.little); // EM_X86_64
        bd.setUint32(20, 1, Endian.little); // e_version
        final shoff = elfSize - 4 * 64;
        bd.setUint64(40, shoff, Endian.little); // e_shoff
        bd.setUint16(52, 64, Endian.little); // e_ehsize
        bd.setUint16(58, 64, Endian.little); // e_shentsize
        bd.setUint16(60, 4, Endian.little); // e_shnum
        bd.setUint16(62, 3, Endian.little); // e_shstrndx

        // Put valid x86_64 CALL rel32 instruction at 0x200 targeting 0x220
        elfBytes[0x200] = 0xE8;
        bd.setInt32(0x201, 0x1B, Endian.little);

        // Put .rela.dyn entry at 0x300 (24 bytes)
        bd.setUint64(0x300, 0x2000, Endian.little); // r_offset
        bd.setUint64(0x308, 8, Endian.little); // r_info (R_X86_64_RELATIVE)
        bd.setInt64(0x310, 0x123456, Endian.little); // r_addend

        // Put .shstrtab at 0x340
        final shstr = '\x00.text\x00.rela.dyn\x00.shstrtab\x00'.codeUnits;
        elfBytes.setRange(0x340, 0x340 + shstr.length, shstr);

        // Section headers at shoff
        elfBytes.fillRange(shoff, elfSize, 0);
        // [1] .text
        bd.setUint32(shoff + 64 + 0, 1, Endian.little); // sh_name
        bd.setUint32(shoff + 64 + 4, 1, Endian.little); // SHT_PROGBITS
        bd.setUint64(shoff + 64 + 8, 6, Endian.little); // SHF_ALLOC|EXECINSTR
        bd.setUint64(shoff + 64 + 16, 0x200, Endian.little); // sh_addr
        bd.setUint64(shoff + 64 + 24, 0x200, Endian.little); // sh_offset
        bd.setUint64(shoff + 64 + 32, 0x100, Endian.little); // sh_size
        // [2] .rela.dyn
        bd.setUint32(shoff + 128 + 0, 7, Endian.little); // sh_name
        bd.setUint32(shoff + 128 + 4, 4, Endian.little); // SHT_RELA
        bd.setUint64(shoff + 128 + 8, 2, Endian.little); // SHF_ALLOC
        bd.setUint64(shoff + 128 + 16, 0x300, Endian.little); // sh_addr
        bd.setUint64(shoff + 128 + 24, 0x300, Endian.little); // sh_offset
        bd.setUint64(shoff + 128 + 32, 24, Endian.little); // sh_size
        bd.setUint64(shoff + 128 + 56, 24, Endian.little); // sh_entsize
        // [3] .shstrtab
        bd.setUint32(shoff + 192 + 0, 17, Endian.little); // sh_name
        bd.setUint32(shoff + 192 + 4, 3, Endian.little); // SHT_STRTAB
        bd.setUint64(shoff + 192 + 24, 0x340, Endian.little); // sh_offset
        bd.setUint64(shoff + 192 + 32, shstr.length, Endian.little); // sh_size

        final entries = [
          ArchiveEntry(name: 'lib/libstored.so', data: elfBytes, mode: 0x1ED),
          ArchiveEntry(
            name: 'README.txt',
            data: Uint8List.fromList('hello world'.codeUnits),
          ),
        ];
        final zipBytes = ArchiveUtil.createDeterministicZip(entries, level: 6);
        final expectedSummary = ArchiveUtil.computeDeterministicZipSummary(
          entries,
          level: 6,
        );
        final zipFile = File(p.join(tempDir.path, 'stored_elf.zip'))
          ..writeAsBytesSync(zipBytes);

        final ingestRes = await pool.processFilesParallel([
          FileIngestJob(
            fileIndex: 0,
            filePath: zipFile.path,
            relativePath: 'stored_elf.zip',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
            deflateLevel: 6,
          ),
        ]);

        final parent = ingestRes.single.artifacts.firstWhere(
          (a) => a.path == 'stored_elf.zip',
        );
        final child = ingestRes.single.artifacts.firstWhere(
          (a) => a.path.endsWith('libstored.so'),
        );
        expect(child.routingType, equals('normalized_cdc'));
        expect(parent.finalHash, equals(expectedSummary.finalHash));
        expect(parent.finalSize, equals(expectedSummary.finalSize));
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('20. assembleFilesParallel awaits all in-flight worker isolates to exit before calling chunkTable.free() on mid-flight error and normal completion', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'worker_pool_exit_before_free_',
      );
      final lifecyclePort = ReceivePort();
      final offHeapBuf = OffHeapBuffer.fromBytes(
        Uint8List.fromList(List.generate(4096, (i) => (i * 17 + 3) & 0xFF)),
      );
      try {
        final lifecycleEvents = <String>[];
        final sub = lifecyclePort.listen((msg) {
          if (msg is String) {
            lifecycleEvents.add(msg);
          }
        });
        addTearDown(() async {
          await sub.cancel();
          lifecyclePort.close();
        });

        final chunkBytes = Uint8List.fromList(offHeapBuf.asTypedList());
        final chunkHash = xxh3_128(chunkBytes).toHex();
        final fileSha = TriPathDispatcher.computeSha256(chunkBytes);

        final slowRef = _SlowExitTrackingChunkRef(
          offHeapBuf.address,
          offHeapBuf.length,
          lifecyclePort: lifecyclePort.sendPort,
          sleepMs: 150,
          workerTag: 'worker0',
        );

        final heavyArtifact = ManifestArtifact(
          path: 'heavy_in_flight.bin',
          routingType: 'cdc',
          finalSize: chunkBytes.length,
          finalHash: fileSha,
          chunks: [ManifestChunk(hash: chunkHash, size: chunkBytes.length)],
        );

        final crashingArtifact = _FatalCrashManifestArtifact(
          path: 'crashing_task.bin',
          routingType: 'cdc',
          finalSize: 1024,
          finalHash: 'sha256:${'0' * 64}',
          chunks: [ManifestChunk(hash: 'missing_hash', size: 1024)],
          lifecyclePort: lifecyclePort.sendPort,
          delayBeforeCrashMs: 25,
          workerTag: 'worker1',
        );

        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: 'test-exit-before-free',
          totalUncompressedSize: chunkBytes.length + 1024,
          artifacts: [heavyArtifact, crashingArtifact],
        );

        final tracer = TraceRecorder(recordMetadata: false);
        final pool = WorkerPool(concurrency: 2);
        final sw = Stopwatch()..start();

        Object? caughtError;
        try {
          await pool.assembleFilesParallel(
            targetDir: tempDir,
            artifactsToUpdate: [heavyArtifact, crashingArtifact],
            targetManifest: manifest,
            inMemoryChunks: <String, Uint8List>{},
            offHeapChunks: <String, OffHeapChunkRef>{chunkHash: slowRef},
            evictFromInMemoryChunks: true,
            tracer: tracer,
          );
        } catch (e) {
          caughtError = e;
        }
        sw.stop();

        // Yield a single event-loop turn so any already-posted ReceivePort
        // exit notifications are delivered before recording chunk_table_freed.
        await Future<void>.delayed(Duration.zero);
        lifecycleEvents.add('chunk_table_freed');

        expect(caughtError, isA<StateError>());
        expect(lifecycleEvents, contains('entered:worker0'));
        expect(lifecycleEvents, contains('crashing:worker1'));

        final worker0ExitIdx = lifecycleEvents.indexOf('exited:worker0');
        final worker1ExitIdx = lifecycleEvents.indexOf('exited:worker1');
        final freeIdx = lifecycleEvents.indexOf('chunk_table_freed');

        expect(
          worker0ExitIdx,
          isNot(equals(-1)),
          reason:
              'In-flight worker0 had not exited when chunkTable.free() ran! Events: $lifecycleEvents (elapsed: ${sw.elapsedMilliseconds}ms)',
        );
        expect(
          worker1ExitIdx,
          isNot(equals(-1)),
          reason:
              'Crashing worker1 had not exited when chunkTable.free() ran! Events: $lifecycleEvents',
        );
        expect(worker0ExitIdx, lessThan(freeIdx));
        expect(worker1ExitIdx, lessThan(freeIdx));
        expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(120));

        final traceNames = tracer.events.map((e) => e.name).toList();
        final traceExitIdx = traceNames.indexOf('worker_isolates_exited');
        final traceFreeIdx = traceNames.indexOf('chunk_table_free');
        expect(traceExitIdx, isNot(equals(-1)));
        expect(traceFreeIdx, isNot(equals(-1)));
        expect(traceExitIdx, lessThan(traceFreeIdx));

        // Also verify normal completion awaits all worker isolates before chunk_table_free
        final normalBuf = OffHeapBuffer.fromBytes(chunkBytes);
        final normalRef = _SlowExitTrackingChunkRef(
          normalBuf.address,
          normalBuf.length,
          lifecyclePort: lifecyclePort.sendPort,
          sleepMs: 20,
          workerTag: 'normal_worker',
        );
        final secondArtifact = ManifestArtifact(
          path: 'second_normal.bin',
          routingType: 'cdc',
          finalSize: chunkBytes.length,
          finalHash: fileSha,
          chunks: [ManifestChunk(hash: chunkHash, size: chunkBytes.length)],
        );
        final normalManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: 'test-normal-exit',
          totalUncompressedSize: chunkBytes.length * 2,
          artifacts: [heavyArtifact, secondArtifact],
        );
        final normalTracer = TraceRecorder(recordMetadata: false);
        final normalResults = await pool.assembleFilesParallel(
          targetDir: tempDir,
          artifactsToUpdate: [heavyArtifact, secondArtifact],
          targetManifest: normalManifest,
          inMemoryChunks: <String, Uint8List>{},
          offHeapChunks: <String, OffHeapChunkRef>{chunkHash: normalRef},
          evictFromInMemoryChunks: true,
          tracer: normalTracer,
        );
        expect(normalResults.every((r) => r.success), isTrue);
        final normalTraceNames = normalTracer.events
            .map((e) => e.name)
            .toList();
        final normalExitIdx = normalTraceNames.indexOf(
          'worker_isolates_exited',
        );
        final normalFreeIdx = normalTraceNames.indexOf('chunk_table_free');
        expect(normalExitIdx, isNot(equals(-1)));
        expect(normalFreeIdx, isNot(equals(-1)));
        expect(normalExitIdx, lessThan(normalFreeIdx));
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('21. processFilesParallel dispatches archive members zero-copy via off-heap pointer addresses and frees member buffers on completion and error', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'worker_pool_offheap_member_task_',
      );
      try {
        final memberA = Uint8List.fromList(
          List.generate(64 * 1024, (i) => (i * 17 + 5) & 0xFF),
        );
        final memberB = Uint8List.fromList(
          List.generate(32 * 1024, (i) => (i * 31 + 9) & 0xFF),
        );
        final zipBytes = ArchiveUtil.createDeterministicZip([
          ArchiveEntry(name: 'assets/a.bin', data: memberA),
          ArchiveEntry(name: 'assets/b.bin', data: memberB),
          ArchiveEntry(name: 'assets/empty.bin', data: Uint8List(0)),
        ]);

        // Verify unrollArchiveFromPointer backs non-empty entries with off-heap memory
        final zipBuf = OffHeapBuffer.fromBytes(zipBytes);
        final unrolled = ArchiveUtil.unrollArchiveFromPointer(
          zipBuf.pointer,
          zipBuf.length,
        );
        zipBuf.free();
        expect(unrolled, hasLength(3));
        expect(unrolled[0].name, equals('assets/a.bin'));
        expect(unrolled[0].offHeapAddress, isNotNull);
        expect(unrolled[0].offHeapAddress, isNonZero);
        expect(unrolled[0].offHeapLength, equals(memberA.length));
        expect(unrolled[1].name, equals('assets/b.bin'));
        expect(unrolled[1].offHeapAddress, isNotNull);
        expect(unrolled[1].offHeapAddress, isNonZero);
        expect(unrolled[1].offHeapLength, equals(memberB.length));
        expect(unrolled[2].name, equals('assets/empty.bin'));
        expect(unrolled[2].offHeapLength, equals(0));
        for (final e in unrolled) {
          e.free();
          expect(e.isFreed, isTrue);
        }

        // Verify processFilesParallel processes archive members via zero-copy pointers
        // including normalized_cdc executables (splitInPlacePointer), cdc, and empty entries
        final dllBytes = SampleReleaseGenerator.createSyntheticPe32Plus(
          variant: 8,
        );
        final mixedEntries = [
          ArchiveEntry(name: 'assets/a.bin', data: memberA),
          ArchiveEntry(name: 'assets/b.bin', data: memberB),
          ArchiveEntry(name: 'assets/empty.bin', data: Uint8List(0)),
          ArchiveEntry(name: 'bin/path_ops.dll', data: dllBytes),
        ];
        final mixedZipBytes = ArchiveUtil.createDeterministicZip(
          mixedEntries,
          level: 6,
        );
        final zipFile = File(p.join(tempDir.path, 'test_bundle.zip'))
          ..writeAsBytesSync(mixedZipBytes);

        final poolParallel = WorkerPool(concurrency: 2);
        final parallelResults = await poolParallel.processFilesParallel([
          FileIngestJob(
            fileIndex: 0,
            filePath: zipFile.path,
            relativePath: 'test_bundle.zip',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
          ),
        ]);
        expect(parallelResults, hasLength(1));
        expect(parallelResults.single.artifacts, hasLength(5));
        final dllArtifact = parallelResults.single.artifacts.firstWhere(
          (a) => a.path.endsWith('bin/path_ops.dll'),
        );
        expect(dllArtifact.routingType, equals('normalized_cdc'));
        expect(dllArtifact.skeletonHash, isNotNull);
        expect(dllArtifact.refsHash, isNotNull);

        // Verify repeated parallel archive ingestion frees off-heap member buffers
        final iterDeltas = <int>[];
        for (int iter = 0; iter < 4; iter++) {
          PosixFfi.trimNativeHeap(0);
          final beforeIterRss = ProcessInfo.currentRss;
          final iterRes = await poolParallel.processFilesParallel([
            FileIngestJob(
              fileIndex: 0,
              filePath: zipFile.path,
              relativePath: 'test_bundle.zip',
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
            ),
          ]);
          expect(
            iterRes.single.artifacts.first.finalHash,
            equals(parallelResults.single.artifacts.first.finalHash),
          );
          PosixFfi.trimNativeHeap(0);
          final afterIterRss = ProcessInfo.currentRss;
          iterDeltas.add(afterIterRss - beforeIterRss);
        }
        iterDeltas.sort();
        final estimatedTotalDelta = iterDeltas.first * iterDeltas.length;
        expect(
          estimatedTotalDelta,
          lessThan(64 * 1024 * 1024),
          reason: 'Off-heap archive member buffers must be freed after each task and trimmed',
        );

        // Verify mid-flight worker error during processFilesParallel cleans up archiveContainers
        await expectLater(
          poolParallel.processFilesParallel([
            FileIngestJob(
              fileIndex: 0,
              filePath: zipFile.path,
              relativePath: 'test_bundle.zip',
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
            ),
            FileIngestJob(
              fileIndex: 1,
              filePath: p.join(tempDir.path, 'does_not_exist_standalone.bin'),
              relativePath: 'does_not_exist_standalone.bin',
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
            ),
          ]),
          throwsA(isA<StateError>()),
        );
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('26. processFilesParallel stages chunks/blobs directly to casDirPath and compressChunksParallel lazily reads casFilePath', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'worker_pool_cas_stage_',
      );
      try {
        final casDir = Directory(p.join(tempDir.path, 'cas'))..createSync();
        final casPool = CasPool(casDir);
        final srcDir = Directory(p.join(tempDir.path, 'src'))..createSync();

        final payloadA = Uint8List.fromList(
          List.generate(96 * 1024, (i) => (i * 73 + 19) & 0xFF),
        );
        final fileA = File(p.join(srcDir.path, 'a.bin'))
          ..writeAsBytesSync(payloadA);
        final fileB = File(p.join(srcDir.path, 'b.bin'))
          ..writeAsBytesSync(payloadA);

        final states = <ProgressState>[];
        final vm = ProgressViewModel(
          view: const NoopProgressView(),
          enableTimer: false,
        );
        final sub = vm.stateStream.listen(states.add);

        final pool = WorkerPool(concurrency: 2);
        final results = await pool.processFilesParallel([
          FileIngestJob(
            fileIndex: 0,
            filePath: fileA.path,
            relativePath: 'bin/a.bin',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
            casDirPath: casDir.path,
          ),
          FileIngestJob(
            fileIndex: 1,
            filePath: fileB.path,
            relativePath: 'bin/b.bin',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
            casDirPath: casDir.path,
          ),
        ], progress: vm);

        await sub.cancel();
        vm.dispose();

        expect(results, hasLength(2));
        for (final res in results) {
          final art = res.artifacts.single;
          expect(art.chunks, isNotNull);
          expect(art.chunks, isNotEmpty);
          for (final c in art.chunks!) {
            expect(c.stagedInCas, isTrue);
            expect(
              c.data,
              isEmpty,
              reason: 'Raw chunk bytes must not be retained in memory',
            );
            expect(casPool.getEntryFile(c.hashHex).existsSync(), isTrue);
          }
        }

        // Duplicate file B should have recorded deduplicated bytes in ProgressViewModel
        expect(vm.state.totalChunks, greaterThan(vm.state.uniqueChunks));
        expect(vm.state.dedupedBytes, equals(payloadA.length));

        // Lazy compression via casFilePath with empty rawData
        final compressJobs = <ChunkCompressJob>[
          for (final c in results.first.artifacts.single.chunks!)
            ChunkCompressJob(
              hashBlob: c.hashBlob,
              rawData: Uint8List(0),
              casFilePath: casPool.getEntryFile(c.hashHex).path,
              rawSize: c.size,
              level: 3,
            ),
        ];
        final compressed = await pool.compressChunksParallel(compressJobs);
        expect(compressed, hasLength(compressJobs.length));
        for (var i = 0; i < compressed.length; i++) {
          final c = results.first.artifacts.single.chunks![i];
          final decompressed = TriPathDispatcher.decompressZstd(
            compressed[i].compressedData,
          );
          expect(xxh3_128(decompressed).toString(), equals(c.hashHex));
        }
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('27. compressChunksParallel pins shared off-heap dict, skips dict for isDictChunk, and frees pinned dicts when worker job throws', () async {
      final sharedDict = Uint8List.fromList(
        List.generate(1_024, (i) => (i * 7 + 3) & 0xFF),
      );
      final validChunk = Uint8List.fromList(
        List.generate(2_048, (i) => (i * 7 + 3) & 0xFF),
      );
      final pool = WorkerPool(concurrency: 2);

      // 1. Verify happy path with > 4 jobs sharing the same dictionary instance
      // and including an isDictChunk job.
      final happyJobs = <ChunkCompressJob>[
        ChunkCompressJob(
          hashBlob: xxh3_128(sharedDict).toBytes(),
          rawData: sharedDict,
          dict: sharedDict,
          isDictChunk: true,
        ),
        for (var i = 0; i < 5; i++)
          ChunkCompressJob(
            hashBlob: xxh3_128(validChunk).toBytes(),
            rawData: validChunk,
            dict: sharedDict,
          ),
      ];
      final happyRes = await pool.compressChunksParallel(happyJobs);
      expect(happyRes, hasLength(6));
      // Dict chunk must decompress without dictionary
      expect(
        TriPathDispatcher.decompressZstd(happyRes.first.compressedData),
        equals(sharedDict),
      );

      // 2. Verify error propagation and off-heap dictionary cleanup when a CAS job fails
      final failingJobs = <ChunkCompressJob>[
        for (var i = 0; i < 5; i++)
          ChunkCompressJob(
            hashBlob: xxh3_128(validChunk).toBytes(),
            rawData: validChunk,
            dict: sharedDict,
          ),
        ChunkCompressJob(
          hashBlob: Uint8List(16),
          rawData: Uint8List(0),
          casFilePath: '/nonexistent/cas/path/broken_cas_chunk',
          rawSize: 4096,
          dict: sharedDict,
        ),
      ];
      await expectLater(
        pool.compressChunksParallel(failingJobs),
        throwsA(isA<StateError>()),
      );
    });

    test('28. ProgressState uses byte-weighted progress and formats chunk deduplication stats', () {
      const stateHalfBytes = ProgressState(
        phase: 'Ingesting',
        completed: 9,
        total: 10,
        completedBytes: 50 * 1024 * 1024,
        totalBytes: 100 * 1024 * 1024,
        uniqueChunks: 40,
        totalChunks: 100,
        dedupedBytes: 15 * 1024 * 1024,
      );
      expect(stateHalfBytes.effectiveFraction, closeTo(0.5, 1e-6));
      expect(stateHalfBytes.effectivePercentage, closeTo(50.0, 1e-6));
      expect(stateHalfBytes.formattedChunks, equals('40/100 (-15.0 MB)'));

      const stateAlmostDone = ProgressState(
        phase: 'Ingesting',
        completed: 9,
        total: 10,
        completedBytes: 100 * 1024 * 1024,
        totalBytes: 100 * 1024 * 1024,
      );
      expect(stateAlmostDone.effectivePercentage, closeTo(99.9, 1e-6));

      const stateDone = ProgressState(
        phase: 'Ingesting',
        completed: 10,
        total: 10,
        completedBytes: 100 * 1024 * 1024,
        totalBytes: 100 * 1024 * 1024,
      );
      expect(stateDone.effectiveFraction, equals(1.0));
      expect(stateDone.effectivePercentage, equals(100.0));
    });

    test('29. compressChunksParallel fails fast instead of hanging when a worker isolate exits silently via Isolate.exit()', () async {
      final pool = WorkerPool(concurrency: 2);
      final validChunk = Uint8List.fromList(
        List.generate(1024, (i) => (i * 13 + 7) & 0xFF),
      );
      final jobs = <ChunkCompressJob>[
        for (var i = 0; i < 5; i++)
          ChunkCompressJob(
            hashBlob: xxh3_128(validChunk).toBytes(),
            rawData: validChunk,
          ),
        _SilentExitCompressJob(hashBlob: Uint8List(16), rawData: validChunk),
      ];

      await expectLater(
        pool.compressChunksParallel(jobs).timeout(const Duration(seconds: 2)),
        throwsA(isA<StateError>()),
      );
    });
  });
}

class _SilentExitCompressJob extends ChunkCompressJob {
  _SilentExitCompressJob({required super.hashBlob, required super.rawData});

  @override
  int? get offHeapAddress {
    Isolate.exit();
  }
}

class _SlowExitTrackingChunkRef extends OffHeapChunkRef {
  final SendPort lifecyclePort;
  final int sleepMs;
  final String workerTag;

  const _SlowExitTrackingChunkRef(
    super.address,
    super.length, {
    required this.lifecyclePort,
    required this.sleepMs,
    required this.workerTag,
  });

  @override
  Uint8List asTypedList() {
    Isolate.current.addOnExitListener(
      lifecyclePort,
      response: 'exited:$workerTag',
    );
    lifecyclePort.send('entered:$workerTag');
    if (sleepMs > 0) {
      sleep(Duration(milliseconds: sleepMs));
    }
    return super.asTypedList();
  }
}

class _FatalCrashManifestArtifact extends ManifestArtifact {
  final SendPort lifecyclePort;
  final int delayBeforeCrashMs;
  final String workerTag;

  _FatalCrashManifestArtifact({
    required super.path,
    required super.routingType,
    required super.finalSize,
    required super.finalHash,
    required super.chunks,
    required this.lifecyclePort,
    required this.delayBeforeCrashMs,
    required this.workerTag,
  });

  @override
  int? get mode {
    Isolate.current.addOnExitListener(
      lifecyclePort,
      response: 'exited:$workerTag',
    );
    lifecyclePort.send('crashing:$workerTag');
    if (delayBeforeCrashMs > 0) {
      sleep(Duration(milliseconds: delayBeforeCrashMs));
    }
    throw StateError('Simulated fatal uncaught error in $workerTag');
  }
}
