import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/assemble_worker_pool.dart';
import 'package:pachunk/common/index_worker_pool.dart';
import 'package:pachunk/common/ingest_worker_pool.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/common/worker_pool.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';

void main() {
  group('Batch A Adversarial Fixes (Slice 1 & Slice 2 Worker Pools)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('batch_a_fixes_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('[ARCH-1] ChunkCompressJob.fromOffHeap uses empty rawData to avoid SendPort deep copy', () async {
      final payload = Uint8List.fromList(
        List.generate(4096, (i) => (i * 19 + 7) & 0xFF),
      );
      final buf = OffHeapBuffer.fromBytes(payload);
      try {
        final digest = xxh3_128(payload);
        final job = ChunkCompressJob.fromOffHeap(
          hashBlob: digest.toBytes(),
          buffer: buf,
          level: 3,
        );

        expect(job.rawData, isEmpty);
        expect(job.offHeapAddress, equals(buf.address));
        expect(job.offHeapLength, equals(payload.length));
        expect(job.payloadLength, equals(payload.length));

        final pool = WorkerPool(concurrency: 2);
        final compressed = await pool.compressChunksParallel([
          job,
          job,
          job,
          job,
          job,
        ]);
        expect(compressed, hasLength(5));
        final decompressed = TriPathDispatcher.decompressZstd(
          compressed.first.compressedData,
        );
        expect(decompressed, equals(payload));
      } finally {
        buf.free();
      }
    });

    test('[MEDIUM-5] WorkerPool.decompressChunksParallel accepts uppercase hex and prefixes', () async {
      final raw1 = Uint8List.fromList(
        List.generate(1024, (i) => (i * 13 + 3) & 0xFF),
      );
      final raw2 = Uint8List.fromList(
        List.generate(1024, (i) => (i * 29 + 11) & 0xFF),
      );
      final comp1 = TriPathDispatcher.compressZstd(raw1, level: 3);
      final comp2 = TriPathDispatcher.compressZstd(raw2, level: 3);

      final upperXxh3 = 'XXH3:${xxh3_128(raw1).toHex().toUpperCase()}';
      final upperSha256 = WorkerPool.computeSha256(raw2).toUpperCase();

      final pool = WorkerPool(concurrency: 2);
      final results = await pool.decompressChunksParallel([
        ChunkDecompressJob(compressedData: comp1, expectedHash: upperXxh3),
        ChunkDecompressJob(
          compressedData: comp2,
          expectedHash: upperSha256,
          returnOffHeap: true,
        ),
      ]);

      try {
        expect(results, hasLength(2));
        expect(results[0].success, isTrue, reason: results[0].error);
        expect(results[0].data, equals(raw1));
        expect(results[1].success, isTrue, reason: results[1].error);
        expect(results[1].offHeapRef, isNotNull);
        expect(results[1].offHeapRef!.asTypedList(), equals(raw2));
      } finally {
        for (final r in results) {
          r.offHeapRef?.free();
        }
      }
    });

    test('[HIGH-1] IndexWorkerPool rejects tampered local chunk slices and out-of-bounds chunks', () async {
      final originalChunk0 = Uint8List.fromList(
        List.generate(512, (i) => (i + 1) & 0xFF),
      );
      final originalChunk1 = Uint8List.fromList(
        List.generate(512, (i) => (i + 99) & 0xFF),
      );
      final hash0 = xxh3_128(originalChunk0).toHex();
      final hash1 = xxh3_128(originalChunk1).toHex();

      // Tamper chunk 1 in the local file while keeping chunk 0 intact.
      final tamperedChunk1 = Uint8List.fromList(
        List.generate(512, (i) => 0xEE),
      );
      final localBytes = Uint8List.fromList([
        ...originalChunk0,
        ...tamperedChunk1,
      ]);
      final localFile = File(p.join(tempDir.path, 'tampered.bin'))
        ..writeAsBytesSync(localBytes);

      // Also create a truncated file shorter than the declared manifest chunks.
      final truncatedFile = File(p.join(tempDir.path, 'truncated.bin'))
        ..writeAsBytesSync(originalChunk0.sublist(0, 100));

      final artifact = ManifestArtifact(
        path: 'tampered.bin',
        routingType: RoutingType.cdc.value,
        finalSize: 1024,
        finalHash: WorkerPool.computeSha256(
          Uint8List.fromList([...originalChunk0, ...originalChunk1]),
        ),
        chunks: [
          ManifestChunk(hash: hash0, size: 512),
          ManifestChunk(hash: hash1, size: 512),
        ],
      );

      final pool = WorkerPool(concurrency: 2);
      final results = await pool.indexFilesParallel([
        LocalIndexingJob(
          fileIndex: 0,
          filePath: localFile.path,
          relativePath: 'tampered.bin',
          routingType: RoutingType.cdc.value,
          artifact: artifact,
          neededHashes: {hash0, hash1},
        ),
        LocalIndexingJob(
          fileIndex: 1,
          filePath: localFile.path,
          relativePath: 'tampered_norm.bin',
          routingType: RoutingType.normalizedCdc.value,
          artifact: ManifestArtifact(
            path: 'tampered_norm.bin',
            routingType: RoutingType.normalizedCdc.value,
            finalSize: 1024,
            finalHash: artifact.finalHash,
            normalization: NormalizationMetadata(
              engine: 'none',
              skeletonSize: 1024,
              skeletonHash: artifact.finalHash,
              refsSize: 0,
              refsHash: '',
              refsUrl: '',
            ),
            chunks: artifact.chunks,
          ),
          neededHashes: {hash0, hash1},
          returnOffHeap: true,
        ),
        LocalIndexingJob(
          fileIndex: 2,
          filePath: truncatedFile.path,
          relativePath: 'truncated.bin',
          routingType: RoutingType.cdc.value,
          artifact: artifact,
          neededHashes: {hash0, hash1},
        ),
      ]);

      try {
        expect(results, hasLength(3));

        // 1. CDC file: verified chunk0 is retained, tampered chunk1 is rejected.
        final cdcRes = results[0];
        expect(cdcRes.success, isTrue);
        expect(
          cdcRes.slices.any((s) => cleanHashPrefix(s.hash) == hash0),
          isTrue,
        );
        expect(
          cdcRes.slices.any((s) => cleanHashPrefix(s.hash) == hash1),
          isFalse,
        );

        // 2. Normalized CDC file: offHeapChunks contains verified hash0, never tampered hash1.
        final normRes = results[1];
        expect(normRes.success, isTrue);
        expect(normRes.offHeapChunks.containsKey(hash0), isTrue);
        expect(normRes.offHeapChunks.containsKey(hash1), isFalse);

        // 3. Truncated CDC file: no RangeError and no out-of-bounds slices.
        final truncRes = results[2];
        expect(truncRes.success, isTrue);
        for (final s in truncRes.slices) {
          expect(s.offset + s.size, lessThanOrEqualTo(100));
        }
        expect(
          truncRes.slices.any((s) => cleanHashPrefix(s.hash) == hash0),
          isFalse,
        );
      } finally {
        for (final r in results) {
          for (final ref in r.offHeapChunks.values) {
            ref.free();
          }
        }
      }
    });

    test('[HIGH-2] AssembleWorkerPool verifies uncompressed archive member SHA-256 even when allowArchiveSizeMismatch is true', () async {
      final goodMemberBytes = Uint8List.fromList(
        'Good member content'.codeUnits,
      );
      final corruptedMemberBytes = Uint8List.fromList(
        'Evil member content'.codeUnits,
      );
      final chunkHash = xxh3_128(goodMemberBytes).toHex();
      final expectedMemberSha256 = WorkerPool.computeSha256(goodMemberBytes);

      final parentArtifact = ManifestArtifact(
        path: 'bundle.jar',
        routingType: RoutingType.archive.value,
        finalSize: 512,
        finalHash: 'sha256:0000000000000000000000000000000000000000000000000000000000000000',
      );
      final child1 = ManifestArtifact(
        path: encodeArchivePath('bundle.jar', 'META-INF/MANIFEST.MF'),
        routingType: RoutingType.cdc.value,
        finalSize: goodMemberBytes.length,
        finalHash: expectedMemberSha256,
        chunks: [ManifestChunk(hash: chunkHash, size: goodMemberBytes.length)],
      );
      final child2 = ManifestArtifact(
        path: encodeArchivePath('bundle.jar', 'classes/App.class'),
        routingType: RoutingType.cdc.value,
        finalSize: goodMemberBytes.length,
        finalHash: expectedMemberSha256,
        chunks: [ManifestChunk(hash: chunkHash, size: goodMemberBytes.length)],
      );

      final targetManifest = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: 512,
        artifacts: [parentArtifact, child1, child2],
      );

      final pool = WorkerPool(concurrency: 2);
      // Poison inMemoryChunks with corruptedMemberBytes under chunkHash.
      final results = await pool.assembleFilesParallel(
        targetDir: tempDir,
        artifactsToUpdate: [parentArtifact],
        targetManifest: targetManifest,
        inMemoryChunks: {chunkHash: corruptedMemberBytes},
        allowArchiveSizeMismatch: true,
      );

      expect(results, hasLength(1));
      expect(results.first.success, isFalse);
      expect(results.first.error, contains('hash mismatch'));
    });

    test('[LOW-1] AssembleWorkerPool rejects symlink without symlink: prefix and refuses recursive directory deletion', () async {
      final badSymlink = ManifestArtifact(
        path: 'bad_link',
        routingType: RoutingType.symlink.value,
        finalSize: 0,
        finalHash: 'sha256:1111111111111111111111111111111111111111111111111111111111111111',
      );

      // Create a non-empty directory at the path of a valid symlink artifact.
      final protectedDir = Directory(p.join(tempDir.path, 'existing_dir'))
        ..createSync(recursive: true);
      final sentinelFile = File(p.join(protectedDir.path, 'keep.txt'))
        ..writeAsStringSync('do not delete');
      final targetFile = File(p.join(tempDir.path, 'real_target.txt'))
        ..writeAsStringSync('target');

      final dirCollisionSymlink = ManifestArtifact(
        path: 'existing_dir',
        routingType: RoutingType.symlink.value,
        finalSize: 0,
        finalHash: 'symlink:real_target.txt',
      );

      final manifest = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: 0,
        artifacts: [badSymlink, dirCollisionSymlink],
      );

      final pool = WorkerPool(concurrency: 1);
      final results = await pool.assembleFilesParallel(
        targetDir: tempDir,
        artifactsToUpdate: [badSymlink, dirCollisionSymlink],
        targetManifest: manifest,
      );

      expect(results, hasLength(2));
      expect(results[0].success, isFalse);
      expect(
        FileSystemEntity.isLinkSync(p.join(tempDir.path, 'bad_link')),
        isFalse,
      );
      expect(results[1].success, isFalse);
      expect(sentinelFile.existsSync(), isTrue);
      expect(targetFile.existsSync(), isTrue);
    });

    test('[MEDIUM-7] & [LOW-5] IngestWorkerPool falls back on duplicate archive entry names and percent-encodes URLs', () async {
      final zipBytes = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(
          name: 'dir/file.txt',
          data: Uint8List.fromList('first'.codeUnits),
        ),
        ArchiveEntry(
          name: './dir/file.txt',
          data: Uint8List.fromList('second'.codeUnits),
        ),
      ]);
      final dupZipFile = File(p.join(tempDir.path, 'dup.zip'))
        ..writeAsBytesSync(zipBytes);

      final specialNameFile = File(
        p.join(
          tempDir.path,
          Platform.isWindows ? 'my file#1.bin' : 'my file#1?.bin',
        ),
      )..writeAsBytesSync(Uint8List.fromList(List.filled(128, 0x42)));

      final pool = WorkerPool(concurrency: 2);
      final results = await pool.processFilesParallel([
        FileIngestJob(
          fileIndex: 0,
          filePath: dupZipFile.path,
          relativePath: 'dup.zip',
          cdnBaseUrl: 'https://cdn.example.com',
          version: '1.0.0',
        ),
        FileIngestJob(
          fileIndex: 1,
          filePath: specialNameFile.path,
          relativePath: 'dir/my file#1?.dSYM',
          cdnBaseUrl: 'https://cdn.example.com',
          version: '1.0.0',
        ),
      ]);

      expect(results, hasLength(2));
      // Duplicate normalized entry names must fall back to whole-file ingestion (1 artifact, not unrolled archive).
      expect(results[0].artifacts, hasLength(1));
      expect(
        results[0].artifacts.first.route,
        isNot(equals(RoutingType.archive)),
      );

      // URL must percent-encode spaces, '#', and '?'.
      final blobArt = results[1].artifacts.first;
      if (blobArt.blobUrl != null) {
        expect(blobArt.blobUrl, isNot(contains(' ')));
        expect(blobArt.blobUrl, isNot(contains('#')));
        expect(blobArt.blobUrl, isNot(contains('?')));
      }
    });

    test('[Slice 1 MEDIUM-1/2] awaitWorkerIsolatesExit returns true on clean exit and false on timeout', () async {
      final pool = WorkerPool(
        concurrency: 1,
        workerExitTimeout: const Duration(milliseconds: 50),
      );

      final cleanPort = ReceivePort();
      final exitPorts1 = <ReceivePort>[];
      final exitFutures1 = <Future<void>>[];
      WorkerPool.registerIsolateExit(cleanPort, exitPorts1, exitFutures1);
      cleanPort.close();
      final exitedCleanly = await pool.awaitWorkerIsolatesExit(
        exitFutures1,
        exitPorts1,
      );
      expect(exitedCleanly, isTrue);

      final stuckPort = ReceivePort();
      final neverCompleter = Completer<void>();
      final exitPorts2 = <ReceivePort>[stuckPort];
      final exitFutures2 = <Future<void>>[neverCompleter.future];
      final exitedAfterTimeout = await pool.awaitWorkerIsolatesExit(
        exitFutures2,
        exitPorts2,
      );
      expect(exitedAfterTimeout, isFalse);
    });
  });
}
