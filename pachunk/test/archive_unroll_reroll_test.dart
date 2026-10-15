import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/common/tracing.dart';
import 'package:pachunk/common/worker_pool.dart';
import 'package:pachunk/manifest_model.dart';

import 'helpers/client_reconstructor.dart';

import 'package:pachunk/xxh3_128.dart';

void main() {
  group('Path Double-Encoding Helpers', () {
    test('encodeArchivePath and decodeArchivePath round-trip', () {
      const parent = 'bin/cache/artifacts/engine/android-arm/flutter.jar';
      const internal = 'lib/armeabi-v7a/libflutter.so';

      final encoded = encodeArchivePath(parent, internal);
      expect(encoded, equals('$parent$kPathSeparatorUnit$internal'));
      expect(isArchivePath(encoded), isTrue);

      final decoded = decodeArchivePath(encoded);
      expect(decoded.archivePath, equals(parent));
      expect(decoded.internalPath, equals(internal));
    });

    test('isArchivePath returns false for standard paths', () {
      expect(isArchivePath('flutter.jar'), isFalse);
      expect(isArchivePath('lib/main.dart'), isFalse);
      expect(isArchivePath('bin/cache/flutter_tools.snapshot'), isFalse);
    });

    test('decodeArchivePath throws on non-encoded path', () {
      expect(
        () => decodeArchivePath('flutter.jar'),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('Deterministic Archive Util', () {
    test('Deterministic zip creation produces identical bytes regardless of initial entry order', () {
      final fileA = ArchiveEntry(
        name: 'src/main.dart',
        data: Uint8List.fromList('void main() => print("hello");'.codeUnits),
      );
      final fileB = ArchiveEntry(
        name: 'assets/config.json',
        data: Uint8List.fromList('{"version": "1.0.0"}'.codeUnits),
      );
      final fileC = ArchiveEntry(
        name: 'lib/core.dart',
        data: Uint8List.fromList('class Core {}'.codeUnits),
      );

      final zip1 = ArchiveUtil.createDeterministicZip([fileA, fileB, fileC]);
      final zip2 = ArchiveUtil.createDeterministicZip([fileC, fileA, fileB]);
      final zip3 = ArchiveUtil.createDeterministicZip([fileB, fileC, fileA]);

      final hash1 = sha256.convert(zip1).toString();
      final hash2 = sha256.convert(zip2).toString();
      final hash3 = sha256.convert(zip3).toString();

      expect(hash1, equals(hash2));
      expect(hash2, equals(hash3));
      expect(zip1, equals(zip2));
    });

    test('Unrolling archive extracts all entries with correct content and normalized paths', () {
      final originalEntries = [
        ArchiveEntry(
          name: 'classes.dex',
          data: Uint8List.fromList([
            0x64,
            0x65,
            0x78,
            0x0A,
            0x30,
            0x33,
            0x35,
            0x00,
          ]),
        ),
        ArchiveEntry(
          name: 'lib/armeabi-v7a/libflutter.so',
          data: Uint8List.fromList([
            0x7F,
            0x45,
            0x4C,
            0x46,
            0x01,
            0x01,
            0x01,
            0x00,
          ]),
        ),
      ];

      final zipBytes = ArchiveUtil.createDeterministicZip(originalEntries);
      final unrolled = ArchiveUtil.unrollArchive(zipBytes);

      expect(unrolled.length, equals(2));
      expect(unrolled[0].name, equals('classes.dex'));
      expect(unrolled[0].data, equals(originalEntries[0].data));
      expect(unrolled[1].name, equals('lib/armeabi-v7a/libflutter.so'));
      expect(unrolled[1].data, equals(originalEntries[1].data));
    });

    test(
      'Deterministic zip forces DOS Epoch 1980-01-01 00:00:00 UTC header bytes',
      () {
        final entry = ArchiveEntry(
          name: 'test.txt',
          data: Uint8List.fromList('hello'.codeUnits),
          mode: 0x1A4,
        );
        final zipBytes = ArchiveUtil.createDeterministicZip([entry]);

        // Local file header signature: PK\x03\x04
        expect(zipBytes.sublist(0, 4), equals([0x50, 0x4B, 0x03, 0x04]));
        // Last mod time (offset 10-11): 0x0000 (00:00:00)
        expect(zipBytes[10], equals(0x00));
        expect(zipBytes[11], equals(0x00));
        // Last mod date (offset 12-13): 0x0021 (1980-01-01: (0 << 9) | (1 << 5) | 1 = 0x0021)
        expect(zipBytes[12], equals(0x21));
        expect(zipBytes[13], equals(0x00));
      },
    );

    test('Empty archive creates valid empty zip and unrolls to empty list', () {
      final zipBytes = ArchiveUtil.createDeterministicZip([]);
      expect(zipBytes, isNotEmpty);
      final unrolled = ArchiveUtil.unrollArchive(zipBytes);
      expect(unrolled, isEmpty);
    });

    test('computeDeterministicZipSummary matches createDeterministicZip size and sha256 exactly', () {
      final entries = [
        ArchiveEntry(
          name: 'bin/tool.dart',
          data: Uint8List.fromList('void main() => print("run");'.codeUnits),
          mode: 0x1ED,
        ),
        ArchiveEntry(
          name: 'assets/image.png',
          data: Uint8List.fromList([
            0x89,
            0x50,
            0x4E,
            0x47,
            0x0D,
            0x0A,
            0x1A,
            0x0A,
            ...List.filled(2000, 42),
          ]),
          mode: 0x1A4,
        ),
        ArchiveEntry(name: 'empty.txt', data: Uint8List(0)),
      ];

      final fullZipBytes = ArchiveUtil.createDeterministicZip(
        entries,
        overrideTimestamp: 1700000000,
        overrideMode: 0x1ED,
      );
      final fullSha256 = 'sha256:${sha256.convert(fullZipBytes)}';

      final summary = ArchiveUtil.computeDeterministicZipSummary(
        entries,
        overrideTimestamp: 1700000000,
        overrideMode: 0x1ED,
      );

      expect(summary.finalSize, equals(fullZipBytes.length));
      expect(summary.finalHash, equals(fullSha256));

      // Empty archive summary check
      final emptyZip = ArchiveUtil.createDeterministicZip([]);
      final emptySummary = ArchiveUtil.computeDeterministicZipSummary([]);
      expect(emptySummary.finalSize, equals(emptyZip.length));
      expect(
        emptySummary.finalHash,
        equals('sha256:${sha256.convert(emptyZip)}'),
      );
    });

    test(
      'OffHeapBuffer lifecycle, file reading, and unrollArchiveFromPointer',
      () {
        final entries = [
          ArchiveEntry(
            name: 'lib/app.dart',
            data: Uint8List.fromList(
              'void main() => print("off-heap");'.codeUnits,
            ),
            mode: 0x1ED,
          ),
          ArchiveEntry(
            name: 'data.bin',
            data: Uint8List.fromList(List.generate(1024, (i) => (i * 7) % 256)),
            mode: 0x1A4,
          ),
        ];

        final zipBytes = ArchiveUtil.createDeterministicZip(entries);

        // 1. OffHeapBuffer manual allocation
        final offHeap = OffHeapBuffer(zipBytes.length);
        expect(offHeap.length, equals(zipBytes.length));
        expect(offHeap.isFreed, isFalse);
        expect(offHeap.address, isNonZero);

        final view = offHeap.asTypedList();
        view.setAll(0, zipBytes);

        // Unroll from native pointer
        final unrolledFromPtr = ArchiveUtil.unrollArchiveFromPointer(
          offHeap.pointer,
          offHeap.length,
        );
        expect(unrolledFromPtr.length, equals(2));
        expect(unrolledFromPtr[0].name, equals('data.bin'));
        expect(unrolledFromPtr[0].offHeapBuffer, isNotNull);
        expect(unrolledFromPtr[0].offHeapAddress, isNotNull);
        expect(unrolledFromPtr[0].offHeapAddress, isNonZero);
        expect(
          unrolledFromPtr[0].offHeapLength,
          equals(entries[1].data.length),
        );
        expect(unrolledFromPtr[0].bytes, equals(entries[1].data));
        expect(unrolledFromPtr[1].name, equals('lib/app.dart'));
        expect(unrolledFromPtr[1].offHeapBuffer, isNotNull);
        expect(unrolledFromPtr[1].offHeapAddress, isNotNull);
        expect(unrolledFromPtr[1].offHeapAddress, isNonZero);
        expect(
          unrolledFromPtr[1].offHeapLength,
          equals(entries[0].data.length),
        );
        expect(unrolledFromPtr[1].data, equals(entries[0].data));
        expect(unrolledFromPtr[1].bytes, equals(entries[0].data));

        // Free source archive buffer first; unrolled entries own independent off-heap buffers
        offHeap.free();
        expect(offHeap.isFreed, isTrue);
        expect(() => offHeap.asTypedList(), throwsStateError);
        expect(unrolledFromPtr[0].bytes, equals(entries[1].data));
        expect(unrolledFromPtr[1].bytes, equals(entries[0].data));

        // Free unrolled entry buffers idempotently
        for (final entry in unrolledFromPtr) {
          expect(entry.offHeapBuffer!.isFreed, isFalse);
          entry.free();
          expect(entry.offHeapBuffer!.isFreed, isTrue);
          entry.free(); // Idempotent second call
        }

        // Calling free again on source buffer is a safe no-op
        offHeap.free();

        // 2. OffHeapBuffer from file
        final tempFile = File(
          p.join(
            Directory.systemTemp.path,
            'offheap_test_${DateTime.now().microsecondsSinceEpoch}.zip',
          ),
        );
        try {
          tempFile.writeAsBytesSync(zipBytes);
          final fileBuffer = OffHeapBuffer.fromFile(tempFile);
          expect(fileBuffer.length, equals(zipBytes.length));

          final unrolledFromFile = ArchiveUtil.unrollArchive(
            fileBuffer.asTypedList(),
          );
          expect(unrolledFromFile.length, equals(2));
          expect(unrolledFromFile[1].name, equals('lib/app.dart'));

          fileBuffer.free();
          expect(fileBuffer.isFreed, isTrue);
        } finally {
          if (tempFile.existsSync()) tempFile.deleteSync();
        }

        // Empty pointer unroll returns empty list
        expect(ArchiveUtil.unrollArchiveFromPointer(nullptr, 0), isEmpty);
      },
    );

    test('OffHeapBuffer zero-length and error edge cases', () {
      // Zero-length allocation
      final zeroBuf = OffHeapBuffer(0);
      expect(zeroBuf.length, equals(0));
      expect(zeroBuf.pointer, equals(nullptr));
      expect(zeroBuf.isFreed, isFalse);
      expect(zeroBuf.asTypedList(), isEmpty);

      zeroBuf.free();
      expect(zeroBuf.isFreed, isTrue);
      expect(() => zeroBuf.asTypedList(), throwsStateError);

      // Negative length throws ArgumentError
      expect(() => OffHeapBuffer(-1), throwsArgumentError);
      expect(() => OffHeapBuffer.fromPointer(nullptr, -5), throwsArgumentError);
      expect(() => OffHeapBuffer.fromAddress(0, -10), throwsArgumentError);

      // fromBytes and fromAddress roundtrip
      final raw = Uint8List.fromList([1, 2, 3, 4, 5, 42]);
      final fromBytesBuf = OffHeapBuffer.fromBytes(raw);
      expect(fromBytesBuf.length, equals(6));
      expect(fromBytesBuf.asTypedList(), equals(raw));

      final fromAddrBuf = OffHeapBuffer.fromAddress(
        fromBytesBuf.address,
        fromBytesBuf.length,
      );
      expect(fromAddrBuf.asTypedList(), equals(raw));

      fromBytesBuf.free();
      expect(fromBytesBuf.isFreed, isTrue);

      // Empty bytes
      final emptyBytesBuf = OffHeapBuffer.fromBytes(Uint8List(0));
      expect(emptyBytesBuf.length, equals(0));
      expect(emptyBytesBuf.isFreed, isFalse);
      emptyBytesBuf.free();
      expect(emptyBytesBuf.isFreed, isTrue);
    });

    test(
      'ArchiveEntry off-heap lifecycle and WorkerPool job integration',
      () async {
        final payloadBytes = Uint8List.fromList(
          List.generate(512, (i) => (i * 13) % 256),
        );
        final offHeap = OffHeapBuffer.fromBytes(payloadBytes);

        final entry = ArchiveEntry.offHeap(
          name: 'test/payload.bin',
          offHeapBuffer: offHeap,
          mode: 0x1ED,
        );

        expect(entry.name, equals('test/payload.bin'));
        expect(entry.data, equals(payloadBytes));
        expect(entry.offHeapBuffer, isNotNull);
        expect(entry.mode, equals(0x1ED));

        // Free off-heap entry
        entry.free();
        expect(offHeap.isFreed, isTrue);

        // Non-off-heap entry free() is safe no-op
        final regularEntry = ArchiveEntry(name: 'reg.txt', data: Uint8List(10));
        regularEntry.free(); // Should not throw

        // WorkerPool ChunkCompressJob and ChunkDecompressJob fromOffHeap
        final pool = WorkerPool(concurrency: 2);
        final testData = Uint8List.fromList(
          List.generate(2048, (i) => i % 256),
        );
        final compressBuf = OffHeapBuffer.fromBytes(testData);

        final hashBlob = Uint8List(16);
        final compJob = ChunkCompressJob.fromOffHeap(
          hashBlob: hashBlob,
          buffer: compressBuf,
          level: 3,
        );

        final compResults = await pool.compressChunksParallel([compJob]);
        expect(compResults.length, equals(1));
        expect(compResults[0].compressedData, isNotEmpty);

        // Decompress
        final decompressBuf = OffHeapBuffer.fromBytes(
          compResults[0].compressedData,
        );
        final expectedHash = 'xxh3:${xxh3_128(testData).toHex()}';
        final decompJob = ChunkDecompressJob.fromOffHeap(
          buffer: decompressBuf,
          expectedHash: expectedHash,
        );

        final decompResults = await pool.decompressChunksParallel([decompJob]);
        expect(decompResults.length, equals(1));
        expect(decompResults[0].success, isTrue);
        expect(decompResults[0].data, equals(testData));

        compressBuf.free();
        decompressBuf.free();
      },
    );
  });

  group('Archive Unroll -> Chunk -> Reroll Integration Tests', () {
    late Directory tempDir;
    late Directory ciSrcDirV1;
    late Directory ciSrcDirV2;
    late Directory ciCasDir;
    late Directory clientDir;
    late Directory clientInstallDir;
    late CasPool ciCasPool;
    late TraceRecorder tracer;

    late Uint8List dartPayloadV1;
    late Uint8List dartPayloadV2;
    late Uint8List dexPayload;
    late Uint8List dllPayloadV1;
    late Uint8List dllPayloadV2;
    late Uint8List pdbPayload;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync(
        'archive_unroll_reroll_test_',
      );
      ciSrcDirV1 = Directory(p.join(tempDir.path, 'ci_v1'))
        ..createSync(recursive: true);
      ciSrcDirV2 = Directory(p.join(tempDir.path, 'ci_v2'))
        ..createSync(recursive: true);
      ciCasDir = Directory(p.join(tempDir.path, 'ci_cas'))
        ..createSync(recursive: true);
      clientDir = Directory(p.join(tempDir.path, 'client'))
        ..createSync(recursive: true);
      clientInstallDir = Directory(p.join(clientDir.path, 'installed'))
        ..createSync(recursive: true);

      ciCasPool = CasPool(ciCasDir);
      tracer = TraceRecorder(recordMetadata: false);

      // 1. Dart file: realistic Dart source code
      final dartSourceV1 = StringBuffer();
      dartSourceV1.writeln('// Flutter Application Entrypoint');
      dartSourceV1.writeln('import "dart:async";');
      for (int i = 0; i < 500; i++) {
        dartSourceV1.writeln('void helperFunction$i() {');
        dartSourceV1.writeln('  final value = $i * 42;');
        dartSourceV1.writeln('  print("Computed value: \$value");');
        dartSourceV1.writeln('}');
      }
      dartPayloadV1 = Uint8List.fromList(dartSourceV1.toString().codeUnits);

      // Dart file V2: with '//TEST IS HERE' at the start
      final dartSourceV2 = StringBuffer();
      dartSourceV2.writeln('//TEST IS HERE');
      dartSourceV2.write(dartSourceV1.toString());
      dartPayloadV2 = Uint8List.fromList(dartSourceV2.toString().codeUnits);

      // 2. DEX file: mock bytecode dataset
      dexPayload = Uint8List.fromList(
        List.generate(64 * 1024, (i) => (0x64 + (i * 37)) & 0xFF),
      );

      // 3. Real Windows PE DLL: load 3.44.8 (V1) and 3.44.9 (V2) from test/assets
      dllPayloadV1 = SampleReleaseGenerator.createSyntheticPe32Plus(variant: 8);
      dllPayloadV2 = SampleReleaseGenerator.createSyntheticPe32Plus(variant: 9);

      // 4. PDB debug symbols file
      pdbPayload = Uint8List.fromList(
        List.generate(48 * 1024, (i) => (i * 73 + 11) & 0xFF),
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('2a. Unroll, Process, and Prep Intermediary FlatBuffer Manifest & CAS Chunks', () async {
      // -----------------------------------------------------------------------
      // Step 1: Create V1 Jar with Hand-Picked Files
      // -----------------------------------------------------------------------
      final v1Entries = [
        ArchiveEntry(name: 'lib/main.dart', data: dartPayloadV1),
        ArchiveEntry(name: 'classes.dex', data: dexPayload),
        ArchiveEntry(name: 'lib/x64/path_ops.dll', data: dllPayloadV1),
        ArchiveEntry(name: 'symbols/symbols.pdb', data: pdbPayload),
      ];

      final v1ArchiveBytes = ArchiveUtil.createDeterministicZip(v1Entries);
      final v1JarFile = File(p.join(ciSrcDirV1.path, 'app_bundle.jar'))
        ..writeAsBytesSync(v1ArchiveBytes);

      expect(v1JarFile.existsSync(), isTrue);
      expect(v1JarFile.lengthSync(), equals(v1ArchiveBytes.length));

      // -----------------------------------------------------------------------
      // Step 2: CI Builds Manifest and Populates CAS
      // -----------------------------------------------------------------------
      final manifestDbPath = p.join(tempDir.path, 'manifest_1.0.0.db');
      final ciBuilder = CiManifestBuilder(
        casPool: ciCasPool,
        cdnBaseUrl: 'https://cdn.flutter.dev',
        tracer: tracer,
      );

      final buildResult = await ciBuilder.buildManifest(
        sourceDir: ciSrcDirV1,
        version: '1.0.0',
        outputDbPath: manifestDbPath,
      );

      expect(File(manifestDbPath).existsSync(), isTrue);
      expect(buildResult.totalFiles, equals(1)); // 1 top-level .jar file
      expect(buildResult.totalChunks, greaterThan(0));

      // -----------------------------------------------------------------------
      // Step 3: Verify Manifest Structure & Path Double-Encoding
      // -----------------------------------------------------------------------
      final manifest = ManifestConverter.load(manifestDbPath);
      final artifacts = manifest.artifacts;

      // Expected artifacts:
      // 1 parent 'app_bundle.jar' (archive)
      // 4 child rows:
      // - app_bundle.jar\x1Fclasses.dex (cdc)
      // - app_bundle.jar\x1Flib/main.dart (cdc)
      // - app_bundle.jar\x1Flib/x64/path_ops.dll (normalized_cdc or cdc)
      // - app_bundle.jar\x1Fsymbols/symbols.pdb (blob)
      expect(artifacts.length, equals(5));

      final parentRow = artifacts.firstWhere((r) => r.path == 'app_bundle.jar');
      expect(parentRow.routingType, equals('archive'));
      expect(parentRow.finalSize, equals(v1ArchiveBytes.length));
      expect(
        parentRow.finalHash,
        equals(CiManifestBuilder.computeSha256(v1ArchiveBytes)),
      );

      final childDart = artifacts.firstWhere(
        (r) => r.path == 'app_bundle.jar\x1Flib/main.dart',
      );
      expect(childDart.routingType, equals('cdc'));
      expect(childDart.finalSize, equals(dartPayloadV1.length));
      expect(
        childDart.finalHash,
        equals(CiManifestBuilder.computeSha256(dartPayloadV1)),
      );

      final childDex = artifacts.firstWhere(
        (r) => r.path == 'app_bundle.jar\x1Fclasses.dex',
      );
      expect(childDex.routingType, equals('cdc'));
      expect(childDex.finalSize, equals(dexPayload.length));
      expect(
        childDex.finalHash,
        equals(CiManifestBuilder.computeSha256(dexPayload)),
      );

      final childDll = artifacts.firstWhere(
        (r) => r.path == 'app_bundle.jar\x1Flib/x64/path_ops.dll',
      );
      expect(['normalized_cdc', 'cdc'], contains(childDll.routingType));
      expect(childDll.finalSize, equals(dllPayloadV1.length));
      expect(
        childDll.finalHash,
        equals(CiManifestBuilder.computeSha256(dllPayloadV1)),
      );

      final childPdb = artifacts.firstWhere(
        (r) => r.path == 'app_bundle.jar\x1Fsymbols/symbols.pdb',
      );
      expect(childPdb.routingType, equals('blob'));
      expect(childPdb.finalSize, equals(pdbPayload.length));
      expect(
        childPdb.finalHash,
        equals(CiManifestBuilder.computeSha256(pdbPayload)),
      );

      // Verify chunk associations exist
      final dartChunks = childDart.chunks;
      expect(dartChunks, isNotNull);
      expect(dartChunks, isNotEmpty);

      for (final chunk in dartChunks!) {
        final chunkBytes = ciCasPool.getChunk(chunk.hash);
        expect(chunkBytes, isNotNull);
        expect(chunkBytes!.length, equals(chunk.size));
      }
    });

    test('2b. V2 Delta Modification with //TEST IS HERE, Download Missing Chunks, Reroll and Bit-Exact Verify', () async {
      // -----------------------------------------------------------------------
      // Step 1: Ingest V1 into Client CAS Database
      // -----------------------------------------------------------------------
      final v1Entries = [
        ArchiveEntry(name: 'lib/main.dart', data: dartPayloadV1),
        ArchiveEntry(name: 'classes.dex', data: dexPayload),
        ArchiveEntry(name: 'lib/x64/path_ops.dll', data: dllPayloadV1),
        ArchiveEntry(name: 'symbols/symbols.pdb', data: pdbPayload),
      ];
      final v1ArchiveBytes = ArchiveUtil.createDeterministicZip(v1Entries);
      File(p.join(ciSrcDirV1.path, 'app_bundle.jar'))
          .writeAsBytesSync(v1ArchiveBytes);

      final manifestV1DbPath = p.join(tempDir.path, 'manifest_1.0.0.db');
      final ciBuilder = CiManifestBuilder(casPool: ciCasPool, tracer: tracer);
      await ciBuilder.buildManifest(
        sourceDir: ciSrcDirV1,
        version: '1.0.0',
        outputDbPath: manifestV1DbPath,
      );

      final clientCasDbPath = p.join(clientDir.path, 'cas.db');
      final clientDb = ClientCasDb.open(clientCasDbPath, tracer: tracer);
      clientDb.importManifestDb(manifestV1DbPath);

      // Download all V1 chunks into client
      final missingV1 = clientDb.getMissingChunks('1.0.0');
      for (final mc in missingV1) {
        final chunkData = ciCasPool.getChunk(mc.hashHex);
        expect(chunkData, isNotNull);
        clientDb.putChunk(mc.hashBlob, chunkData!);
      }
      // Populate missing refs or blobs if any
      for (final mr in clientDb.getMissingRefs('1.0.0')) {
        final refsData = ciCasPool.getByHash(mr.refsHash);
        if (refsData != null) clientDb.updateRefsBlob(mr.artifactId, refsData);
      }
      for (final mb in clientDb.getMissingBlobs('1.0.0')) {
        final blobData = ciCasPool.getByHash(mb.blobHash);
        if (blobData != null) clientDb.updateBlobData(mb.artifactId, blobData);
      }
      expect(clientDb.isVersionComplete('1.0.0'), isTrue);

      // -----------------------------------------------------------------------
      // Step 2: Build V2 with '//TEST IS HERE' in main.dart AND 3.44.9 in path_ops.dll
      // -----------------------------------------------------------------------
      final v2Entries = [
        ArchiveEntry(
          name: 'lib/main.dart',
          data: dartPayloadV2,
        ), // MODIFIED (code edit)
        ArchiveEntry(name: 'classes.dex', data: dexPayload), // UNCHANGED
        ArchiveEntry(
          name: 'lib/x64/path_ops.dll',
          data: dllPayloadV2,
        ), // MODIFIED (3.44.9 engine update)
        ArchiveEntry(
          name: 'symbols/symbols.pdb',
          data: pdbPayload,
        ), // UNCHANGED
      ];
      final v2ArchiveBytes = ArchiveUtil.createDeterministicZip(v2Entries);
      final v2JarFile = File(p.join(ciSrcDirV2.path, 'app_bundle.jar'))
        ..writeAsBytesSync(v2ArchiveBytes);
      expect(v2JarFile.existsSync(), isTrue);
      final v2ArchiveSha256 = CiManifestBuilder.computeSha256(v2ArchiveBytes);

      final manifestV2DbPath = p.join(tempDir.path, 'manifest_2.0.0.db');
      final buildResultV2 = await ciBuilder.buildManifest(
        sourceDir: ciSrcDirV2,
        version: '2.0.0',
        outputDbPath: manifestV2DbPath,
      );

      // -----------------------------------------------------------------------
      // Step 3: Client Ingests V2 Manifest & Queries Missing Chunks Delta
      // -----------------------------------------------------------------------
      clientDb.importManifestDb(manifestV2DbPath);

      final missingV2 = clientDb.getMissingChunks('2.0.0');
      // The delta should only require downloading the modified main.dart and path_ops.dll delta chunks!
      // Classes.dex and symbols.pdb already reside in client CAS.
      expect(missingV2, isNotEmpty);
      expect(missingV2.length, lessThan(buildResultV2.totalChunks));

      // Download only the new delta chunks from CI CAS pool
      for (final mc in missingV2) {
        final chunkData = ciCasPool.getChunk(mc.hashHex);
        expect(
          chunkData,
          isNotNull,
          reason: 'Chunk ${mc.hashHex} not found in CI CAS',
        );
        clientDb.putChunk(mc.hashBlob, chunkData!);
      }

      for (final mr in clientDb.getMissingRefs('2.0.0')) {
        final refsData = ciCasPool.getByHash(mr.refsHash);
        if (refsData != null) clientDb.updateRefsBlob(mr.artifactId, refsData);
      }
      for (final mb in clientDb.getMissingBlobs('2.0.0')) {
        final blobData = ciCasPool.getByHash(mb.blobHash);
        if (blobData != null) clientDb.updateBlobData(mb.artifactId, blobData);
      }

      expect(clientDb.getMissingChunks('2.0.0'), isEmpty);
      expect(clientDb.isVersionComplete('2.0.0'), isTrue);

      // -----------------------------------------------------------------------
      // Step 4: Client Reconstructs / Rerolls V2 Archive
      // -----------------------------------------------------------------------
      final report = await clientDb.reconstructVersion(
        '2.0.0',
        clientInstallDir,
      );
      expect(
        report.isSuccess,
        isTrue,
        reason: 'Reconstruction failed with: ${report.errors}',
      );
      expect(report.succeeded, equals(1));
      expect(report.failed, equals(0));

      final reconstructedJar = File(
        p.join(clientInstallDir.path, 'app_bundle.jar'),
      );
      expect(reconstructedJar.existsSync(), isTrue);
      expect(reconstructedJar.lengthSync(), equals(v2ArchiveBytes.length));

      // -----------------------------------------------------------------------
      // Step 5: Bit-Exact Equality Verification
      // -----------------------------------------------------------------------
      final reconstructedBytes = reconstructedJar.readAsBytesSync();
      final reconstructedSha256 = ClientCasDb.computeSha256(reconstructedBytes);

      expect(reconstructedSha256, equals(v2ArchiveSha256));
      expect(reconstructedBytes, equals(v2ArchiveBytes));

      // Unroll reconstructed archive and verify each internal entry
      final unrolledRecon = ArchiveUtil.unrollArchive(reconstructedBytes);
      expect(unrolledRecon.length, equals(4));

      final reconDart = unrolledRecon.firstWhere(
        (e) => e.name == 'lib/main.dart',
      );
      expect(reconDart.data, equals(dartPayloadV2));
      final dartText = String.fromCharCodes(reconDart.data);
      expect(dartText.startsWith('//TEST IS HERE\n'), isTrue);

      final reconDex = unrolledRecon.firstWhere((e) => e.name == 'classes.dex');
      expect(reconDex.data, equals(dexPayload));

      final reconDll = unrolledRecon.firstWhere(
        (e) => e.name == 'lib/x64/path_ops.dll',
      );
      expect(reconDll.data, equals(dllPayloadV2));

      final reconPdb = unrolledRecon.firstWhere(
        (e) => e.name == 'symbols/symbols.pdb',
      );
      expect(reconPdb.data, equals(pdbPayload));

      clientDb.dispose();
    });

    test('Multi-archive SQL wildcard collision resistance', () async {
      // Create two distinct archives where names differ by underscore vs hyphen:
      // 'app_bundle.jar' and 'app-bundle.jar'
      final archiveAEntries = [
        ArchiveEntry(
          name: 'fileA.txt',
          data: Uint8List.fromList('Data for A'.codeUnits),
        ),
      ];
      final archiveBEntries = [
        ArchiveEntry(
          name: 'fileB.txt',
          data: Uint8List.fromList('Data for B'.codeUnits),
        ),
      ];

      final zipA = ArchiveUtil.createDeterministicZip(archiveAEntries);
      final zipB = ArchiveUtil.createDeterministicZip(archiveBEntries);

      File(p.join(ciSrcDirV1.path, 'app_bundle.jar')).writeAsBytesSync(zipA);
      File(p.join(ciSrcDirV1.path, 'app-bundle.jar')).writeAsBytesSync(zipB);

      final manifestPath = p.join(tempDir.path, 'manifest_collision.db');
      final ciBuilder = CiManifestBuilder(casPool: ciCasPool, tracer: tracer);
      await ciBuilder.buildManifest(
        sourceDir: ciSrcDirV1,
        version: '1.0.0',
        outputDbPath: manifestPath,
      );

      final clientCasDbPath = p.join(clientDir.path, 'cas_collision.db');
      final clientDb = ClientCasDb.open(clientCasDbPath, tracer: tracer);
      clientDb.importManifestDb(manifestPath);

      // Verify getChildRecipesForArchive for app_bundle.jar only returns fileA.txt
      final childRecipesA = clientDb.getChildRecipesForArchive(
        '1.0.0',
        'app_bundle.jar',
      );
      expect(childRecipesA, hasLength(1));
      expect(childRecipesA.first.path, equals('app_bundle.jar\x1FfileA.txt'));

      // Verify getChildRecipesForArchive for app-bundle.jar only returns fileB.txt
      final childRecipesB = clientDb.getChildRecipesForArchive(
        '1.0.0',
        'app-bundle.jar',
      );
      expect(childRecipesB, hasLength(1));
      expect(childRecipesB.first.path, equals('app-bundle.jar\x1FfileB.txt'));

      clientDb.dispose();
    });

    test('ClientReconstructor unrolls and rerolls archives correctly from ReleaseManifest', () async {
      final entries = [
        ArchiveEntry(name: 'lib/main.dart', data: dartPayloadV1),
        ArchiveEntry(name: 'symbols/symbols.pdb', data: pdbPayload),
      ];
      final zipBytes = ArchiveUtil.createDeterministicZip(entries);
      File(p.join(ciSrcDirV1.path, 'test_bundle.zip'))
          .writeAsBytesSync(zipBytes);

      final manifestPath = p.join(tempDir.path, 'manifest_reconstructor.db');
      final ciBuilder = CiManifestBuilder(casPool: ciCasPool, tracer: tracer);
      final buildResult = await ciBuilder.buildManifest(
        sourceDir: ciSrcDirV1,
        version: '1.0.0',
        outputDbPath: manifestPath,
      );

      final reconstructor = ClientReconstructor(casPool: ciCasPool);
      final outDir = Directory(p.join(tempDir.path, 'reconstructor_out'))
        ..createSync(recursive: true);

      final results = await reconstructor.reconstructManifest(
        manifest: buildResult.manifest,
        outputBaseDir: outDir,
      );

      // Verify top-level archive was reconstructed
      expect(results.every((r) => r.success), isTrue);
      final reconstructedFile = File(p.join(outDir.path, 'test_bundle.zip'));
      expect(reconstructedFile.existsSync(), isTrue);
      expect(reconstructedFile.readAsBytesSync(), equals(zipBytes));

      // Verify internal files were not written to disk as flat double-encoded paths
      final diskFiles = outDir
          .listSync(recursive: true)
          .whereType<File>()
          .toList();
      expect(diskFiles.length, equals(1));
      expect(p.basename(diskFiles.first.path), equals('test_bundle.zip'));
    });

    test('Custom file permissions are recorded in FlatBuffer manifest and restored upon archive reroll', () async {
      // 1. Create archive with specific distinct POSIX permissions:
      // - script.sh with 0755 (executable: 493 decimal)
      // - config.json with 0600 (read/write owner only: 384 decimal)
      // - data.txt with 0644 (standard: 420 decimal)
      const scriptMode = 0x1ED; // 0755
      const configMode = 0x180; // 0600
      const dataMode = 0x1A4; // 0644

      final originalEntries = [
        ArchiveEntry(
          name: 'bin/script.sh',
          data: Uint8List.fromList('#!/bin/sh\necho "Hello"'.codeUnits),
          mode: scriptMode,
        ),
        ArchiveEntry(
          name: 'etc/config.json',
          data: Uint8List.fromList('{"secret": true}'.codeUnits),
          mode: configMode,
        ),
        ArchiveEntry(
          name: 'share/data.txt',
          data: Uint8List.fromList('General data'.codeUnits),
          mode: dataMode,
        ),
      ];

      final sourceZipBytes = ArchiveUtil.createDeterministicZip(
        originalEntries,
      );
      File(p.join(ciSrcDirV1.path, 'permissions_bundle.zip'))
          .writeAsBytesSync(sourceZipBytes);

      // 2. Build CI manifest database
      final manifestPath = p.join(tempDir.path, 'manifest_permissions.db');
      final ciBuilder = CiManifestBuilder(casPool: ciCasPool, tracer: tracer);
      await ciBuilder.buildManifest(
        sourceDir: ciSrcDirV1,
        version: '1.0.0',
        outputDbPath: manifestPath,
      );

      // 3. Inspect manifest and assert mode captures exact permissions
      final manifest = ManifestConverter.load(manifestPath);
      final scriptArt = manifest.artifacts.firstWhere(
        (a) => a.path == 'permissions_bundle.zip\x1Fbin/script.sh',
      );
      expect(scriptArt.mode, equals(scriptMode));

      final configArt = manifest.artifacts.firstWhere(
        (a) => a.path == 'permissions_bundle.zip\x1Fetc/config.json',
      );
      expect(configArt.mode, equals(configMode));

      final dataArt = manifest.artifacts.firstWhere(
        (a) => a.path == 'permissions_bundle.zip\x1Fshare/data.txt',
      );
      expect(dataArt.mode, equals(dataMode));

      // 4. Client imports manifest, fetches chunks, and rerolls archive
      final clientCasDbPath = p.join(clientDir.path, 'cas_permissions.db');
      final clientDb = ClientCasDb.open(clientCasDbPath, tracer: tracer);
      clientDb.importManifestDb(manifestPath);

      for (final mc in clientDb.getMissingChunks('1.0.0')) {
        final chunkData = ciCasPool.getChunk(mc.hashHex);
        expect(chunkData, isNotNull);
        clientDb.putChunk(mc.hashBlob, chunkData!);
      }

      final report = await clientDb.reconstructVersion(
        '1.0.0',
        clientInstallDir,
      );
      expect(report.isSuccess, isTrue);

      final reconstructedZip = File(
        p.join(clientInstallDir.path, 'permissions_bundle.zip'),
      );
      expect(reconstructedZip.existsSync(), isTrue);

      // 5. Unroll reconstructed archive and assert all permissions are 100% restored
      final rerolledEntries = ArchiveUtil.unrollArchive(
        reconstructedZip.readAsBytesSync(),
      );
      expect(rerolledEntries, hasLength(3));

      final rerolledScript = rerolledEntries.firstWhere(
        (e) => e.name == 'bin/script.sh',
      );
      expect(rerolledScript.mode, equals(scriptMode));

      final rerolledConfig = rerolledEntries.firstWhere(
        (e) => e.name == 'etc/config.json',
      );
      expect(rerolledConfig.mode, equals(configMode));

      final rerolledData = rerolledEntries.firstWhere(
        (e) => e.name == 'share/data.txt',
      );
      expect(rerolledData.mode, equals(dataMode));

      clientDb.dispose();
    });

    test('allowArchiveSizeMismatch ignores container size/hash mismatch when member contents match', () async {
      // 1. Create a bundle with specific member files
      final testEntries = [
        ArchiveEntry(
          name: 'data.txt',
          data: Uint8List.fromList('hello world'.codeUnits),
        ),
        ArchiveEntry(
          name: 'nested/code.dart',
          data: Uint8List.fromList('void main() {}'.codeUnits),
        ),
      ];
      final zipBytes = ArchiveUtil.createDeterministicZip(testEntries);

      final srcDir = Directory(p.join(tempDir.path, 'src_mismatch'))
        ..createSync();
      File(p.join(srcDir.path, 'bundle.jar')).writeAsBytesSync(zipBytes);

      // 2. Build manifest
      final manifestPath = p.join(tempDir.path, 'manifest_mismatch.db');
      final ciBuilder = CiManifestBuilder(casPool: ciCasPool, tracer: tracer);
      await ciBuilder.buildManifest(
        sourceDir: srcDir,
        version: '1.0.0',
        outputDbPath: manifestPath,
      );

      // 3. Mutate the parent archive artifact record to simulate an upstream Gradle size mismatch
      final origManifest = ManifestConverter.load(manifestPath);
      final mutatedArtifacts = origManifest.artifacts.map((a) {
        if (a.path == 'bundle.jar') {
          return ManifestArtifact(
            path: a.path,
            routingType: a.routingType,
            finalSize: a.finalSize + 999,
            finalHash: 'sha256:fakehash',
            mode: a.mode,
            component: a.component,
            subComponent: a.subComponent,
            hostOs: a.hostOs,
            hostArch: a.hostArch,
            targetAbi: a.targetAbi,
            buildMode: a.buildMode,
            isRequired: a.isRequired,
            isDebugSymbol: a.isDebugSymbol,
            normalization: a.normalization,
            chunks: a.chunks,
            blob: a.blob,
          );
        }
        return a;
      }).toList();
      final mutatedManifest = ReleaseManifest(
        manifestVersion: origManifest.manifestVersion,
        releaseId: origManifest.releaseId,
        totalUncompressedSize: origManifest.totalUncompressedSize,
        artifacts: mutatedArtifacts,
        dictHash: origManifest.dictHash,
        dictSize: origManifest.dictSize,
        packUrl: origManifest.packUrl,
        dictOffset: origManifest.dictOffset,
        dictLength: origManifest.dictLength,
      );
      ManifestConverter.save(mutatedManifest, manifestPath);

      // 4. Client imports manifest and fetches chunks
      final clientCasDbPath = p.join(clientDir.path, 'cas_mismatch.db');
      final clientDb = ClientCasDb.open(clientCasDbPath, tracer: tracer);
      clientDb.importManifestDb(manifestPath);

      for (final mc in clientDb.getMissingChunks('1.0.0')) {
        final chunkData = ciCasPool.getChunk(mc.hashHex);
        expect(chunkData, isNotNull);
        clientDb.putChunk(mc.hashBlob, chunkData!);
      }

      // 5. Reconstruct without allowArchiveSizeMismatch -> fails
      final reportStrict = await clientDb.reconstructVersion(
        '1.0.0',
        clientInstallDir,
        allowArchiveSizeMismatch: false,
      );
      expect(reportStrict.isSuccess, isFalse);
      expect(
        reportStrict.errors.first,
        contains('Size mismatch on bundle.jar'),
      );

      // 6. Reconstruct with allowArchiveSizeMismatch -> succeeds because member contents match!
      final reportRelaxed = await clientDb.reconstructVersion(
        '1.0.0',
        clientInstallDir,
        allowArchiveSizeMismatch: true,
      );
      expect(reportRelaxed.isSuccess, isTrue);

      final reconstructedFile = File(
        p.join(clientInstallDir.path, 'bundle.jar'),
      );
      expect(reconstructedFile.existsSync(), isTrue);

      // Verify member contents are identical
      final unrolled = ArchiveUtil.unrollArchive(
        reconstructedFile.readAsBytesSync(),
      );
      expect(unrolled.length, equals(2));
      expect(unrolled[0].name, equals('data.txt'));
      expect(String.fromCharCodes(unrolled[0].data), equals('hello world'));

      clientDb.dispose();
    });

    test('SampleReleaseGenerator.normalizeArchivesInDirectory recreates archives deterministically in place', () {
      final sampleDir = Directory(p.join(tempDir.path, 'sample_norm'))
        ..createSync();
      final rawEntries = [
        ArchiveEntry(
          name: 'b.txt',
          data: Uint8List.fromList('b'.codeUnits),
          lastModTime: 100,
        ),
        ArchiveEntry(
          name: 'a.txt',
          data: Uint8List.fromList('a'.codeUnits),
          lastModTime: 200,
        ),
      ];
      final nonDeterministicZip = ArchiveUtil.createDeterministicZip(
        rawEntries,
      );

      final targetJar = File(p.join(sampleDir.path, 'test.jar'))
        ..writeAsBytesSync(nonDeterministicZip);

      final count = SampleReleaseGenerator.normalizeArchivesInDirectory(
        sampleDir,
      );
      expect(count, equals(1));
      expect(targetJar.existsSync(), isTrue);

      final unrolled = ArchiveUtil.unrollArchive(targetJar.readAsBytesSync());
      expect(unrolled.length, equals(2));
      expect(unrolled[0].name, equals('a.txt'));
      expect(unrolled[1].name, equals('b.txt'));
    });

    test('Ingesting un-normalized raw third-party archive records normalized size/hash and strictly reconstructs cleanly', () async {
      final releaseDir = Directory(p.join(tempDir.path, 'unnorm_release'))
        ..createSync();
      final clientInstallDir = Directory(p.join(tempDir.path, 'unnorm_client'))
        ..createSync();
      final outputDir = Directory(p.join(tempDir.path, 'unnorm_out'))
        ..createSync();

      // Create an un-normalized zip using ZLib level 1 (different size/hash than level 9)
      final member1 = 'ClassA.class';
      final member1Bytes = Uint8List.fromList(
        List.generate(2000, (i) => (i % 26) + 65),
      );
      final member2 = 'ClassB.class';
      final member2Bytes = Uint8List.fromList(
        List.generate(3000, (i) => (i % 26) + 97),
      );

      final rawZip = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(name: member1, data: member1Bytes),
        ArchiveEntry(name: member2, data: member2Bytes),
      ], level: 1); // Deliberately level 1 (non-normalized)

      final jarFile = File(p.join(releaseDir.path, 'bundle.jar'))
        ..writeAsBytesSync(rawZip);
      expect(jarFile.existsSync(), isTrue);

      // Build release manifest
      final manifestPath = p.join(outputDir.path, 'manifest.db');
      final ciBuilder = CiManifestBuilder(casPool: ciCasPool, tracer: tracer);
      await ciBuilder.buildManifest(
        sourceDir: releaseDir,
        version: '1.0.0',
        outputDbPath: manifestPath,
      );

      // Client imports manifest and fetches chunks
      final clientDbPath = p.join(clientDir.path, 'cas_unnorm.db');
      final clientDb = ClientCasDb.open(clientDbPath, tracer: tracer);
      clientDb.importManifestDb(manifestPath);

      for (final mc in clientDb.getMissingChunks('1.0.0')) {
        final chunkData = ciCasPool.getChunk(mc.hashHex);
        expect(chunkData, isNotNull);
        clientDb.putChunk(mc.hashBlob, chunkData!);
      }

      // Reconstruct strictly without allowArchiveSizeMismatch
      final reportStrict = await clientDb.reconstructVersion(
        '1.0.0',
        clientInstallDir,
        allowArchiveSizeMismatch: false, // Strict mode MUST succeed now!
      );

      expect(reportStrict.isSuccess, isTrue);
      final reconstructed = File(p.join(clientInstallDir.path, 'bundle.jar'));
      expect(reconstructed.existsSync(), isTrue);

      // Verify member contents in reconstructed file
      final unrolled = ArchiveUtil.unrollArchive(
        reconstructed.readAsBytesSync(),
      );
      expect(unrolled.length, equals(2));
      expect(unrolled[0].name, equals(member1));
      expect(unrolled[0].data, equals(member1Bytes));
      expect(unrolled[1].name, equals(member2));
      expect(unrolled[1].data, equals(member2Bytes));

      clientDb.dispose();
    });
  });
}
