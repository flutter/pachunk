import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/assemble_worker_pool.dart';
import 'package:pachunk/common/index_worker_pool.dart';
import 'package:pachunk/common/off_heap_arena.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/common/worker_pool.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/ffi/libdeflate_ffi.dart';
import 'package:pachunk/src/ffi/posix_ffi.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';

void main() {
  group('Client RSS Optimization: Step 1 - Precompressed ArchiveEntry without uncompressed data', () {
    test('ArchiveEntry.precompressed works with empty data and explicit precomputedUncompressedSize', () {
      // Create 64 KB of deterministic test payload
      final payload = Uint8List(64 * 1024);
      for (int i = 0; i < payload.length; i++) {
        payload[i] = (i * 31 + 7) & 0xFF;
      }

      final crc = ArchiveUtil.computeCrc32(payload);
      final deflated = LibdeflateFfi.isAvailable
          ? LibdeflateFfi.deflateCompress(payload, level: 9)
          : Uint8List.fromList(
              ZLibEncoder(raw: true, level: 9).convert(payload),
            );
      expect(deflated, isNotNull);

      // Standard entry with full uncompressed data
      final standardEntry = ArchiveEntry(
        name: 'lib/arm64-v8a/libflutter.so',
        data: payload,
      );
      final expectedSummary = ArchiveUtil.computeDeterministicZipSummary([
        standardEntry,
      ]);
      final expectedZipBytes = ArchiveUtil.createDeterministicZip([
        standardEntry,
      ]);

      // Optimized entry with empty data and explicit precomputedUncompressedSize
      final optEntry = ArchiveEntry.precompressed(
        name: 'lib/arm64-v8a/libflutter.so',
        data: Uint8List(0),
        precompressedData: deflated,
        precomputedCrc32: crc,
        compressionMethod: 8,
        precomputedUncompressedSize: payload.length,
      );

      final optSummary = ArchiveUtil.computeDeterministicZipSummary([optEntry]);
      final optZipBytes = ArchiveUtil.createDeterministicZip([optEntry]);

      // Assert exact bit-identity
      expect(optSummary.finalSize, equals(expectedSummary.finalSize));
      expect(optSummary.finalHash, equals(expectedSummary.finalHash));
      expect(optZipBytes, equals(expectedZipBytes));

      // Assert unrolling reconstitutes the exact original uncompressed bytes
      final unrolled = ArchiveUtil.unrollArchive(optZipBytes);
      expect(unrolled, hasLength(1));
      expect(unrolled.single.name, equals('lib/arm64-v8a/libflutter.so'));
      expect(unrolled.single.data, equals(payload));
    });

    test('WorkerPool.assembleFilesParallel reconstructs multi-member archive bit-identically with empty member data', () async {
      final tempRoot = Directory.systemTemp.createTempSync('rss_archive_test_');
      try {
        final targetDir = Directory(p.join(tempRoot.path, 'target'))
          ..createSync();

        final member1 = Uint8List.fromList(
          List.generate(32 * 1024, (i) => (i * 13 + 3) & 0xFF),
        );
        final member2 = Uint8List.fromList(
          List.generate(48 * 1024, (i) => (i * 29 + 11) & 0xFF),
        );
        final h1 = xxh3_128(member1).toString();
        final h2 = xxh3_128(member2).toString();

        final expectedZip = ArchiveUtil.createDeterministicZip([
          ArchiveEntry(name: 'classes.dex', data: member1),
          ArchiveEntry(name: 'lib/arm64-v8a/libflutter.so', data: member2),
        ]);
        final expectedZipSha =
            'sha256:${dart_crypto.sha256.convert(expectedZip)}';

        final child1 = ManifestArtifact(
          path: encodeArchivePath('flutter.jar', 'classes.dex'),
          routingType: 'cdc',
          finalSize: member1.length,
          finalHash: 'sha256:${dart_crypto.sha256.convert(member1)}',
          chunks: [ManifestChunk(hash: h1, size: member1.length)],
        );
        final child2 = ManifestArtifact(
          path: encodeArchivePath('flutter.jar', 'lib/arm64-v8a/libflutter.so'),
          routingType: 'cdc',
          finalSize: member2.length,
          finalHash: 'sha256:${dart_crypto.sha256.convert(member2)}',
          chunks: [ManifestChunk(hash: h2, size: member2.length)],
        );
        final parentJar = ManifestArtifact(
          path: 'flutter.jar',
          routingType: 'archive',
          finalSize: expectedZip.length,
          finalHash: expectedZipSha,
        );

        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: 'test-archive-rss',
          totalUncompressedSize: parentJar.finalSize,
          artifacts: [parentJar, child1, child2],
        );

        final inMemoryChunks = <String, Uint8List>{
          h1: member1,
          cleanHashPrefix(h1): member1,
          h2: member2,
          cleanHashPrefix(h2): member2,
        };

        final pool = WorkerPool(concurrency: 2);
        final results = await pool.assembleFilesParallel(
          targetDir: targetDir,
          artifactsToUpdate: [parentJar],
          targetManifest: manifest,
          inMemoryChunks: inMemoryChunks,
          evictFromInMemoryChunks: true,
        );

        expect(results, hasLength(1));
        expect(results.single.success, isTrue, reason: results.single.error);
        expect(inMemoryChunks, isEmpty);

        final assembledBytes = File(p.join(targetDir.path, 'flutter.jar'))
            .readAsBytesSync();
        expect(assembledBytes, equals(expectedZip));

        final unrolled = ArchiveUtil.unrollArchive(assembledBytes);
        expect(unrolled, hasLength(2));
        expect(unrolled[0].data, equals(member1));
        expect(unrolled[1].data, equals(member2));
      } finally {
        tempRoot.deleteSync(recursive: true);
      }
    });
  });

  group('Client RSS Optimization: Step 2 - OffHeapChunkTable Dart-heap map eviction', () {
    test('OffHeapChunkTable.fromMap evicts non-retained chunks from source map while retaining table refs', () {
      final chunkA = Uint8List.fromList([1, 2, 3, 4]);
      final chunkB = Uint8List.fromList([5, 6, 7, 8]);
      final chunkSentinel = Uint8List.fromList([9, 10, 11, 12]);

      final sourceMap = <String, Uint8List>{
        'hashA': chunkA,
        'xxh128:hashA': chunkA,
        'xxh3:hashA': chunkA,
        'hashB': chunkB,
        'xxh128:hashB': chunkB,
        'xxh3:hashB': chunkB,
        'hashSentinel': chunkSentinel,
        'xxh128:hashSentinel': chunkSentinel,
        'xxh3:hashSentinel': chunkSentinel,
      };

      final table = OffHeapChunkTable.fromMap(
        sourceMap,
        evictFromSourceMap: true,
        retainKeys: {'hashSentinel'},
      );

      try {
        // Table contains refs for all chunks
        expect(table.chunkMap.containsKey('hashA'), isTrue);
        expect(table.chunkMap.containsKey('hashB'), isTrue);
        expect(table.chunkMap.containsKey('hashSentinel'), isTrue);
        expect(table.chunkMap['hashA']!.asTypedList(), equals(chunkA));
        expect(table.chunkMap['hashB']!.asTypedList(), equals(chunkB));
        expect(
          table.chunkMap['hashSentinel']!.asTypedList(),
          equals(chunkSentinel),
        );

        // Source map evicted hashA and hashB, retaining only hashSentinel keys
        expect(sourceMap.containsKey('hashA'), isFalse);
        expect(sourceMap.containsKey('xxh128:hashA'), isFalse);
        expect(sourceMap.containsKey('hashB'), isFalse);
        expect(sourceMap.containsKey('xxh128:hashB'), isFalse);
        expect(sourceMap.containsKey('hashSentinel'), isTrue);
        expect(sourceMap['hashSentinel'], equals(chunkSentinel));
      } finally {
        table.free();
      }
    });

    test('decompressChunksParallel with returnOffHeap and assembleFilesParallel with offHeapChunks', () async {
      final tempRoot = Directory.systemTemp.createTempSync('rss_offheap_test_');
      try {
        final targetDir = Directory(p.join(tempRoot.path, 'target'))
          ..createSync();

        final raw1 = Uint8List.fromList(
          List.generate(16 * 1024, (i) => (i * 17 + 5) & 0xFF),
        );
        final raw2 = Uint8List.fromList(
          List.generate(24 * 1024, (i) => (i * 41 + 9) & 0xFF),
        );
        final h1 = cleanHashPrefix(xxh3_128(raw1).toString());
        final h2 = cleanHashPrefix(xxh3_128(raw2).toString());

        final comp1 = TriPathDispatcher.compressZstd(raw1);
        final comp2 = TriPathDispatcher.compressZstd(raw2);

        final rangeBuf = OffHeapBuffer(
          comp1.length + comp2.length,
          zeroMemory: false,
        );
        final offHeapChunks = <String, OffHeapChunkRef>{};
        final pool = WorkerPool(concurrency: 2);

        try {
          rangeBuf.asTypedList().setRange(0, comp1.length, comp1);
          rangeBuf.asTypedList().setRange(
            comp1.length,
            comp1.length + comp2.length,
            comp2,
          );

          final decompressed = await pool.decompressChunksParallel([
            ChunkDecompressJob(
              compressedData: Uint8List(0),
              expectedHash: h1,
              offHeapAddress: rangeBuf.address,
              offHeapLength: comp1.length,
              returnOffHeap: true,
            ),
            ChunkDecompressJob(
              compressedData: Uint8List(0),
              expectedHash: h2,
              offHeapAddress: rangeBuf.address + comp1.length,
              offHeapLength: comp2.length,
              returnOffHeap: true,
            ),
          ]);

          expect(decompressed, hasLength(2));
          for (final res in decompressed) {
            expect(res.success, isTrue, reason: res.error);
            expect(res.data, isEmpty);
            expect(res.offHeapRef, isNotNull);
            offHeapChunks[res.hash] = res.offHeapRef!;
          }
        } finally {
          rangeBuf.free();
        }

        final expectedFileBytes = Uint8List.fromList([...raw1, ...raw2]);
        final art = ManifestArtifact(
          path: 'bin/test.bin',
          routingType: 'cdc',
          finalSize: expectedFileBytes.length,
          finalHash: 'sha256:${dart_crypto.sha256.convert(expectedFileBytes)}',
          chunks: [
            ManifestChunk(hash: h1, size: raw1.length),
            ManifestChunk(hash: h2, size: raw2.length),
          ],
        );
        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: 'test-offheap-rss',
          totalUncompressedSize: art.finalSize,
          artifacts: [art],
        );

        final assembleRes = await pool.assembleFilesParallel(
          targetDir: targetDir,
          artifactsToUpdate: [art],
          targetManifest: manifest,
          inMemoryChunks: <String, Uint8List>{},
          offHeapChunks: offHeapChunks,
          evictFromInMemoryChunks: true,
        );

        expect(assembleRes, hasLength(1));
        expect(
          assembleRes.single.success,
          isTrue,
          reason: assembleRes.single.error,
        );
        expect(offHeapChunks, isEmpty);

        final written = File(p.join(targetDir.path, 'bin/test.bin'))
            .readAsBytesSync();
        expect(written, equals(expectedFileBytes));
      } finally {
        tempRoot.deleteSync(recursive: true);
      }
    });
  });

  group('Client RSS Optimization: Step 3 - SHA-256 verification and error-path native memory cleanup', () {
    test('1. decompressChunksParallel rejects corrupted sha256: payloads for both returnOffHeap true and false (with and without dict fallback)', () async {
      final expectedPayload = Uint8List.fromList(
        List.generate(4096, (i) => (i * 19 + 3) & 0xFF),
      );
      final expectedSha256 =
          'sha256:${dart_crypto.sha256.convert(expectedPayload)}';

      final tamperedPayload = Uint8List.fromList(
        List.generate(4096, (i) => ((i * 19 + 3) ^ 0x55) & 0xFF),
      );
      final tamperedCompressed = TriPathDispatcher.compressZstd(
        tamperedPayload,
      );
      final validCompressed = TriPathDispatcher.compressZstd(expectedPayload);
      final dummyDict = Uint8List.fromList(
        List.generate(1024, (i) => (i * 7 + 1) & 0xFF),
      );

      final pool = WorkerPool(concurrency: 2);
      final results = await pool.decompressChunksParallel([
        ChunkDecompressJob(
          compressedData: tamperedCompressed,
          expectedHash: expectedSha256,
          returnOffHeap: true,
        ),
        ChunkDecompressJob(
          compressedData: tamperedCompressed,
          expectedHash: expectedSha256,
          returnOffHeap: false,
        ),
        ChunkDecompressJob(
          compressedData: tamperedCompressed,
          dict: dummyDict,
          expectedHash: expectedSha256,
          returnOffHeap: true,
        ),
        ChunkDecompressJob(
          compressedData: validCompressed,
          dict: dummyDict,
          expectedHash: expectedSha256,
          returnOffHeap: true,
        ),
      ]);

      expect(results, hasLength(4));
      // 0: tampered, returnOffHeap: true -> must fail
      expect(
        results[0].success,
        isFalse,
        reason: 'Tampered sha256: chunk with returnOffHeap=true must fail verification',
      );
      expect(results[0].offHeapRef, isNull);

      // 1: tampered, returnOffHeap: false -> must fail
      expect(
        results[1].success,
        isFalse,
        reason: 'Tampered sha256: chunk with returnOffHeap=false must fail verification',
      );

      // 2: tampered with dict fallback, returnOffHeap: true -> must fail
      expect(
        results[2].success,
        isFalse,
        reason: 'Tampered sha256: chunk in dict-less fallback must fail verification',
      );
      expect(results[2].offHeapRef, isNull);

      // 3: valid uncompressed-with-dict sha256: chunk -> must succeed via dict: null fallback
      expect(
        results[3].success,
        isTrue,
        reason:
            'Valid sha256: chunk compressed without dict should succeed via fallback: ${results[3].error}',
      );
      expect(results[3].offHeapRef, isNotNull);
      try {
        expect(results[3].offHeapRef!.asTypedList(), equals(expectedPayload));
      } finally {
        results[3].offHeapRef?.free();
      }
    });

    test('2. PackDownloader.downloadMissingChunksToMemory does not leak late-completing range OffHeapChunkRefs after error', () async {
      final raw0 = Uint8List.fromList(
        List.generate(8192, (i) => (i * 11 + 7) & 0xFF),
      );
      final raw1 = Uint8List.fromList(
        List.generate(8192, (i) => (i * 23 + 9) & 0xFF),
      );
      final hash0 = xxh3_128(raw0);
      final hash1 = xxh3_128(raw1);
      final hex0 = hash0.toHex();
      final hex1 = hash1.toHex();
      final comp0 = TriPathDispatcher.compressZstd(raw0);
      final comp1 = TriPathDispatcher.compressZstd(raw1);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest req) async {
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        if (rangeHeader != null && rangeHeader.startsWith('bytes=0-')) {
          // Group 0: slow response (completes after Group 1 fails)
          await Future<void>.delayed(const Duration(milliseconds: 80));
          req.response.statusCode = HttpStatus.partialContent;
          req.response.contentLength = comp0.length;
          req.response.add(comp0);
          await req.response.close();
        } else {
          // Group 1: immediate HTTP 500 error
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
        }
      });

      final downloader = PackDownloader();
      addTearDown(downloader.close);

      final offHeapChunksOut = <String, OffHeapChunkRef>{};
      final chunkEntries = <String, PackEntry>{
        hex0: PackEntry(
          hashBlob: hash0.toBytes(),
          offset: 0,
          length: comp0.length,
        ),
        // Offset > 64 KB so it is not coalesced with Group 0
        hex1: PackEntry(
          hashBlob: hash1.toBytes(),
          offset: 128 * 1024,
          length: comp1.length,
        ),
      };

      Object? caughtError;
      try {
        await downloader.downloadMissingChunksToMemory(
          serverUrl: Uri.parse('http://localhost:${server.port}'),
          version: '1.0.0',
          missingHashes: {hex0, hex1},
          chunkEntries: chunkEntries,
          offHeapChunksOut: offHeapChunksOut,
        );
      } catch (e) {
        caughtError = e;
        // Caller cleans up whatever was in offHeapChunksOut at catch time
        final freed = <int>{};
        for (final ref in offHeapChunksOut.values) {
          if (ref.address != 0 && freed.add(ref.address)) {
            ref.free();
          }
        }
        offHeapChunksOut.clear();
      }

      expect(caughtError, isNotNull);

      // Wait for the slow Group 0 response to finish in the background
      await Future<void>.delayed(const Duration(milliseconds: 160));

      // Late-completing range request must NOT have mutated offHeapChunksOut after failure
      try {
        expect(
          offHeapChunksOut,
          isEmpty,
          reason: 'Late-completing range future inserted leaked OffHeapChunkRefs into offHeapChunksOut after error completion',
        );
      } finally {
        final freed = <int>{};
        for (final ref in offHeapChunksOut.values) {
          if (ref.address != 0 && freed.add(ref.address)) {
            ref.free();
          }
        }
        offHeapChunksOut.clear();
      }
    });

    test('3. WorkerPool.indexFilesParallel frees offHeapChunks on mid-archive corruption and handles single-worker error cleanly', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'rss_index_leak_test_',
      );
      try {
        // Create a valid 2-entry deterministic ZIP first, then corrupt Entry 1's deflate payload.
        // Use a non-periodic xorshift sequence so every FastCDC chunk of member0 has a unique hash!
        final member0 = Uint8List(16 * 1024 * 1024);
        int state = 0x12345678;
        for (int i = 0; i < member0.length; i++) {
          state ^= (state << 13) & 0xFFFFFFFF;
          state ^= (state >>> 17);
          state ^= (state << 5) & 0xFFFFFFFF;
          member0[i] = state & 0xFF;
        }
        final member1 = Uint8List.fromList(utf8.encode('hello world' * 1000));
        final validZip = ArchiveUtil.createDeterministicZip([
          ArchiveEntry.precompressed(
            name: '00_large_valid.bin',
            data: member0,
            precompressedData: member0,
            precomputedCrc32: ArchiveUtil.computeCrc32(member0),
            compressionMethod: 0,
            precomputedUncompressedSize: member0.length,
          ),
          ArchiveEntry(name: '01_corrupt_member.txt', data: member1),
        ]);

        // Corrupt the compressed payload of 01_corrupt_member.txt right after its local header
        final corruptZip = Uint8List.fromList(validZip);
        final entry1LocalOffset =
            30 + '00_large_valid.bin'.length + member0.length;
        final entry1DataOffset =
            entry1LocalOffset + 30 + '01_corrupt_member.txt'.length;
        for (
          int i = 0;
          i < 16 && entry1DataOffset + i < corruptZip.length;
          i++
        ) {
          corruptZip[entry1DataOffset + i] = 0xFF;
        }

        final jarFile = File(p.join(tempDir.path, 'corrupt.jar'))
          ..writeAsBytesSync(corruptZip);

        // A) Multi-worker mode (concurrency: 2): 8 failing jobs (8 * 16 MB = 128 MB of Entry 0 chunks) must not leak
        final multiPool = WorkerPool(concurrency: 2);
        // Warm up pool once before measuring baseline RSS (must pass >= 2 jobs to use multi-worker path)
        await multiPool.indexFilesParallel([
          LocalIndexingJob(
            fileIndex: 0,
            filePath: jarFile.path,
            relativePath: 'corrupt.jar',
            routingType: 'archive',
            returnOffHeap: true,
          ),
          LocalIndexingJob(
            fileIndex: 1,
            filePath: jarFile.path,
            relativePath: 'corrupt.jar',
            routingType: 'archive',
            returnOffHeap: true,
          ),
        ]);

        final iterDeltas = <int>[];
        for (int batch = 0; batch < 4; batch++) {
          PosixFfi.trimNativeHeap(0);
          final beforeIterRss = ProcessInfo.currentRss;
          final jobs = List.generate(
            2,
            (idx) => LocalIndexingJob(
              fileIndex: idx,
              filePath: jarFile.path,
              relativePath: 'corrupt.jar',
              routingType: 'archive',
              returnOffHeap: true,
            ),
          );
          final multiRes = await multiPool.indexFilesParallel(jobs);
          expect(multiRes, hasLength(2));
          for (final r in multiRes) {
            expect(r.success, isFalse);
            expect(r.offHeapChunks, isEmpty);
          }
          PosixFfi.trimNativeHeap(0);
          final afterIterRss = ProcessInfo.currentRss;
          iterDeltas.add(afterIterRss - beforeIterRss);
        }

        iterDeltas.sort();
        final estimatedTotalDelta = iterDeltas.first * iterDeltas.length;
        final deltaMb = estimatedTotalDelta / (1024 * 1024);
        expect(
          deltaMb,
          lessThan(48.0),
          reason:
              'Mid-archive indexing error leaked ${deltaMb.toStringAsFixed(1)} MB of off-heap chunks across 8 failed jobs (128 MB total Entry 0 data)',
        );

        // B) Single-worker mode (concurrency: 1) must return LocalIndexingResult(success: false) instead of throwing
        final singlePool = WorkerPool(concurrency: 1);
        final singleRes = await singlePool.indexFilesParallel([
          LocalIndexingJob(
            fileIndex: 0,
            filePath: jarFile.path,
            relativePath: 'corrupt.jar',
            routingType: 'archive',
            returnOffHeap: true,
          ),
        ]);
        expect(singleRes, hasLength(1));
        expect(singleRes.single.success, isFalse);
        expect(singleRes.single.offHeapChunks, isEmpty);
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('5. ArchiveUtil.createDeterministicZipToOffHeap frees outBuf and entry off-heap buffers when an entry fails', () {
      void runFailingIteration() {
        final validOffHeap = OffHeapBuffer(16 * 1024 * 1024);
        validOffHeap.asTypedList().fillRange(0, validOffHeap.length, 0x42);
        final validEntry = ArchiveEntry.precompressed(
          name: '00_valid.bin',
          data: Uint8List(0),
          precompressedData: Uint8List(0),
          precompressedOffHeapAddress: validOffHeap.address,
          precompressedOffHeapLength: validOffHeap.length,
          precomputedCrc32: 0x12345678,
          compressionMethod: 0,
          precomputedUncompressedSize: validOffHeap.length,
        );

        Object? caught;
        try {
          ArchiveUtil.createDeterministicZipToOffHeap([
            validEntry,
            // Unsafe entry name sorted after 00_valid.bin triggers ArgumentError during preparation
            ArchiveEntry(name: '99/../unsafe.bin', data: Uint8List(1024)),
          ]);
        } catch (e) {
          caught = e;
        }
        expect(caught, isA<ArgumentError>());
        expect(validEntry.isFreed, isTrue);
      }

      // Warm up 1 iteration so allocator zone caches stabilize before measurement
      runFailingIteration();
      final iterDeltas = <int>[];
      for (int iter = 0; iter < 5; iter++) {
        PosixFfi.trimNativeHeap(0);
        final beforeIterRss = ProcessInfo.currentRss;
        runFailingIteration();
        PosixFfi.trimNativeHeap(0);
        final afterIterRss = ProcessInfo.currentRss;
        iterDeltas.add(afterIterRss - beforeIterRss);
      }

      iterDeltas.sort();
      final estimatedTotalDelta = iterDeltas[1] * iterDeltas.length;
      final deltaMb = estimatedTotalDelta / (1024 * 1024);
      expect(
        deltaMb,
        lessThan(32.0),
        reason:
            'createDeterministicZipToOffHeap leaked ${deltaMb.toStringAsFixed(1)} MB of native memory across 5 failed calls (80 MB total entry off-heap allocations)',
      );
    });

    test('4. ZeroCasEngine.upgrade frees localOffHeapChunks and inMemoryOffHeapChunks when Step 6 (download) throws', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'rss_upgrade_leak_test_',
      );
      try {
        // Create a local archive with 24 MB of chunks that will be indexed into localOffHeapChunks -> inMemoryOffHeapChunks
        final memberBytes = Uint8List(24 * 1024 * 1024);
        for (int i = 0; i < memberBytes.length; i++) {
          memberBytes[i] = (i * 73 + 19) & 0xFF;
        }
        final memberHash = xxh3_128(memberBytes).toHex();
        final memberSha = 'sha256:${dart_crypto.sha256.convert(memberBytes)}';

        final localJarBytes = ArchiveUtil.createDeterministicZip([
          ArchiveEntry.precompressed(
            name: 'classes.dex',
            data: memberBytes,
            precompressedData: memberBytes,
            precomputedCrc32: ArchiveUtil.computeCrc32(memberBytes),
            compressionMethod: 0,
            precomputedUncompressedSize: memberBytes.length,
          ),
        ]);
        final localJarSha =
            'sha256:${dart_crypto.sha256.convert(localJarBytes)}';

        File(p.join(tempDir.path, 'flutter.jar'))
          ..writeAsBytesSync(localJarBytes);

        final sourceManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: 'v1',
          totalUncompressedSize: localJarBytes.length,
          artifacts: [
            ManifestArtifact(
              path: 'flutter.jar',
              routingType: 'archive',
              finalSize: localJarBytes.length,
              finalHash: localJarSha,
            ),
            ManifestArtifact(
              path: encodeArchivePath('flutter.jar', 'classes.dex'),
              routingType: 'cdc',
              finalSize: memberBytes.length,
              finalHash: memberSha,
              chunks: [
                ManifestChunk(hash: memberHash, size: memberBytes.length),
              ],
            ),
          ],
        );

        final missingChunkBytes = Uint8List.fromList(
          utf8.encode('missing delta chunk payload'),
        );
        final missingHash = xxh3_128(missingChunkBytes).toHex();

        final targetManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: 'v2',
          totalUncompressedSize:
              localJarBytes.length + missingChunkBytes.length,
          artifacts: [
            ManifestArtifact(
              path: 'flutter.jar',
              routingType: 'archive',
              finalSize: localJarBytes.length + 100,
              finalHash: 'sha256:${'a' * 64}',
            ),
            ManifestArtifact(
              path: encodeArchivePath('flutter.jar', 'classes.dex'),
              routingType: 'cdc',
              finalSize: memberBytes.length + missingChunkBytes.length,
              finalHash: 'sha256:${'b' * 64}',
              chunks: [
                ManifestChunk(hash: memberHash, size: memberBytes.length),
                ManifestChunk(
                  hash: missingHash,
                  size: missingChunkBytes.length,
                  packOffset: 64,
                  packLength: 32,
                ),
              ],
            ),
          ],
        );

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((HttpRequest req) async {
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
        });

        final engine = ZeroCasEngine();
        // Warmup once
        try {
          await engine.upgrade(
            targetDir: tempDir,
            targetManifest: targetManifest,
            sourceManifest: sourceManifest,
            serverUrl: Uri.parse('http://localhost:${server.port}'),
          );
        } catch (_) {}

        final iterDeltas = <int>[];
        // Run 5 failing upgrades (5 * 24 MB = 120 MB of localOffHeapChunks -> inMemoryOffHeapChunks)
        for (int i = 0; i < 5; i++) {
          PosixFfi.trimNativeHeap(0);
          final beforeIterRss = ProcessInfo.currentRss;
          Object? err;
          try {
            await engine.upgrade(
              targetDir: tempDir,
              targetManifest: targetManifest,
              sourceManifest: sourceManifest,
              serverUrl: Uri.parse('http://localhost:${server.port}'),
            );
          } catch (e) {
            err = e;
          }
          expect(err, isNotNull);
          PosixFfi.trimNativeHeap(0);
          final afterIterRss = ProcessInfo.currentRss;
          iterDeltas.add(afterIterRss - beforeIterRss);
        }

        iterDeltas.sort();
        final estimatedTotalDelta = iterDeltas.first * iterDeltas.length;
        final deltaMb = estimatedTotalDelta / (1024 * 1024);
        expect(
          deltaMb,
          lessThan(48.0),
          reason:
              'ZeroCasEngine.upgrade leaked ${deltaMb.toStringAsFixed(1)} MB of off-heap memory across 5 failed upgrades (120 MB total reused local chunks)',
        );
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });
  });

  group('Client RSS Optimization: Step 4 - Cross-platform native heap trimming (PosixFfi.trimNativeHeap)', () {
    test('1. Cross-platform dispatch invokes malloc_trim on Linux, malloc_zone_pressure_relief on macOS, and _heapmin/HeapCompact on Windows', () {
      int? linuxPad;
      final linuxOk = PosixFfi.trimNativeHeapForOs(
        'linux',
        pad: 4096,
        linuxMallocTrim: (pad) {
          linuxPad = pad;
          return 1;
        },
      );
      expect(linuxOk, isTrue);
      expect(linuxPad, equals(4096));

      Pointer<Void>? macosZone;
      int? macosGoal;
      final macosOk = PosixFfi.trimNativeHeapForOs(
        'macos',
        pad: 0,
        macosPressureRelief: (zone, goal) {
          macosZone = zone;
          macosGoal = goal;
          return 64 * 1024 * 1024;
        },
      );
      expect(macosOk, isTrue);
      expect(macosZone, equals(nullptr));
      expect(macosGoal, equals(0));

      int heapMinCalls = 0;
      Pointer<Void>? compactHandle;
      int? compactFlags;
      final fakeProcessHeap = Pointer<Void>.fromAddress(0xDEADBEEF);
      final windowsOk = PosixFfi.trimNativeHeapForOs(
        'windows',
        windowsHeapMin: () {
          heapMinCalls++;
          return 0; // _heapmin returns 0 on success
        },
        windowsGetProcessHeap: () => fakeProcessHeap,
        windowsHeapCompact: (hHeap, dwFlags) {
          compactHandle = hHeap;
          compactFlags = dwFlags;
          return 1024 * 1024; // Largest committed free block > 0
        },
      );
      expect(windowsOk, isTrue);
      expect(heapMinCalls, equals(1));
      expect(compactHandle, equals(fakeProcessHeap));
      expect(compactFlags, equals(0));

      // Windows succeeds even if only HeapCompact succeeds (_heapmin unavailable)
      final windowsCompactOnlyOk = PosixFfi.trimNativeHeapForOs(
        'windows',
        windowsHeapMin: null,
        windowsGetProcessHeap: () => fakeProcessHeap,
        windowsHeapCompact: (hHeap, dwFlags) => 4096,
      );
      expect(windowsCompactOnlyOk, isTrue);
    });

    test('2. Returns false gracefully without throwing when allocator symbols are absent (e.g. musl on Alpine Linux)', () {
      // Simulate musl libc where dlsym("malloc_trim") throws ArgumentError
      final muslLookupFn = PosixFfi.lookupLinuxMallocTrim(
        lookup: () => throw ArgumentError(
          'Failed to lookup symbol (dlsym): malloc_trim: symbol not found',
        ),
      );
      expect(muslLookupFn, isNull);

      expect(
        PosixFfi.trimNativeHeapForOs('linux', linuxMallocTrim: muslLookupFn),
        isFalse,
      );
      expect(
        PosixFfi.trimNativeHeapForOs(
          'linux',
          linuxLookup: () => throw ArgumentError(
            'Failed to lookup symbol (dlsym): malloc_trim: symbol not found',
          ),
        ),
        isFalse,
      );
      expect(
        PosixFfi.trimNativeHeapForOs('macos', macosPressureRelief: null),
        isFalse,
      );
      expect(
        PosixFfi.trimNativeHeapForOs(
          'windows',
          windowsHeapMin: null,
          windowsGetProcessHeap: null,
          windowsHeapCompact: null,
        ),
        isFalse,
      );
      expect(
        PosixFfi.trimNativeHeapForOs(
          'windows',
          windowsHeapMin: () => -1,
          windowsGetProcessHeap: () => nullptr,
          windowsHeapCompact: (h, f) => 0,
        ),
        isFalse,
      );
      expect(PosixFfi.trimNativeHeapForOs('fuchsia'), isFalse);
    });

    test('3. Live PosixFfi.trimNativeHeap() executes cleanly after freeing a large off-heap allocation', () {
      final iterDeltas = <int>[];
      var trimmed = false;
      for (int i = 0; i < 4; i++) {
        PosixFfi.trimNativeHeap(0);
        final beforeIterRss = ProcessInfo.currentRss;
        final buf = OffHeapBuffer(32 * 1024 * 1024);
        try {
          final view = buf.asTypedList();
          for (int offset = 0; offset < view.length; offset += 4096) {
            view[offset] = (offset >> 12) & 0xFF;
          }
        } finally {
          buf.free();
        }
        trimmed = PosixFfi.trimNativeHeap(0);
        final afterIterRss = ProcessInfo.currentRss;
        iterDeltas.add(afterIterRss - beforeIterRss);
      }

      if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
        expect(trimmed, isTrue);
      }
      iterDeltas.sort();
      final estimatedTotalDelta = iterDeltas[1] * iterDeltas.length;
      final deltaMb = estimatedTotalDelta / (1024 * 1024);
      expect(
        deltaMb,
        lessThan(48.0),
        reason:
            'PosixFfi.trimNativeHeap failed to reclaim 128 MB of freed off-heap arenas (delta: ${deltaMb.toStringAsFixed(1)} MB)',
      );
    });
  });

  group('Client RSS Optimization: Step 5 - Zero-copy OffHeapChunkTable.fromMap without duplicate slab allocation', () {
    test('1. OffHeapChunkTable.fromMap(null, offHeapChunks: map, evictFromSourceMap: false) has slabLength == 0, preserves exact ref.address pointers, and does not free caller-owned OffHeapChunkRefs on free()', () {
      final buf1 = OffHeapBuffer.fromBytes(
        Uint8List.fromList([10, 20, 30, 40, 50]),
      );
      final buf2 = OffHeapBuffer.fromBytes(
        Uint8List.fromList([60, 70, 80, 90]),
      );
      try {
        final ref1 = OffHeapChunkRef(buf1.address, buf1.length);
        final ref2 = OffHeapChunkRef(buf2.address, buf2.length);
        final offHeapMap = <String, OffHeapChunkRef>{
          'aa11': ref1,
          'xxh128:aa11': ref1,
          'bb22': ref2,
        };

        final table = OffHeapChunkTable.fromMap(
          null,
          offHeapChunks: offHeapMap,
          evictFromSourceMap: false,
        );

        expect(table.slabLength, equals(0));
        expect(table.buffer.address, equals(0));
        expect(table.ownedChunkCount, equals(0));
        expect(table.currentAllocatedBytes, equals(buf1.length + buf2.length));

        // Exact pointer identity (zero-copy, no duplicate slab or memcpy)
        expect(table.offsets['aa11']?.address, equals(buf1.address));
        expect(table.offsets['xxh128:aa11']?.address, equals(buf1.address));
        expect(table.offsets['bb22']?.address, equals(buf2.address));
        expect(table.chunkMap['aa11']?.address, equals(buf1.address));
        expect(table.chunkMap['bb22']?.address, equals(buf2.address));

        // Prove zero-copy by mutating underlying buffer in place
        buf1.asTypedList()[0] = 99;
        expect(
          table.offsets['aa11']!.asTypedList(),
          equals([99, 20, 30, 40, 50]),
        );

        // Releasing or freeing must not touch caller-owned offHeapMap or free buf1/buf2
        table.releaseChunkAddress(buf1.address);
        table.free();

        expect(offHeapMap, hasLength(3));
        expect(ref1.asTypedList(), equals([99, 20, 30, 40, 50]));
        expect(ref2.asTypedList(), equals([60, 70, 80, 90]));

        // Also verify OffHeapChunkTable.fromOffHeapMap convenience constructor
        final table2 = OffHeapChunkTable.fromOffHeapMap(
          offHeapMap,
          evictFromSourceMap: false,
        );
        expect(table2.slabLength, equals(0));
        expect(table2.offsets['aa11']?.address, equals(buf1.address));
        expect(table2.offsets['bb22']?.address, equals(buf2.address));
        table2.free();
      } finally {
        buf1.free();
        buf2.free();
      }
    });

    test('2. OffHeapChunkTable.fromMap(chunks, offHeapChunks: map, evictFromSourceMap: false) only allocates slab for Dart Uint8List chunks not in offHeapChunks', () {
      final offHeapBuf = OffHeapBuffer.fromBytes(
        Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]),
      );
      try {
        final offHeapRef = OffHeapChunkRef(
          offHeapBuf.address,
          offHeapBuf.length,
        );
        final offHeapMap = <String, OffHeapChunkRef>{
          'offheap_hash': offHeapRef,
        };

        final dartOnlyChunk = Uint8List.fromList([11, 22, 33, 44]);
        final duplicateShadowChunk = Uint8List.fromList([
          99,
          99,
          99,
          99,
          99,
          99,
          99,
          99,
        ]);
        final dartChunks = <String, Uint8List>{
          'dart_hash': dartOnlyChunk,
          'xxh128:dart_hash': dartOnlyChunk,
          // Already present in offHeapMap; must NOT be allocated in slab
          'offheap_hash': duplicateShadowChunk,
        };

        final table = OffHeapChunkTable.fromMap(
          dartChunks,
          offHeapChunks: offHeapMap,
          evictFromSourceMap: false,
        );
        try {
          expect(table.slabLength, equals(dartOnlyChunk.length));
          expect(
            table.currentAllocatedBytes,
            equals(dartOnlyChunk.length + offHeapBuf.length),
          );
          expect(
            table.offsets['offheap_hash']?.address,
            equals(offHeapBuf.address),
          );
          expect(
            table.offsets['offheap_hash']!.asTypedList(),
            equals([1, 2, 3, 4, 5, 6, 7, 8]),
          );
          expect(
            table.offsets['dart_hash']?.address,
            equals(table.buffer.address),
          );
          expect(
            table.offsets['dart_hash']!.asTypedList(),
            equals(dartOnlyChunk),
          );
        } finally {
          table.free();
        }

        // offHeapRef is still intact after table.free()
        expect(offHeapRef.asTypedList(), equals([1, 2, 3, 4, 5, 6, 7, 8]));
      } finally {
        offHeapBuf.free();
      }
    });

    test('3. assembleFilesParallel with offHeapChunks and evictChunksOnComplete: false reuses OffHeapChunkRef addresses zero-copy and leaves caller-owned offHeapChunks intact', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'rss_zero_copy_assemble_',
      );
      final buf1 = OffHeapBuffer.fromBytes(
        Uint8List.fromList(List.generate(8192, (i) => (i * 13 + 7) & 0xFF)),
      );
      final buf2 = OffHeapBuffer.fromBytes(
        Uint8List.fromList(List.generate(8192, (i) => (i * 29 + 11) & 0xFF)),
      );
      try {
        final bytes1 = buf1.asTypedList();
        final bytes2 = buf2.asTypedList();
        final h1 = xxh3_128(bytes1).toHex();
        final h2 = xxh3_128(bytes2).toHex();
        final combined = Uint8List.fromList([...bytes1, ...bytes2]);
        final combinedSha = 'sha256:${dart_crypto.sha256.convert(combined)}';

        final ref1 = OffHeapChunkRef(buf1.address, buf1.length);
        final ref2 = OffHeapChunkRef(buf2.address, buf2.length);
        final offHeapChunks = <String, OffHeapChunkRef>{h1: ref1, h2: ref2};

        final artA = ManifestArtifact(
          path: 'file_a.bin',
          routingType: 'cdc',
          finalSize: combined.length,
          finalHash: combinedSha,
          chunks: [
            ManifestChunk(hash: h1, size: bytes1.length),
            ManifestChunk(hash: h2, size: bytes2.length),
          ],
        );
        final artB = ManifestArtifact(
          path: 'file_b.bin',
          routingType: 'cdc',
          finalSize: combined.length,
          finalHash: combinedSha,
          chunks: [
            ManifestChunk(hash: h1, size: bytes1.length),
            ManifestChunk(hash: h2, size: bytes2.length),
          ],
        );
        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: 'test-zero-copy-borrow',
          totalUncompressedSize: combined.length * 2,
          artifacts: [artA, artB],
        );

        final pool = WorkerPool(concurrency: 2);
        final results = await pool.assembleFilesParallel(
          targetDir: tempDir,
          artifactsToUpdate: [artA, artB],
          targetManifest: manifest,
          offHeapChunks: offHeapChunks,
          evictChunksOnComplete: false,
        );

        expect(results, hasLength(2));
        expect(results.every((r) => r.success), isTrue);

        // Caller-owned offHeapChunks map and native buffers remain intact
        expect(offHeapChunks, hasLength(2));
        expect(offHeapChunks[h1]?.address, equals(buf1.address));
        expect(offHeapChunks[h2]?.address, equals(buf2.address));
        expect(ref1.asTypedList(), equals(bytes1));
        expect(ref2.asTypedList(), equals(bytes2));

        expect(
          File(p.join(tempDir.path, 'file_a.bin')).readAsBytesSync(),
          equals(combined),
        );
        expect(
          File(p.join(tempDir.path, 'file_b.bin')).readAsBytesSync(),
          equals(combined),
        );
      } finally {
        buf1.free();
        buf2.free();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });
  });

  group('Slice 1: OffHeapChunkTable ownership hardening', () {
    test('slab-interior refs are not standalone and free() is a no-op', () {
      final source = <String, Uint8List>{
        'hashA': Uint8List.fromList([1, 2, 3]),
        'hashB': Uint8List.fromList([4, 5, 6, 7]),
      };
      final table = OffHeapChunkTable.fromMap(source);
      try {
        final refB = table.chunkMap['hashB']!;
        expect(refB.isStandaloneAllocation, isFalse);
        refB.free(); // Must not pass an interior slab pointer to free().
        expect(refB.asTypedList(), equals([4, 5, 6, 7]));
      } finally {
        table.free();
      }
    });

    test('evictFromSourceMap frees duplicate alias buffers immediately', () {
      final canonical = OffHeapBuffer.fromBytes(Uint8List.fromList([1, 2]));
      final alias = OffHeapBuffer.fromBytes(Uint8List.fromList([1, 2]));
      final source = <String, OffHeapChunkRef>{
        'xxh128:hashA': OffHeapChunkRef(canonical.address, canonical.length),
        'xxh3:hashA': OffHeapChunkRef(alias.address, alias.length),
      };
      final table = OffHeapChunkTable.fromOffHeapMap(
        source,
        evictFromSourceMap: true,
      );
      try {
        expect(source, isEmpty);
        expect(table.ownedChunkCount, equals(1));
        expect(table.chunkMap['xxh3:hashA']!.address, canonical.address);
        expect(table.currentAllocatedBytes, equals(canonical.length));
      } finally {
        table.free(); // Frees `canonical`; `alias` was already freed.
      }
    });

    test('OffHeapBuffer.freeAddress ignores zero addresses', () {
      OffHeapBuffer.freeAddress(0);
      final buf = OffHeapBuffer(16);
      OffHeapBuffer.freeAddress(buf.address);
    });

    test('PosixFfi.chmod rejects embedded NUL bytes', () {
      if (Platform.isWindows) return;
      expect(PosixFfi.chmod('/tmp/does-not-matter\x00/evil', 0x1A4), -1);
    });
  });
}
