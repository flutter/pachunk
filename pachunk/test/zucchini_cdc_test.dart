import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:path/path.dart' as p;

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/manifest_model.dart';

import 'helpers/client_reconstructor.dart';

import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';
import 'package:pachunk/zucchini_process.dart';

void main() {
  group('XXH3 128-bit Pure Dart Algorithm', () {
    test('Empty input produces deterministic 128-bit hash', () {
      final digest1 = xxh3_128(Uint8List(0));
      final digest2 = xxh3_128(Uint8List(0));
      expect(digest1, equals(digest2));
      expect(digest1.toHex().length, equals(32));
      expect(digest1.toString(), startsWith('xxh128:'));
    });

    test('128-bit binary serialization roundtrip (toBytes / fromBytes)', () {
      final data = Uint8List.fromList(
        List.generate(1024, (i) => (i * 13) & 0xFF),
      );
      final digest = xxh3_128(data);

      final bytes = digest.toBytes();
      expect(bytes.length, equals(16));

      final restored = XXH128Digest.fromBytes(bytes);
      expect(restored, equals(digest));
      expect(restored.toHex(), equals(digest.toHex()));
    });

    test('128-bit hex serialization roundtrip (toHex / fromHex)', () {
      final data = Uint8List.fromList(
        List.generate(32768, (i) => (i * 37 + 19) & 0xFF),
      );
      final digest = xxh3_128(data);

      final hex = digest.toHex();
      expect(hex.length, equals(32));

      final restored = XXH128Digest.fromHex(hex);
      expect(restored, equals(digest));

      final fromPrefixed = XXH128Digest.fromHex(digest.toString());
      expect(fromPrefixed, equals(digest));
    });

    test('Different inputs produce strictly distinct 128-bit digests', () {
      final b1 = Uint8List.fromList([1, 2, 3, 4, 5]);
      final b2 = Uint8List.fromList([1, 2, 3, 4, 6]);
      final d1 = xxh3_128(b1);
      final d2 = xxh3_128(b2);

      expect(d1, isNot(equals(d2)));
      expect(d1.high != d2.high || d1.low != d2.low, isTrue);
    });
  });

  group('FastCDC Chunker', () {
    test('Empty data yields empty chunks', () {
      final chunks = FastCDC.chunkBytes(Uint8List(0));
      expect(chunks, isEmpty);
    });

    test('Deterministic chunk boundaries on arbitrary byte stream', () {
      final data = Uint8List.fromList(
        List.generate(100000, (i) => (i * 37) % 256),
      );
      final boundaries1 = FastCDC.computeBoundaries(data);
      final boundaries2 = FastCDC.computeBoundaries(data);

      expect(boundaries1.length, greaterThan(0));
      expect(boundaries1, equals(boundaries2));

      int totalCovered = 0;
      for (final b in boundaries1) {
        expect(b.$1, equals(totalCovered));
        expect(b.$2, greaterThanOrEqualTo(b.$1));
        totalCovered = b.$2 + 1;
      }
      expect(totalCovered, equals(data.length));
    });

    test('XXH3 128-bit chunk hash format', () {
      final data = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
      final chunks = FastCDC.chunkBytes(data, minSize: 4, maxSize: 8);
      expect(chunks, isNotEmpty);
      expect(chunks.first.hexHash, startsWith('xxh128:'));
      expect(chunks.first.hexHash.length, equals(7 + 32));
      expect(chunks.first.digest.toBytes().length, equals(16));
    });

    test('FastCDC resynchronizes boundaries after middle byte insertion', () {
      // Create a 500KB deterministic dataset with non-repeating 64-byte windows
      final baseData = List.generate(
        500000,
        (i) => (i * 31 + (i % 251) * 17 + (i % 17)) % 256,
      );
      final v1 = Uint8List.fromList(baseData);

      // Insert 16 bytes right in the middle
      final inserted = List<int>.from(baseData)
        ..insertAll(250000, [
          67, 79, 68, 69, 70, 85, 32, 87, 65, 83, 32, 72, 69, 82, 69, 10, //
        ]);
      final v2 = Uint8List.fromList(inserted);

      final v1Chunks = FastCDC.chunkBytes(v1);
      final v2Chunks = FastCDC.chunkBytes(v2);

      final v1HashSet = v1Chunks.map((c) => c.hash).toSet();
      int hits = 0;
      for (final c in v2Chunks) {
        if (v1HashSet.contains(c.hash)) hits++;
      }

      // At most 1 chunk should miss (the one containing the insertion)
      expect(hits, greaterThanOrEqualTo(v2Chunks.length - 2));
      expect(hits / v2Chunks.length, greaterThan(0.90));
    });

    test('FastCDC 4KB and 64KB profiles generate valid bounded boundaries', () {
      final data = Uint8List.fromList(
        List.generate(200000, (i) => (i * 53 + 23) % 256),
      );
      final b4k = FastCDC.computeBoundaries4k(data);
      final b64k = FastCDC.computeBoundaries64k(data);

      expect(b4k.length, greaterThan(b64k.length));
      expect(b4k.first.$1, equals(0));
      expect(b4k.last.$2, equals(data.length - 1));
      expect(b64k.first.$1, equals(0));
      expect(b64k.last.$2, equals(data.length - 1));
    });

    test('Exact MSF page slicing splits evenly into 4096-byte blocks', () {
      final data = Uint8List(4096 * 5 + 100);
      final msfBoundaries = FastCDC.computeMsfPageBoundaries(data);
      final msfChunks = FastCDC.chunkMsfPages(data);

      expect(msfBoundaries.length, equals(6));
      expect(msfChunks.length, equals(6));
      for (int i = 0; i < 5; i++) {
        expect(msfChunks[i].size, equals(4096));
      }
      expect(msfChunks.last.size, equals(100));
    });

    test(
      'Custom gearSeed and shift deterministically control chunk boundaries',
      () async {
        final data = Uint8List.fromList(
          List.generate(
            200000,
            (i) => (i * 31 + (i % 251) * 17 + (i % 17)) & 0xFF,
          ),
        );

        final defaultBounds = FastCDC.computeBoundaries(data);
        final customSeedBounds1 = FastCDC.computeBoundaries(
          data,
          gearSeed: 0x123456789abcdef0,
        );
        final customSeedBounds2 = FastCDC.computeBoundaries(
          data,
          gearSeed: 0x123456789abcdef0,
        );
        expect(customSeedBounds1, equals(customSeedBounds2));
        expect(customSeedBounds1, isNot(equals(defaultBounds)));

        final customShiftBounds = FastCDC.computeBoundaries(data, shift: 24);
        expect(customShiftBounds, isNot(equals(defaultBounds)));

        final customChunks = FastCDC.chunkBytes(
          data,
          gearSeed: 0x123456789abcdef0,
          shift: 24,
        );
        final expectedBounds = FastCDC.computeBoundaries(
          data,
          gearSeed: 0x123456789abcdef0,
          shift: 24,
        );
        expect(customChunks.length, equals(expectedBounds.length));
        for (int i = 0; i < customChunks.length; i++) {
          expect(
            customChunks[i].size,
            equals(expectedBounds[i].$2 - expectedBounds[i].$1 + 1),
          );
        }

        final temp = Directory.systemTemp.createTempSync('custom_seed_shift_');
        try {
          final f = File(p.join(temp.path, 'payload.bin'))
            ..writeAsBytesSync(data);
          final parallelChunks = await FastCDC.chunkFileParallel(
            f.path,
            cores: 2,
            gearSeed: 0x123456789abcdef0,
            shift: 24,
          );
          expect(parallelChunks, equals(customChunks));
        } finally {
          temp.deleteSync(recursive: true);
        }
      },
    );
  });

  group('Zucchini Split and Merge Core', () {
    test('Split and merge roundtrip on path_ops.dll', () {
      final temp = Directory.systemTemp.createTempSync('zucchini_pe_split_');
      try {
        final origBytes = SampleReleaseGenerator.createSyntheticPe32Plus(
          variant: 8,
        );
        final testDllPath = p.join(temp.path, 'path_ops.dll');
        File(testDllPath).writeAsBytesSync(origBytes);

        final splitRes = ZucchiniRunner.split(testDllPath);
        expect(splitRes.success, isTrue);
        expect(splitRes.skeletonBytes, isNotNull);
        expect(splitRes.refsBytes, isNotNull);
        expect(splitRes.skeletonBytes!.length, equals(origBytes.length));

        // Pointer zeroing verification: skeleton should have zeroes at reference locations
        expect(splitRes.skeletonBytes, isNot(equals(origBytes)));

        // Merge verification
        final mergeRes = ZucchiniRunner.mergeBytes(
          splitRes.skeletonBytes!,
          splitRes.refsBytes!,
        );
        expect(mergeRes.success, isTrue);
        expect(mergeRes.outputBytes, isNotNull);
        expect(mergeRes.outputBytes!.length, equals(origBytes.length));
        expect(mergeRes.outputBytes, equals(origBytes));
      } finally {
        temp.deleteSync(recursive: true);
      }
    });

    test('Unsupported text file split returns failure cleanly', () {
      final temp = Directory.systemTemp.createTempSync('unsupported_');
      final textFile = File(p.join(temp.path, 'sample.txt'))
        ..writeAsStringSync('not an executable');
      final splitRes = ZucchiniRunner.split(textFile.path);
      expect(splitRes.success, isFalse);
      expect(splitRes.skeletonBytes, isNull);
      expect(splitRes.refsBytes, isNull);
      temp.deleteSync(recursive: true);
    });
  });

  group('Release Manifest Schema', () {
    test('Serializes and deserializes Section 6 schema', () {
      final sampleJson = '''
{
  "manifest_version": "2.0",
  "release_id": "engine-3.44.9-windows-x64",
  "total_uncompressed_size": 343524352,
  "artifacts": [
    {
      "path": "bin/cache/artifacts/engine/windows-x64/flutter_windows.dll",
      "routing_type": "normalized_cdc",
      "final_size": 45550592,
      "final_hash": "sha256:7f83b1657ff1fc53b92dc18148a1d65dfc2d4b1fa3d677284addd200126d9069",
      "normalization": {
        "engine": "zucchini-pe-x64",
        "skeleton_size": 45550592,
        "skeleton_hash": "sha256:a1b2c3d4e5f60718293a4b5c6d7e8f90123456789abcdef0123456789abcdef0",
        "refs_size": 72412,
        "refs_hash": "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "refs_url": "https://cdn.flutter.dev/refs/engine-3.44.9/flutter_windows.dll.refs.zstd"
      },
      "chunks": [
        {"hash": "xxh3:4a12f9b8c7e6d5a1", "size": 32768},
        {"hash": "xxh3:8b7c6d5e4f3a2b1c", "size": 65536},
        {"hash": "xxh3:9f8e7d6c5b4a3f2e", "size": 16384}
      ]
    },
    {
      "path": "bin/cache/artifacts/engine/windows-x64/flutter_patched_sdk.dill",
      "routing_type": "cdc",
      "final_size": 18234120,
      "final_hash": "sha256:8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a3b2c1d0e9f8a7b",
      "chunks": [
        {"hash": "xxh3:1122334455667788", "size": 49152},
        {"hash": "xxh3:99aabbccddeeff00", "size": 32768}
      ]
    },
    {
      "path": "bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb",
      "routing_type": "blob",
      "final_size": 276688896,
      "final_hash": "sha256:9c8b7a6f5e4d3c2b1a0f9e8d7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1e0d9c8b",
      "blob": {
        "compressed_size": 41235120,
        "compression_algorithm": "zstd-19",
        "blob_hash": "sha256:3a4b5c6d7e8f90123456789abcdef0123456789abcdef0123456789abcdef01",
        "blob_url": "https://cdn.flutter.dev/blobs/engine-3.44.9/flutter_windows.dll.pdb.zstd"
      }
    }
  ]
}
''';

      final manifest = ReleaseManifest.fromJsonString(sampleJson);
      expect(manifest.manifestVersion, equals('2.0'));
      expect(manifest.releaseId, equals('engine-3.44.9-windows-x64'));
      expect(manifest.totalUncompressedSize, equals(343524352));
      expect(manifest.artifacts.length, equals(3));

      expect(manifest.artifacts[0].routingType, equals('normalized_cdc'));
      expect(
        manifest.artifacts[0].normalization?.engine,
        equals('zucchini-pe-x64'),
      );
      expect(manifest.artifacts[0].chunks?.length, equals(3));

      expect(manifest.artifacts[1].routingType, equals('cdc'));
      expect(manifest.artifacts[1].chunks?.length, equals(2));

      expect(manifest.artifacts[2].routingType, equals('blob'));
      expect(
        manifest.artifacts[2].blob?.compressionAlgorithm,
        equals('zstd-19'),
      );

      // Roundtrip check
      final outputJson = manifest.toJson();
      final roundtripManifest = ReleaseManifest.fromJson(outputJson);
      expect(roundtripManifest.artifacts.length, equals(3));
      expect(
        roundtripManifest.artifacts[0].path,
        equals(manifest.artifacts[0].path),
      );
    });
  });

  group('Tri-Path Classification', () {
    test('Correctly classifies asset types', () {
      expect(
        TriPathDispatcher.classifyRoutingType('engine/flutter_windows.dll'),
        equals('normalized_cdc'),
      );
      expect(
        TriPathDispatcher.classifyRoutingType('engine/flutter_tester.exe'),
        equals('normalized_cdc'),
      );
      expect(
        TriPathDispatcher.classifyRoutingType('engine/libflutter.so'),
        equals('normalized_cdc'),
      );
      expect(
        TriPathDispatcher.classifyRoutingType(
          'symbols/flutter_windows.dll.pdb',
        ),
        equals('blob'),
      );
      expect(
        TriPathDispatcher.classifyRoutingType(
          'symbols/flutter_windows.dll.sym',
        ),
        equals('blob'),
      );
      expect(
        TriPathDispatcher.classifyRoutingType('sdk/flutter_patched_sdk.dill'),
        equals('cdc'),
      );
      expect(
        TriPathDispatcher.classifyRoutingType('assets/fonts.ttf'),
        equals('cdc'),
      );
    });

    test('Routes .pdb to blob even when MSF 7.00 magic is present (preventing 4 KB MSF page chunk explosion)', () async {
      // Construct a minimal valid 8-page (32 KB) MSF 7.00 PDB with Stream 1 (PDB Info)
      const pageSize = 4096;
      const numPages = 8;
      final pdbBytes = Uint8List(numPages * pageSize);
      final bd = ByteData.sublistView(pdbBytes);
      const msfMagic = <int>[
        0x4D,
        0x69,
        0x63,
        0x72,
        0x6F,
        0x73,
        0x6F,
        0x66,
        0x74,
        0x20, // Microsoft
        0x43, 0x2F, 0x43, 0x2B, 0x2B, 0x20, // C/C++
        0x4D, 0x53, 0x46, 0x20, // MSF
        0x37, 0x2E, 0x30, 0x30, // 7.00
        0x0D, 0x0A, 0x1A, 0x44, 0x53, 0x00, 0x00, 0x00, // \r\n\x1aDS\0\0\0
      ];
      pdbBytes.setRange(0, msfMagic.length, msfMagic);
      bd.setUint32(32, pageSize, Endian.little); // block_size
      bd.setUint32(36, 1, Endian.little); // free_block_map_block
      bd.setUint32(40, numPages, Endian.little); // num_blocks
      bd.setUint32(44, 16, Endian.little); // num_directory_bytes
      bd.setUint32(48, 0, Endian.little); // reserved
      bd.setUint32(52, 2, Endian.little); // block_map_addr (page 2)

      // Page 2: block map pointing to page 3 for stream directory
      bd.setUint32(2 * pageSize, 3, Endian.little);

      // Page 3: stream directory (2 streams: stream 0 size 0, stream 1 size 64 in page 4)
      final dirOff = 3 * pageSize;
      bd.setUint32(dirOff + 0, 2, Endian.little); // num_streams
      bd.setUint32(dirOff + 4, 0, Endian.little); // stream_sizes[0]
      bd.setUint32(dirOff + 8, 64, Endian.little); // stream_sizes[1]
      bd.setUint32(
        dirOff + 12,
        4,
        Endian.little,
      ); // stream_blocks[1][0] = page 4

      // Page 4: Stream 1 (PDB Info Header: version, signature, age, 16-byte GUID)
      final s1Off = 4 * pageSize;
      bd.setUint32(s1Off + 0, 20000404, Endian.little); // version
      bd.setUint32(s1Off + 4, 0x11223344, Endian.little); // signature
      bd.setUint32(s1Off + 8, 1, Endian.little); // age
      for (var i = 0; i < 16; i++) {
        pdbBytes[s1Off + 12 + i] = 0xA0 + i; // GUID
      }

      // 1. Both Flutter (YAML) and Generic (Convention) classifiers must route
      // .pdb to blob BEFORE checking executable magic, even when MSF 7.00 magic
      // is present in headerBytes.
      final msfHeader = Uint8List.sublistView(pdbBytes, 0, 64);
      expect(
        TriPathDispatcher.classifyRoutingType(
          'symbols/flutter_windows.dll.pdb',
          headerBytes: msfHeader,
        ),
        equals('blob'),
      );
      expect(
        const ConventionArtifactClassifier().classifyRoutingType(
          'windows-x64/bin/flutter_windows.dll.pdb',
          headerBytes: msfHeader,
        ),
        equals(RoutingType.blob),
      );

      // Direct ZucchiniRunner split/merge still supports MSF 7.00 PDBs at the C++ layer
      final splitRes = ZucchiniRunner.splitBytes(pdbBytes);
      expect(splitRes.success, isTrue);
      final mergeRes = ZucchiniRunner.mergeBytes(
        splitRes.skeletonBytes!,
        splitRes.refsBytes!,
      );
      expect(mergeRes.success, isTrue);
      expect(mergeRes.outputBytes, equals(pdbBytes));

      // 2. End-to-end ingestion routes .pdb as a single whole-file Zstandard blob
      // and reconstructs bit-identically.
      final tempRoot = Directory.systemTemp.createTempSync('pdb_blob_route_');
      try {
        final inputDir = Directory(p.join(tempRoot.path, 'input'))
          ..createSync();
        final casDir = Directory(p.join(tempRoot.path, 'cas'))..createSync();
        final blobDir = Directory(p.join(tempRoot.path, 'blobs'))..createSync();
        final refsDir = Directory(p.join(tempRoot.path, 'refs'))..createSync();
        final outputDir = Directory(p.join(tempRoot.path, 'out'))..createSync();

        File(p.join(inputDir.path, 'symbols', 'flutter_windows.dll.pdb'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(pdbBytes);

        final casPool = CasPool(casDir);
        final dispatcher = TriPathDispatcher(
          casPool: casPool,
          blobDir: blobDir,
          refsDir: refsDir,
        );
        final manifest = await dispatcher.ingestDirectory(
          directory: inputDir,
          releaseId: 'test-pdb-blob',
        );

        expect(manifest.artifacts, hasLength(1));
        final artifact = manifest.artifacts.single;
        expect(artifact.routingType, equals('blob'));
        expect(artifact.blob, isNotNull);

        final reconstructor = ClientReconstructor(
          casPool: casPool,
          blobDir: blobDir,
          refsDir: refsDir,
        );
        final results = await reconstructor.reconstructManifest(
          manifest: manifest,
          outputBaseDir: outputDir,
        );
        expect(results.single.success, isTrue);
        final reconBytes = File(
          p.join(outputDir.path, 'symbols', 'flutter_windows.dll.pdb'),
        ).readAsBytesSync();
        expect(reconBytes, equals(pdbBytes));
      } finally {
        tempRoot.deleteSync(recursive: true);
      }
    });
  });

  group('End-to-End Ingestion and Reconstruction Cycle', () {
    test(
      'Ingests directory and reconstructs 100% bit-exact target artifacts',
      () async {
        final tempRoot = Directory.systemTemp.createTempSync('e2e_tripath_');
        final inputDir = Directory(p.join(tempRoot.path, 'input'))
          ..createSync();
        final casDir = Directory(p.join(tempRoot.path, 'cas'))..createSync();
        final blobDir = Directory(p.join(tempRoot.path, 'blobs'))..createSync();
        final refsDir = Directory(p.join(tempRoot.path, 'refs'))..createSync();
        final outputDir = Directory(p.join(tempRoot.path, 'reconstructed'))
          ..createSync();

        // Create test assets:
        // 1. A valid PE32+ DLL
        File(p.join(inputDir.path, 'bin', 'path_ops.dll'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(
            SampleReleaseGenerator.createSyntheticPe32Plus(variant: 8),
          );

        // 2. Direct CDC asset (dill / bytecode / data)
        final dillData = Uint8List.fromList(
          List.generate(50000, (i) => (i * 17) % 256),
        );
        File(p.join(inputDir.path, 'lib', 'app.dill'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(dillData);

        // 3. Blob asset (pdb / symbols)
        final pdbData = Uint8List.fromList(
          List.generate(20000, (i) => (i * 31 + 7) % 256),
        );
        File(p.join(inputDir.path, 'symbols', 'app.pdb'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(pdbData);

        final casPool = CasPool(casDir);
        final dispatcher = TriPathDispatcher(
          casPool: casPool,
          blobDir: blobDir,
          refsDir: refsDir,
        );

        // Ingest
        final manifest = await dispatcher.ingestDirectory(
          directory: inputDir,
          releaseId: 'test-release-1.0',
        );

        expect(manifest.artifacts.length, equals(3));

        // Reconstruct
        final reconstructor = ClientReconstructor(
          casPool: casPool,
          blobDir: blobDir,
          refsDir: refsDir,
        );

        final results = await reconstructor.reconstructManifest(
          manifest: manifest,
          outputBaseDir: outputDir,
        );

        for (final r in results) {
          expect(
            r.success,
            isTrue,
            reason: 'Failed for ${r.path}: ${r.errorMessage}',
          );
          final origFile = File(p.join(inputDir.path, r.path));
          final reconFile = File(p.join(outputDir.path, r.path));
          expect(reconFile.existsSync(), isTrue);
          expect(
            reconFile.readAsBytesSync(),
            equals(origFile.readAsBytesSync()),
          );
        }

        tempRoot.deleteSync(recursive: true);
      },
    );

    test('Ingests multiple artifacts with identical filenames in different subdirectories without collision', () async {
      final tempRoot = Directory.systemTemp.createTempSync('e2e_collision_');
      final inputDir = Directory(p.join(tempRoot.path, 'input'))..createSync();
      final casDir = Directory(p.join(tempRoot.path, 'cas'))..createSync();
      final blobDir = Directory(p.join(tempRoot.path, 'blobs'))..createSync();
      final refsDir = Directory(p.join(tempRoot.path, 'refs'))..createSync();
      final outputDir = Directory(p.join(tempRoot.path, 'reconstructed'))
        ..createSync();

      File(p.join(inputDir.path, 'windows-x64', 'path_ops.dll'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(
          SampleReleaseGenerator.createSyntheticPe32Plus(variant: 8),
        );

      File(p.join(inputDir.path, 'windows-x64-release', 'path_ops.dll'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(
          SampleReleaseGenerator.createSyntheticPe32Plus(variant: 9),
        );

      final casPool = CasPool(casDir);
      final dispatcher = TriPathDispatcher(
        casPool: casPool,
        blobDir: blobDir,
        refsDir: refsDir,
      );

      final manifest = await dispatcher.ingestDirectory(
        directory: inputDir,
        releaseId: 'collision-test',
      );

      expect(manifest.artifacts.length, equals(2));

      final reconstructor = ClientReconstructor(
        casPool: casPool,
        blobDir: blobDir,
        refsDir: refsDir,
      );

      final results = await reconstructor.reconstructManifest(
        manifest: manifest,
        outputBaseDir: outputDir,
      );

      for (final r in results) {
        expect(
          r.success,
          isTrue,
          reason: 'Failed for ${r.path}: ${r.errorMessage}',
        );
        final orig = File(p.join(inputDir.path, r.path)).readAsBytesSync();
        final recon = File(p.join(outputDir.path, r.path)).readAsBytesSync();
        expect(recon, equals(orig));
      }

      tempRoot.deleteSync(recursive: true);
    });

    test(
      'Detects corrupted skeleton, refs, and blob during reconstruction',
      () async {
        final tempRoot = Directory.systemTemp.createTempSync(
          'e2e_corrupt_recon_',
        );
        final inputDir = Directory(p.join(tempRoot.path, 'input'))
          ..createSync();
        final casDir = Directory(p.join(tempRoot.path, 'cas'))..createSync();
        final blobDir = Directory(p.join(tempRoot.path, 'blobs'))..createSync();
        final refsDir = Directory(p.join(tempRoot.path, 'refs'))..createSync();
        final outputDir = Directory(p.join(tempRoot.path, 'reconstructed'))
          ..createSync();

        File(p.join(inputDir.path, 'path_ops.dll')).writeAsBytesSync(
          SampleReleaseGenerator.createSyntheticPe32Plus(variant: 8),
        );
        File(p.join(inputDir.path, 'data.pdb'))
            .writeAsBytesSync(Uint8List.fromList([1, 2, 3, 4]));

        final casPool = CasPool(casDir);
        final dispatcher = TriPathDispatcher(
          casPool: casPool,
          blobDir: blobDir,
          refsDir: refsDir,
        );

        final manifest = await dispatcher.ingestDirectory(
          directory: inputDir,
          releaseId: 'corrupt-test',
        );

        final normArtifact = manifest.artifacts.firstWhere(
          (a) => a.routingType == 'normalized_cdc',
        );
        final blobArtifact = manifest.artifacts.firstWhere(
          (a) => a.routingType == 'blob',
        );

        // 1. Corrupt a CAS chunk of normalized_cdc
        final firstChunkHash = normArtifact.chunks!.first.hash;
        final cleanHash = firstChunkHash.replaceFirst(
          RegExp(r'^(xxh128|xxh3|sha256):'),
          '',
        );
        final chunkFile = File(p.join(casDir.path, cleanHash));
        if (chunkFile.existsSync()) {
          final corruptBytes = chunkFile.readAsBytesSync();
          corruptBytes[0] ^= 0xFF;
          chunkFile.writeAsBytesSync(corruptBytes);
        }

        final reconstructor = ClientReconstructor(
          casPool: CasPool(casDir),
          blobDir: blobDir,
          refsDir: refsDir,
        );

        final reconRes = await reconstructor.reconstructArtifact(
          artifact: normArtifact,
          outputBaseDir: outputDir,
        );
        expect(reconRes.success, isFalse);
        expect(
          reconRes.errorMessage,
          anyOf(contains('hash mismatch'), contains('Missing chunk')),
        );

        // 2. Corrupt a blob in CAS pool
        final blobCleanHash = blobArtifact.blob!.blobHash.substring(7);
        final casBlobFile = File(p.join(casDir.path, blobCleanHash));
        if (casBlobFile.existsSync()) {
          final corruptBlob = casBlobFile.readAsBytesSync();
          corruptBlob[0] ^= 0xFF;
          casBlobFile.writeAsBytesSync(corruptBlob);
        }
        final blobCandidates = [
          File(p.join(blobDir.path, '${blobArtifact.path}.zstd')),
          File(
            p.join(blobDir.path, 'corrupt-test', '${blobArtifact.path}.zstd'),
          ),
        ];
        for (final bf in blobCandidates) {
          if (bf.existsSync()) {
            final corruptBlob = bf.readAsBytesSync();
            corruptBlob[0] ^= 0xFF;
            bf.writeAsBytesSync(corruptBlob);
          }
        }

        final reconBlobRes = await reconstructor.reconstructArtifact(
          artifact: blobArtifact,
          outputBaseDir: outputDir,
        );
        expect(reconBlobRes.success, isFalse);
        expect(
          reconBlobRes.errorMessage,
          anyOf(contains('hash mismatch'), contains('not found in CAS pool')),
        );

        tempRoot.deleteSync(recursive: true);
      },
    );

    test('Parallel chunking produces identical results to single-threaded chunking', () async {
      final data = Uint8List.fromList(
        List.generate(200000, (i) => (i * 41 + 13) % 256),
      );
      final temp = Directory.systemTemp.createTempSync('parallel_cdc_');
      final file = File(p.join(temp.path, 'test.bin'))..writeAsBytesSync(data);

      final syncChunks = FastCDC.chunkBytes(data);
      final parallelChunks = await FastCDC.chunkFileParallel(
        file.path,
        cores: 4,
      );

      expect(parallelChunks.length, equals(syncChunks.length));
      for (int i = 0; i < syncChunks.length; i++) {
        expect(parallelChunks[i].hexHash, equals(syncChunks[i].hexHash));
        expect(parallelChunks[i].size, equals(syncChunks[i].size));
      }

      temp.deleteSync(recursive: true);
    });

    test('ZucchiniRunner.splitInPlace and splitBytes zero ELF64 .eh_frame 8-byte absptr FDEs and .eh_frame_hdr table entries', () {
      final elf = Uint8List(0x400);
      final bd = ByteData.sublistView(elf);
      // ELF64 little-endian x86_64 header
      elf[0] = 0x7F;
      elf[1] = 0x45; // 'E'
      elf[2] = 0x4C; // 'L'
      elf[3] = 0x46; // 'F'
      elf[4] = 2; // ELFCLASS64
      elf[5] = 1; // ELFDATA2LSB
      elf[6] = 1; // EV_CURRENT
      bd.setUint16(16, 3, Endian.little); // ET_DYN
      bd.setUint16(18, 62, Endian.little); // EM_X86_64
      bd.setUint32(20, 1, Endian.little);
      bd.setUint64(40, 0x100, Endian.little); // e_shoff
      bd.setUint16(52, 64, Endian.little); // e_ehsize
      bd.setUint16(58, 64, Endian.little); // e_shentsize
      bd.setUint16(60, 4, Endian.little); // e_shnum
      bd.setUint16(62, 1, Endian.little); // e_shstrndx

      // Section 1 (.shstrtab) at 0x140, data at 0x200
      const shstr = '\x00.shstrtab\x00.eh_frame\x00.eh_frame_hdr\x00';
      for (int i = 0; i < shstr.length; i++) {
        elf[0x200 + i] = shstr.codeUnitAt(i);
      }
      bd.setUint32(0x140 + 0, 1, Endian.little);
      bd.setUint32(0x140 + 4, 3, Endian.little); // SHT_STRTAB
      bd.setUint64(0x140 + 24, 0x200, Endian.little);
      bd.setUint64(0x140 + 32, shstr.length, Endian.little);

      // Section 2 (.eh_frame) at 0x180, data at 0x240..0x280
      bd.setUint32(0x180 + 0, 11, Endian.little);
      bd.setUint32(0x180 + 4, 1, Endian.little); // SHT_PROGBITS
      bd.setUint64(0x180 + 16, 0x240, Endian.little);
      bd.setUint64(0x180 + 24, 0x240, Endian.little);
      bd.setUint64(0x180 + 32, 0x40, Endian.little);

      // CIE at 0x240 (16 bytes): default fde_encoding = DW_EH_PE_absptr (0x00) -> 8-byte pointer in ELF64
      bd.setUint32(0x240, 12, Endian.little);
      bd.setUint32(0x244, 0, Endian.little);
      elf[0x248] = 1;
      elf[0x249] = 0; // empty augmentation
      elf[0x24A] = 1;
      elf[0x24B] = 0x78;
      elf[0x24C] = 16;
      // FDE at 0x250 (24 bytes): initial_location at 0x258 (8 bytes)
      bd.setUint32(0x250, 20, Endian.little);
      bd.setUint32(0x254, 0x14, Endian.little);
      bd.setUint64(0x258, 0x0102030405060708, Endian.little);
      bd.setUint64(0x260, 0x40, Endian.little);

      // Section 3 (.eh_frame_hdr) at 0x1C0, data at 0x280..0x2A0
      bd.setUint32(0x1C0 + 0, 21, Endian.little);
      bd.setUint32(0x1C0 + 4, 1, Endian.little); // SHT_PROGBITS
      bd.setUint64(0x1C0 + 16, 0x280, Endian.little);
      bd.setUint64(0x1C0 + 24, 0x280, Endian.little);
      bd.setUint64(0x1C0 + 32, 0x20, Endian.little);

      elf[0x280] = 1; // version
      elf[0x281] = 0x1B; // eh_frame_ptr_enc: pcrel | sdata4
      elf[0x282] = 0x03; // fde_count_enc: udata4
      elf[0x283] = 0x3B; // table_enc: datarel | sdata4
      bd.setUint32(0x284, 0xFFFFFFBC, Endian.little);
      bd.setUint32(0x288, 1, Endian.little); // 1 table entry
      bd.setUint32(0x28C, 0x11223344, Endian.little); // initial_loc
      bd.setUint32(0x290, 0x55667788, Endian.little); // fde_ptr

      final origCopy = Uint8List.fromList(elf);
      final splitCopy = ZucchiniRunner.splitBytes(origCopy);
      expect(splitCopy.success, isTrue);
      // origCopy must be untouched by splitBytes
      expect(
        ByteData.sublistView(origCopy).getUint64(0x258, Endian.little),
        equals(0x0102030405060708),
      );
      // Skeleton must have 8-byte FDE initial_location and .eh_frame_hdr entries zeroed
      final skelBd = ByteData.sublistView(splitCopy.skeletonBytes!);
      expect(skelBd.getUint64(0x258, Endian.little), equals(0));
      expect(skelBd.getUint32(0x28C, Endian.little), equals(0));
      expect(skelBd.getUint32(0x290, Endian.little), equals(0));

      // splitInPlace mutates elf in place and produces identical refs
      final inPlace = ZucchiniRunner.splitInPlace(elf);
      expect(inPlace.success, isTrue);
      expect(inPlace.refsBytes, equals(splitCopy.refsBytes));
      expect(bd.getUint64(0x258, Endian.little), equals(0));

      final merged = ZucchiniRunner.mergeBytes(
        inPlace.skeletonBytes!,
        inPlace.refsBytes!,
      );
      expect(merged.success, isTrue);
      expect(merged.outputBytes, equals(origCopy));
    });

    test('Large B_refs (> 256 KB) is FastCDC-chunked into NormalizationMetadata.refsChunks and reconstructed bit-exact across CiManifestBuilder, ClientCasDb, ClientReconstructor, and ZeroCasEngine', () async {
      final tempRoot = Directory.systemTemp.createTempSync('large_refs_cdc_');
      try {
        // Construct an ELF64 x86_64 binary with 30,000 E8 rel32 call instructions
        // Construct a valid ELF64 x86_64 binary with 20,000 Elf64_Rela entries
        // in .rela.dyn (SHT_RELA = 4, SHF_ALLOC = 2, sh_entsize = 24),
        // extracting 40,000 8-byte records so B_refs is ~360 KB (> 256 KB).
        const shstrtab = <int>[
          0, // ""
          0x2E,
          0x72,
          0x65,
          0x6C,
          0x61,
          0x2E,
          0x64,
          0x79,
          0x6E,
          0, // ".rela.dyn"
          0x2E,
          0x73,
          0x68,
          0x73,
          0x74,
          0x72,
          0x74,
          0x61,
          0x62,
          0, // ".shstrtab"
        ];
        const relaOffset = 0x100;
        const numRelaEntries = 32000;
        const relaSize = numRelaEntries * 24;
        const shstrOffset = relaOffset + relaSize;
        final elf = Uint8List(shstrOffset + shstrtab.length);
        elf.setRange(shstrOffset, shstrOffset + shstrtab.length, shstrtab);
        final bd = ByteData.sublistView(elf);
        elf[0] = 0x7F;
        elf[1] = 0x45;
        elf[2] = 0x4C;
        elf[3] = 0x46;
        elf[4] = 2; // ELFCLASS64
        elf[5] = 1; // ELFDATA2LSB
        elf[6] = 1;
        bd.setUint16(16, 3, Endian.little); // ET_DYN
        bd.setUint16(18, 62, Endian.little); // EM_X86_64
        bd.setUint32(20, 1, Endian.little);
        bd.setUint64(40, 0x40, Endian.little); // e_shoff = 64
        bd.setUint16(52, 64, Endian.little);
        bd.setUint16(58, 64, Endian.little);
        bd.setUint16(
          60,
          3,
          Endian.little,
        ); // 3 sections: NULL + .rela.dyn + .shstrtab
        bd.setUint16(62, 2, Endian.little); // e_shstrndx = 2

        // Section 1 (.rela.dyn) header at 0x80: SHT_RELA (4), SHF_ALLOC (2)
        bd.setUint32(0x80 + 0, 1, Endian.little); // sh_name = ".rela.dyn"
        bd.setUint32(0x80 + 4, 4, Endian.little); // sh_type = SHT_RELA
        bd.setUint64(0x80 + 8, 2, Endian.little); // sh_flags = SHF_ALLOC
        bd.setUint64(0x80 + 16, relaOffset, Endian.little);
        bd.setUint64(0x80 + 24, relaOffset, Endian.little);
        bd.setUint64(0x80 + 32, relaSize, Endian.little);
        bd.setUint64(0x80 + 48, 8, Endian.little); // sh_addralign = 8
        bd.setUint64(0x80 + 56, 24, Endian.little); // sh_entsize = 24

        // Section 2 (.shstrtab) header at 0xC0: SHT_STRTAB (3)
        bd.setUint32(0xC0 + 0, 11, Endian.little); // sh_name = ".shstrtab"
        bd.setUint32(0xC0 + 4, 3, Endian.little); // sh_type = SHT_STRTAB
        bd.setUint64(0xC0 + 24, shstrOffset, Endian.little);
        bd.setUint64(0xC0 + 32, shstrtab.length, Endian.little);
        bd.setUint64(0xC0 + 48, 1, Endian.little);

        int prng = 0x13579BDF;
        int next32() {
          prng = (prng * 1664525 + 1013904223) & 0xFFFFFFFF;
          return prng;
        }

        for (int k = 0; k < numRelaEntries; k++) {
          final entryOff = relaOffset + k * 24;
          bd.setUint32(entryOff + 0, next32(), Endian.little); // r_offset lo
          bd.setUint32(entryOff + 4, next32(), Endian.little); // r_offset hi
          bd.setUint64(
            entryOff + 8,
            ((k + 1) << 32) | 8,
            Endian.little,
          ); // r_info
          bd.setUint32(entryOff + 16, next32(), Endian.little); // r_addend lo
          bd.setUint32(entryOff + 20, next32(), Endian.little); // r_addend hi
        }

        final sourceDir = Directory(p.join(tempRoot.path, 'src'))..createSync();
        final binFile = File(p.join(sourceDir.path, 'bin', 'big_engine.so'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(elf);

        final casDir = Directory(p.join(tempRoot.path, 'cas'))..createSync();
        final casPool = CasPool(casDir);
        final manifestPath = p.join(tempRoot.path, 'manifest_1.0.0.fb.zst');
        final packPath = p.join(tempRoot.path, '1.0.0.pack');

        final builder = CiManifestBuilder(casPool: casPool);
        final buildRes = await builder.buildManifest(
          sourceDir: sourceDir,
          version: '1.0.0',
          outputDbPath: manifestPath,
          outputPackPath: packPath,
        );

        final manifest = ManifestConverter.load(buildRes.manifestPath);
        final art = manifest.artifacts.singleWhere(
          (a) => a.path == 'bin/big_engine.so',
        );
        expect(art.routingType, equals('normalized_cdc'));
        expect(art.normalization, isNotNull);
        expect(art.normalization!.refsSize, greaterThan(256 * 1024));
        expect(art.normalization!.refsChunks, isNotNull);
        expect(art.normalization!.refsChunks!.length, greaterThan(1));
        for (final rc in art.normalization!.refsChunks!) {
          expect(rc.packOffset, greaterThan(0));
          expect(rc.packLength, greaterThan(0));
        }

        // 1. Reconstruct via ClientReconstructor
        final reconOutDir = Directory(p.join(tempRoot.path, 'recon_out'))
          ..createSync();
        final reconstructor = ClientReconstructor(casPool: casPool);
        final reconRes = await reconstructor.reconstructArtifact(
          artifact: art,
          outputBaseDir: reconOutDir,
          fullManifest: manifest,
        );
        expect(reconRes.success, isTrue, reason: reconRes.errorMessage);
        expect(
          File(p.join(reconOutDir.path, 'bin', 'big_engine.so'))
              .readAsBytesSync(),
          equals(elf),
        );

        // 2. Reconstruct via ClientCasDb
        final clientDb = ClientCasDb(casPool: casPool);
        clientDb.importReleaseManifest(manifest);
        expect(clientDb.getMissingChunks('1.0.0'), isEmpty);
        expect(clientDb.getMissingRefs('1.0.0'), isEmpty);
        final dbOutDir = Directory(p.join(tempRoot.path, 'db_out'))
          ..createSync();
        final dbReport = await clientDb.reconstructVersion('1.0.0', dbOutDir);
        expect(dbReport.isSuccess, isTrue, reason: dbReport.errors.join(', '));
        expect(
          File(p.join(dbOutDir.path, 'bin', 'big_engine.so')).readAsBytesSync(),
          equals(elf),
        );

        // 3. Reconstruct via ZeroCasEngine from packfile
        final zeroOutDir = Directory(p.join(tempRoot.path, 'zero_out'))
          ..createSync();
        final zeroRes = await ZeroCasEngine().upgrade(
          targetDir: zeroOutDir,
          targetManifest: manifest,
          localPackFile: File(packPath),
        );
        expect(zeroRes.isSuccess, isTrue, reason: zeroRes.errors.join(', '));
        expect(
          File(p.join(zeroOutDir.path, 'bin', 'big_engine.so'))
              .readAsBytesSync(),
          equals(elf),
        );
        expect(binFile.lengthSync(), equals(elf.length));
      } finally {
        if (tempRoot.existsSync()) {
          tempRoot.deleteSync(recursive: true);
        }
      }
    });

    test('Global SoA ZREFS\\x02 resynchronizes FastCDC across each plane when an active reference is inserted (avoiding the fixed-block Domino Effect)', () {
      // Build a synthetic ELF32 binary with 200,000 active .symtab entries
      // (4-byte st_value references) producing a ~1.2 MB ZREFS\x02 stream
      // across 6 contiguous 200 KB Global SoA streams (delta_offsets, widths,
      // plane4_0..3).
      // When 1 new active symbol (st_shndx = 1) is inserted at index 500
      // (changing entry_count from 200,000 to 200,001), fixed 4,096-entry
      // block interleaving shifts every subsequent block boundary and ruins
      // FastCDC deduplication (~0% reuse), whereas Global SoA shifts each
      // contiguous 200 KB plane by 1 byte and FastCDC resynchronizes at the
      // very next ~32 KB chunk boundary inside each plane.
      Uint8List buildElf32WithSymtab({required bool insertActiveRef}) {
        const shstrtab = <int>[
          0, // ""
          0x2E, 0x73, 0x79, 0x6D, 0x74, 0x61, 0x62, 0, // ".symtab"
          0x2E,
          0x73,
          0x68,
          0x73,
          0x74,
          0x72,
          0x74,
          0x61,
          0x62,
          0, // ".shstrtab"
        ];
        const baseActiveSyms = 200000;
        final numActiveSyms = baseActiveSyms + (insertActiveRef ? 1 : 0);
        final totalSyms = 1 + numActiveSyms;
        const symOffset = 0x100;
        final symSize = totalSyms * 16;
        final shstrOffset = symOffset + symSize;
        final elf = Uint8List(shstrOffset + shstrtab.length);
        elf.setRange(shstrOffset, shstrOffset + shstrtab.length, shstrtab);
        final bd = ByteData.sublistView(elf);

        // ELF32 little-endian x86 header (52 bytes) + 3 Elf32_Shdr headers (40 bytes each) at 0x40
        elf[0] = 0x7F;
        elf[1] = 0x45; // 'E'
        elf[2] = 0x4C; // 'L'
        elf[3] = 0x46; // 'F'
        elf[4] = 1; // ELFCLASS32
        elf[5] = 1; // ELFDATA2LSB
        elf[6] = 1; // EV_CURRENT
        bd.setUint16(16, 3, Endian.little); // ET_DYN
        bd.setUint16(18, 3, Endian.little); // EM_386
        bd.setUint32(20, 1, Endian.little);
        bd.setUint32(32, 0x40, Endian.little); // e_shoff = 64
        bd.setUint16(40, 52, Endian.little); // e_ehsize = 52
        bd.setUint16(46, 40, Endian.little); // e_shentsize = 40
        bd.setUint16(48, 3, Endian.little); // e_shnum = 3
        bd.setUint16(50, 2, Endian.little); // e_shstrndx = 2

        // Section 1 (.symtab) at 0x40 + 40 = 0x68: SHT_SYMTAB (2), flags = 0 (non-alloc)
        bd.setUint32(0x68 + 0, 1, Endian.little); // sh_name = ".symtab"
        bd.setUint32(0x68 + 4, 2, Endian.little); // sh_type = SHT_SYMTAB
        bd.setUint32(0x68 + 16, symOffset, Endian.little);
        bd.setUint32(0x68 + 20, symSize, Endian.little);
        bd.setUint32(0x68 + 32, 4, Endian.little);
        bd.setUint32(0x68 + 36, 16, Endian.little);

        // Section 2 (.shstrtab) at 0x40 + 80 = 0x90: SHT_STRTAB (3)
        bd.setUint32(0x90 + 0, 9, Endian.little); // sh_name = ".shstrtab"
        bd.setUint32(0x90 + 4, 3, Endian.little); // sh_type = SHT_STRTAB
        bd.setUint32(0x90 + 16, shstrOffset, Endian.little);
        bd.setUint32(0x90 + 20, shstrtab.length, Endian.little);
        bd.setUint32(0x90 + 32, 1, Endian.little);

        int prng = 0x13579BDF;
        int next32() {
          prng = (prng * 1664525 + 1013904223) & 0xFFFFFFFF;
          return prng == 0 ? 1 : prng;
        }

        int outSymIdx = 1;
        int prevVal = 0;
        for (int i = 0; i < baseActiveSyms; i++) {
          if (insertActiveRef && i == 500) {
            // Insert 1 new active symbol at index 500 (with same st_value as
            // previous symbol so subsequent delta values remain identical)
            final insOff = symOffset + outSymIdx * 16;
            bd.setUint32(insOff + 4, prevVal, Endian.little);
            bd.setUint16(insOff + 14, 1, Endian.little);
            outSymIdx++;
          }
          final entryOff = symOffset + outSymIdx * 16;
          final val = next32();
          prevVal = val;
          bd.setUint32(entryOff + 4, val, Endian.little); // st_value
          bd.setUint16(entryOff + 14, 1, Endian.little); // st_shndx = 1
          outSymIdx++;
        }
        return elf;
      }

      final oldElf = buildElf32WithSymtab(insertActiveRef: false);
      final newElf = buildElf32WithSymtab(insertActiveRef: true);

      final oldSplit = ZucchiniRunner.splitBytes(oldElf);
      final newSplit = ZucchiniRunner.splitBytes(newElf);
      expect(oldSplit.success, isTrue);
      expect(newSplit.success, isTrue);

      final oldRefs = oldSplit.refsBytes!;
      final newRefs = newSplit.refsBytes!;
      expect(oldRefs.length, greaterThan(1100 * 1024));
      expect(
        newRefs.length,
        equals(oldRefs.length + 6),
      ); // +1B delta + 1B width + 4B across plane4_0..3

      // Verify bit-exact round-trip merge on both binaries
      final oldMerged = ZucchiniRunner.mergeBytes(
        oldSplit.skeletonBytes!,
        oldRefs,
      );
      final newMerged = ZucchiniRunner.mergeBytes(
        newSplit.skeletonBytes!,
        newRefs,
      );
      expect(oldMerged.success, isTrue);
      expect(newMerged.success, isTrue);
      expect(oldMerged.outputBytes, equals(oldElf));
      expect(newMerged.outputBytes, equals(newElf));

      // Slice both ZREFS\x02 buffers with FastCDC (min=4KB, avg=32KB, max=256KB)
      final oldChunks = FastCDC.chunkBytes(oldRefs);
      final newChunks = FastCDC.chunkBytes(newRefs);
      expect(newChunks.length, greaterThanOrEqualTo(30));

      final oldHashes = oldChunks.map((c) => c.hash).toSet();
      int sharedChunks = 0;
      for (final c in newChunks) {
        if (oldHashes.contains(c.hash)) {
          sharedChunks++;
        }
      }
      final dirtyChunks = newChunks.length - sharedChunks;
      final dedupRatio = sharedChunks / newChunks.length;

      // With Global SoA, inserting 1 active reference at index 500 only
      // dirties at most 1 FastCDC chunk per non-constant plane (<= 6 chunks
      // out of ~36-40 chunks, >= 80% deduplication), whereas fixed 4,096-entry
      // block interleaving shifts every block boundary and dirties ~100% of chunks.
      expect(dirtyChunks, lessThanOrEqualTo(6));
      expect(dedupRatio, greaterThanOrEqualTo(0.80));
    });
  });
}
