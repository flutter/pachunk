import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/xxh3_128.dart';

void main() {
  group('ClientCasDb', () {
    late Directory tempDir;
    late ClientCasDb casDb;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('client_cas_db_test_');
      final dbPath = p.join(tempDir.path, 'cas.db');
      casDb = ClientCasDb.open(dbPath);
    });

    tearDown(() {
      casDb.dispose();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Initializes with valid state and empty collections', () {
      expect(casDb.totalArtifactsCount, equals(0));
      expect(casDb.totalChunksCount, equals(0));
      expect(casDb.storedVersions, isEmpty);
    });

    test('Imports manifest and computes missing chunks', () {
      final data1 = Uint8List.fromList(List.filled(500, 1));
      final data2 = Uint8List.fromList(List.filled(500, 2));
      final chunk1 = xxh3_128(data1).toBytes();
      final chunk2 = xxh3_128(data2).toBytes();

      final manifest = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: 1000,
        artifacts: [
          ManifestArtifact(
            path: 'app.dill',
            routingType: 'cdc',
            finalSize: 1000,
            finalHash: 'sha256:app',
            mode: 420,
            chunks: [
              ManifestChunk(hash: blobToHashString(chunk1), size: 500),
              ManifestChunk(hash: blobToHashString(chunk2), size: 500),
            ],
          ),
        ],
      );

      final manifestPath = p.join(tempDir.path, 'manifest_1.0.0.fb.zst');
      ManifestConverter.save(manifest, manifestPath);

      // 2. Import into ClientCasDb
      casDb.importManifest(manifestPath);

      expect(casDb.totalArtifactsCount, equals(1));
      expect(casDb.storedVersions, equals(['1.0.0']));

      // 3. Query missing chunks
      final missing = casDb.getMissingChunks('1.0.0');
      expect(missing, hasLength(2));
      expect(casDb.isVersionComplete('1.0.0'), isFalse);

      // 4. Insert one chunk
      casDb.putChunk(chunk1, data1);

      final missingAfter1 = casDb.getMissingChunks('1.0.0');
      expect(missingAfter1, hasLength(1));
      expect(missingAfter1.first.hashBlob, equals(chunk2));

      // 5. Insert second chunk
      casDb.putChunk(chunk2, data2);

      expect(casDb.getMissingChunks('1.0.0'), isEmpty);
      expect(casDb.isVersionComplete('1.0.0'), isTrue);

      // Verify retrieval
      expect(casDb.getChunk(chunk1), equals(data1));
      expect(casDb.getChunk(chunk2), equals(data2));
      expect(casDb.hasChunk(chunk1), isTrue);
    });

    test('Assembly recipes stream in ordered sequence with metadata', () {
      final chunkA = const XXH128Digest(1, 1).toBytes();
      final chunkB = const XXH128Digest(2, 2).toBytes();

      final manifest = ReleaseManifest(
        releaseId: '2.0.0',
        totalUncompressedSize: 2000,
        artifacts: [
          ManifestArtifact(
            path: 'engine/libflutter.so',
            routingType: 'normalized_cdc',
            finalSize: 2000,
            finalHash: 'sha256:so',
            mode: 493,
            chunks: [
              ManifestChunk(hash: blobToHashString(chunkA), size: 1000),
              ManifestChunk(hash: blobToHashString(chunkB), size: 1000),
            ],
            normalization: NormalizationMetadata(
              engine: 'zucchini-elf-x64',
              skeletonSize: 1900,
              skeletonHash: 'sha256:skel',
              refsSize: 100,
              refsHash: 'sha256:refs',
              refsUrl: '',
            ),
          ),
        ],
      );

      final manifestPath = p.join(tempDir.path, 'manifest_test.fb');
      ManifestConverter.save(manifest, manifestPath);

      casDb.importManifest(manifestPath);
      casDb.updateRefsBlob(1, Uint8List.fromList([0x11, 0x22, 0x33]));

      final recipes = casDb.getAssemblyRecipes('2.0.0');
      expect(recipes, hasLength(1));

      final r = recipes.first;
      expect(r.path, equals('engine/libflutter.so'));
      expect(r.routingType, equals('normalized_cdc'));
      expect(r.chunks, hasLength(2));
      expect(r.chunks[0].chunkIndex, equals(0));
      expect(r.chunks[0].hashBlob, equals(chunkA));
      expect(r.chunks[1].chunkIndex, equals(1));
      expect(r.chunks[1].hashBlob, equals(chunkB));
      expect(r.metadata?.engine, equals('zucchini-elf-x64'));
      expect(
        r.metadata?.refsBlob,
        equals(Uint8List.fromList([0x11, 0x22, 0x33])),
      );
    });

    test('Version pruning GC cleans orphaned chunks', () {
      final dataShared = Uint8List.fromList(List.filled(100, 0x10));
      final dataUnique1 = Uint8List.fromList(List.filled(100, 0x11));
      final dataUnique2 = Uint8List.fromList(List.filled(100, 0x12));
      final chunkShared = xxh3_128(dataShared).toBytes();
      final chunkUnique1 = xxh3_128(dataUnique1).toBytes();
      final chunkUnique2 = xxh3_128(dataUnique2).toBytes();

      // Put chunks in DB
      casDb.putChunk(chunkShared, dataShared);
      casDb.putChunk(chunkUnique1, dataUnique1);
      casDb.putChunk(chunkUnique2, dataUnique2);

      final m1 = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: 200,
        artifacts: [
          ManifestArtifact(
            path: 'file_v1.txt',
            routingType: 'cdc',
            finalSize: 200,
            finalHash: 'sha256:v1',
            mode: 420,
            chunks: [
              ManifestChunk(hash: blobToHashString(chunkShared), size: 100),
              ManifestChunk(hash: blobToHashString(chunkUnique1), size: 100),
            ],
          ),
        ],
      );

      final m2 = ReleaseManifest(
        releaseId: '2.0.0',
        totalUncompressedSize: 200,
        artifacts: [
          ManifestArtifact(
            path: 'file_v2.txt',
            routingType: 'cdc',
            finalSize: 200,
            finalHash: 'sha256:v2',
            mode: 420,
            chunks: [
              ManifestChunk(hash: blobToHashString(chunkShared), size: 100),
              ManifestChunk(hash: blobToHashString(chunkUnique2), size: 100),
            ],
          ),
        ],
      );

      casDb.importReleaseManifest(m1);
      casDb.importReleaseManifest(m2);

      expect(casDb.totalArtifactsCount, equals(2));
      expect(casDb.totalChunksCount, equals(3));

      // Prune Version 1.0.0
      final gcResult = casDb.pruneVersion(
        '1.0.0',
        pruneUnreferencedChunks: true,
      );

      expect(gcResult.version, equals('1.0.0'));
      expect(gcResult.deletedArtifacts, equals(1));
      expect(gcResult.prunedChunks, equals(1)); // chunkUnique1 is deleted
      expect(gcResult.remainingArtifacts, equals(1));
      expect(
        gcResult.remainingChunks,
        equals(2),
      ); // chunkShared and chunkUnique2 remain

      // Verify chunkUnique1 is pruned from chunks table
      expect(casDb.hasChunk(chunkUnique1), isFalse);
      // Verify chunkShared and chunkUnique2 are intact
      expect(casDb.hasChunk(chunkShared), isTrue);
      expect(casDb.hasChunk(chunkUnique2), isTrue);
    });

    test('putChunksBatch inserts multiple chunks atomically', () {
      final d1 = Uint8List.fromList([1, 2, 3]);
      final d2 = Uint8List.fromList([4, 5, 6]);
      final c1 = xxh3_128(d1).toBytes();
      final c2 = xxh3_128(d2).toBytes();

      casDb.putChunksBatch([
        (hashBlob: c1, data: d1),
        (hashBlob: c2, data: d2),
      ]);

      expect(casDb.getChunk(c1), equals(d1));
      expect(casDb.getChunk(c2), equals(d2));
    });

    test('importReleaseManifest handles new and updated manifests cleanly', () {
      final chunk1 = const XXH128Digest(0x111, 0x222).toString();
      final chunk2 = const XXH128Digest(0x333, 0x444).toString();

      final manifestV1 = ReleaseManifest(
        releaseId: '3.0.0',
        totalUncompressedSize: 2048,
        artifacts: [
          ManifestArtifact(
            path: 'app.exe',
            routingType: 'cdc',
            finalSize: 2048,
            finalHash: 'sha256:exe_v1',
            chunks: [
              ManifestChunk(hash: chunk1, size: 1024),
              ManifestChunk(hash: chunk2, size: 1024),
            ],
          ),
          ManifestArtifact(
            path: 'data.pdb',
            routingType: 'blob',
            finalSize: 4096,
            finalHash: 'sha256:pdb_orig',
            blob: BlobMetadata(
              compressedSize: 500,
              compressionAlgorithm: 'zstd-19',
              blobHash: 'sha256:${'a' * 64}',
              blobUrl: 'https://cdn.flutter.dev/blobs/3.0.0/data.pdb.zstd',
            ),
          ),
        ],
      );

      casDb.importReleaseManifest(manifestV1);
      expect(casDb.totalArtifactsCount, equals(2));
      expect(casDb.getMissingChunks('3.0.0'), hasLength(3));
      expect(casDb.getMissingBlobs('3.0.0'), hasLength(1));

      // Re-importing same version with updated artifact
      final chunk3 = const XXH128Digest(0x555, 0x666).toString();
      final manifestV1Updated = ReleaseManifest(
        releaseId: '3.0.0',
        totalUncompressedSize: 1024,
        artifacts: [
          ManifestArtifact(
            path: 'app.exe',
            routingType: 'cdc',
            finalSize: 1024,
            finalHash: 'sha256:exe_v2',
            chunks: [ManifestChunk(hash: chunk3, size: 1024)],
          ),
        ],
      );

      casDb.importReleaseManifest(manifestV1Updated);
      // app.exe updated to 1 chunk
      final recipes = casDb.getAssemblyRecipes('3.0.0');
      final appRecipe = recipes.firstWhere((r) => r.path == 'app.exe');
      expect(appRecipe.chunks, hasLength(1));
      expect(appRecipe.chunks.first.hashHex, equals(chunk3));
    });

    test('Persistent CAS DB reloads manifests and chunks across separate instances', () {
      final dbPath = p.join(tempDir.path, 'persistent_cas.db');
      final chunkAData = Uint8List.fromList([10, 20, 30, 40]);
      final chunkA = xxh3_128(chunkAData).toBytes();

      // Instance 1: Import manifest and store chunks
      final instance1 = ClientCasDb.open(dbPath);
      final manifest = ReleaseManifest(
        releaseId: '4.0.0',
        totalUncompressedSize: 40,
        artifacts: [
          ManifestArtifact(
            path: 'bin/tool.exe',
            routingType: 'cdc',
            finalSize: 40,
            finalHash: 'sha256:tool',
            chunks: [ManifestChunk(hash: blobToHashString(chunkA), size: 40)],
          ),
        ],
      );
      instance1.importReleaseManifest(manifest);
      instance1.putChunk(chunkA, chunkAData);
      expect(instance1.storedVersions, equals(['4.0.0']));
      expect(instance1.hasChunk(chunkA), isTrue);
      instance1.dispose();

      // Instance 2: Re-open the same CAS DB path
      final instance2 = ClientCasDb.open(dbPath);
      expect(instance2.storedVersions, equals(['4.0.0']));
      expect(instance2.totalArtifactsCount, equals(1));
      expect(instance2.hasChunk(chunkA), isTrue);
      expect(instance2.getChunk(chunkA), equals(chunkAData));
      expect(instance2.isVersionComplete('4.0.0'), isTrue);

      // Prune and verify cross-instance removal
      final gc = instance2.pruneVersion('4.0.0', pruneUnreferencedChunks: true);
      expect(gc.deletedArtifacts, equals(1));
      expect(gc.prunedChunks, equals(1));
      expect(instance2.storedVersions, isEmpty);
      instance2.dispose();

      // Instance 3: Re-open and confirm it is empty
      final instance3 = ClientCasDb.open(dbPath);
      expect(instance3.storedVersions, isEmpty);
      expect(instance3.hasChunk(chunkA), isFalse);
      instance3.dispose();
    });

    test('pruneVersion only deletes exact version manifest files and preserves prefix-colliding versions', () {
      final mBase = ReleaseManifest(
        releaseId: '3.47.4',
        totalUncompressedSize: 0,
        artifacts: [],
      );
      final m40 = ReleaseManifest(
        releaseId: '3.47.40',
        totalUncompressedSize: 0,
        artifacts: [],
      );
      final mPre = ReleaseManifest(
        releaseId: '3.47.4-pre.1',
        totalUncompressedSize: 0,
        artifacts: [],
      );

      casDb.importReleaseManifest(mBase);
      casDb.importReleaseManifest(m40);
      casDb.importReleaseManifest(mPre);

      casDb.pruneVersion('3.47.4');

      final manifestsDir = Directory(p.join(tempDir.path, 'manifests'));
      expect(
        File(p.join(manifestsDir.path, 'manifest_3.47.4.fb.zst')).existsSync(),
        isFalse,
      );
      expect(
        File(p.join(manifestsDir.path, 'manifest_3.47.40.fb.zst')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(manifestsDir.path, 'manifest_3.47.4-pre.1.fb.zst'))
            .existsSync(),
        isTrue,
      );
    });

    test('Disk-backed ClientCasDb does not cache duplicate chunks in RAM and detects/evicts corrupted CAS files on disk', () {
      final payload = Uint8List.fromList([1, 3, 5, 7, 9, 11]);
      final hashBlob = xxh3_128(payload).toBytes();
      final hex = bytesToHex(hashBlob);

      casDb.putChunk(hashBlob, payload);
      expect(casDb.getChunk(hashBlob), equals(payload));

      // Corrupt the on-disk CAS entry directly; because neither ClientCasDb._chunks
      // nor CasPool._memoryCache retains an in-memory copy when disk-backed,
      // getChunk reads from disk, detects the hash mismatch, and evicts the file.
      final casFile = File(p.join(tempDir.path, 'cas_pool', hex));
      expect(casFile.existsSync(), isTrue);
      casFile.writeAsBytesSync(Uint8List.fromList([99, 99, 99, 99, 99, 99]));

      expect(casDb.getChunk(hashBlob), isNull);
      expect(casFile.existsSync(), isFalse);
    });

    test('reconstructVersion atomically replaces existing destination file without pre-deleting it', () async {
      final outDir = Directory(p.join(tempDir.path, 'recon_out'))
        ..createSync(recursive: true);
      final destFile = File(p.join(outDir.path, 'bin', 'app.bin'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(Uint8List.fromList([0xAA, 0xBB]));

      final newBytes = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
      final chunkBlob = xxh3_128(newBytes).toBytes();
      casDb.putChunk(chunkBlob, newBytes);

      final manifest = ReleaseManifest(
        releaseId: '5.0.0',
        totalUncompressedSize: newBytes.length,
        artifacts: [
          ManifestArtifact(
            path: 'bin/app.bin',
            routingType: 'cdc',
            finalSize: newBytes.length,
            finalHash: ClientCasDb.computeSha256(newBytes),
            mode: 0x1ED,
            chunks: [
              ManifestChunk(
                hash: blobToHashString(chunkBlob),
                size: newBytes.length,
              ),
            ],
          ),
        ],
      );
      casDb.importReleaseManifest(manifest);

      final report = await casDb.reconstructVersion('5.0.0', outDir);
      expect(report.isSuccess, isTrue);
      expect(destFile.existsSync(), isTrue);
      expect(destFile.readAsBytesSync(), equals(newBytes));
    });

    test('rejects unsafe path-traversal version segments in importReleaseManifest and pruneVersion', () {
      final badManifest = ReleaseManifest(
        releaseId: '../escape',
        totalUncompressedSize: 0,
        artifacts: [],
      );
      expect(
        () => casDb.importReleaseManifest(badManifest),
        throwsArgumentError,
      );
      expect(() => casDb.pruneVersion('../escape'), throwsArgumentError);
    });
  });
}
