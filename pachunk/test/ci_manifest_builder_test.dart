import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/ci/manifest_pipeline_core.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/tracing.dart';
import 'package:pachunk/common/ingest_worker_pool.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/profiles/flutter/flutter_profile.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';

void main() {
  group('CiManifestBuilder', () {
    late Directory tempDir;
    late Directory sourceDir;
    late Directory casDir;
    late Directory blobDir;
    late Directory refsDir;
    late CasPool casPool;
    late TraceRecorder tracer;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('ci_manifest_test_');
      sourceDir = Directory(p.join(tempDir.path, 'sdk_3.44.9'))
        ..createSync(recursive: true);
      casDir = Directory(p.join(tempDir.path, 'cas_pool'))
        ..createSync(recursive: true);
      blobDir = Directory(p.join(tempDir.path, 'blobs'))
        ..createSync(recursive: true);
      refsDir = Directory(p.join(tempDir.path, 'refs'))
        ..createSync(recursive: true);
      casPool = CasPool(casDir);
      tracer = TraceRecorder(recordMetadata: false);
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Scans SDK directory and builds complete FlatBuffer manifest with Tri-Path routing', () async {
      // 1. Setup sample files representing all 3 routes:
      // Route 2: CDC
      final dillFile = File(
        p.join(sourceDir.path, 'bin', 'cache', 'kernel_blob.dill'),
      )..parent.createSync(recursive: true);
      dillFile.writeAsBytesSync(
        Uint8List.fromList(List.generate(65536, (i) => (i * 17) & 0xFF)),
      );

      final txtFile = File(p.join(sourceDir.path, 'version.txt'));
      txtFile.writeAsStringSync('3.44.9-flutter');

      // Empty file edge case
      final emptyFile = File(p.join(sourceDir.path, 'empty.marker'));
      emptyFile.writeAsBytesSync(Uint8List(0));

      // Route 3: Blob (.pdb)
      final pdbFile = File(
        p.join(sourceDir.path, 'bin', 'cache', 'flutter.pdb'),
      )..parent.createSync(recursive: true);
      pdbFile.writeAsBytesSync(
        Uint8List.fromList(List.generate(32768, (i) => (i * 31) & 0xFF)),
      );

      // Route 1: Normalized CDC (.dll)
      final dllDest = File(
        p.join(sourceDir.path, 'bin', 'cache', 'flutter_windows.dll'),
      );
      dllDest.writeAsBytesSync(
        SampleReleaseGenerator.createSyntheticPe32Plus(variant: 9),
      );

      // 2. Build manifest database
      final dbPath = p.join(tempDir.path, 'manifest_3.44.9.db');
      final builder = CiManifestBuilder(
        casPool: casPool,
        blobDir: blobDir,
        refsDir: refsDir,
        tracer: tracer,
      );

      final result = await builder.buildManifest(
        sourceDir: sourceDir,
        version: '3.44.9',
        outputDbPath: dbPath,
      );

      expect(result.version, equals('3.44.9'));
      expect(result.totalFiles, greaterThanOrEqualTo(3));
      expect(File(dbPath).existsSync(), isTrue);

      // 3. Inspect generated FlatBuffer manifest
      final manifest = ManifestConverter.load(dbPath);
      final artifacts = manifest.artifacts;
      expect(artifacts, isNotEmpty);

      final dillArt = artifacts.firstWhere(
        (a) => a.path == 'bin/cache/kernel_blob.dill',
      );
      expect(dillArt.routingType, equals('cdc'));
      expect(dillArt.finalSize, equals(65536));
      expect(dillArt.finalHash, startsWith('sha256:'));

      final pdbArt = artifacts.firstWhere(
        (a) => a.path == 'bin/cache/flutter.pdb',
      );
      expect(pdbArt.routingType, equals('blob'));
      expect(pdbArt.finalSize, equals(32768));

      // Check chunks for CDC file
      final dillChunks = dillArt.chunks;
      expect(dillChunks, isNotNull);
      expect(dillChunks, isNotEmpty);
      for (final c in dillChunks!) {
        expect(c.size, greaterThan(0));
        // Verify present in CAS pool
        expect(casPool.hasChunk(c.hash), isTrue);
      }

      // Check blob metadata for Blob file
      final pdbMeta = pdbArt.blob;
      expect(pdbMeta, isNotNull);
      expect(pdbMeta!.compressionAlgorithm, equals('zstd-9'));
      expect(pdbMeta.blobHash, startsWith('xxh128:'));

      // Check Normalized CDC for synthetic PE32+ DLL
      final dllArt = artifacts.firstWhere(
        (a) => a.path == 'bin/cache/flutter_windows.dll',
      );
      expect(dllArt.routingType, equals('normalized_cdc'));

      final dllMeta = dllArt.normalization;
      expect(dllMeta, isNotNull);
      expect(dllMeta!.engine, equals('zucchini-pe-x64'));
      expect(dllMeta.skeletonHash, startsWith('sha256:'));
      expect(dllMeta.refsHash, startsWith('xxh128:'));

      // Check tracing recorded build events
      expect(tracer.events.any((e) => e.name == 'build_manifest'), isTrue);
      expect(tracer.events.any((e) => e.name == 'scan_files'), isTrue);
    });

    test('Multi-isolate bit-exact reproducibility across concurrency 1, 2, 4, and 8', () async {
      // Create an SDK dataset with diverse file types (CDC, archives, blobs, small text)
      final testSdkDir = Directory(p.join(tempDir.path, 'repro_sdk'))
        ..createSync(recursive: true);

      // 1. Multiple CDC dill files
      for (int i = 0; i < 5; i++) {
        final file = File(p.join(testSdkDir.path, 'pkg_$i', 'lib.dill'))
          ..parent.createSync(recursive: true);
        file.writeAsBytesSync(
          Uint8List.fromList(
            List.generate(30000 + i * 5000, (idx) => (idx * 37 + i * 13) % 256),
          ),
        );
      }

      // 2. Archive container with deterministic internal files
      final jarFile = File(
        p.join(testSdkDir.path, 'bin', 'cache', 'artifacts.jar'),
      )..parent.createSync(recursive: true);
      jarFile.writeAsBytesSync(
        ArchiveUtil.createDeterministicZip([
          ArchiveEntry(
            name: 'classes.dex',
            data: Uint8List.fromList(
              List.generate(20000, (i) => (i * 7) % 256),
            ),
          ),
          ArchiveEntry(
            name: 'lib/app.dart',
            data: Uint8List.fromList(
              'void main() => print("deterministic");'.codeUnits,
            ),
          ),
        ]),
      );

      // 3. Blob symbols
      final pdbFile = File(
        p.join(testSdkDir.path, 'bin', 'cache', 'symbols.pdb'),
      )..parent.createSync(recursive: true);
      pdbFile.writeAsBytesSync(
        Uint8List.fromList(List.generate(25000, (i) => (i * 53) % 256)),
      );

      // 4. Text and empty file
      File(p.join(testSdkDir.path, 'version')).writeAsStringSync('3.44.9');
      File(p.join(testSdkDir.path, 'empty.txt')).writeAsBytesSync(Uint8List(0));

      final outputs =
          <
            int,
            ({
              String dbPath,
              String packPath,
              String packSha256,
              CiManifestBuildResult result,
            })
          >{};

      for (final c in [1, 2, 4, 8]) {
        final runDbPath = p.join(tempDir.path, 'repro_c$c.db');
        final runPackPath = p.join(tempDir.path, 'repro_c$c.pack');
        final runCasDir = Directory(p.join(tempDir.path, 'cas_c$c'))
          ..createSync(recursive: true);
        final runCasPool = CasPool(runCasDir);

        final builder = CiManifestBuilder(casPool: runCasPool, concurrency: c);

        final res = await builder.buildManifest(
          sourceDir: testSdkDir,
          version: '3.44.9',
          outputDbPath: runDbPath,
          outputPackPath: runPackPath,
        );

        final packBytes = File(runPackPath).readAsBytesSync();
        final packSha256 = sha256.convert(packBytes).toString();

        outputs[c] = (
          dbPath: runDbPath,
          packPath: runPackPath,
          packSha256: packSha256,
          result: res,
        );
      }

      // Compare all concurrency runs against concurrency = 1 (baseline)
      final baseline = outputs[1]!;

      for (final c in [2, 4, 8]) {
        final current = outputs[c]!;

        expect(
          current.result.totalFiles,
          equals(baseline.result.totalFiles),
          reason: 'Total files mismatch on concurrency $c',
        );
        expect(
          current.result.totalUncompressedBytes,
          equals(baseline.result.totalUncompressedBytes),
          reason: 'Total uncompressed bytes mismatch on concurrency $c',
        );
        expect(
          current.result.totalChunks,
          equals(baseline.result.totalChunks),
          reason: 'Total chunks mismatch on concurrency $c',
        );
        expect(
          current.result.uniqueChunks,
          equals(baseline.result.uniqueChunks),
          reason: 'Unique chunks mismatch on concurrency $c',
        );
        expect(
          current.result.normalizedCdcCount,
          equals(baseline.result.normalizedCdcCount),
          reason: 'Normalized CDC count mismatch on concurrency $c',
        );
        expect(
          current.result.directCdcCount,
          equals(baseline.result.directCdcCount),
          reason: 'Direct CDC count mismatch on concurrency $c',
        );
        expect(
          current.result.blobCount,
          equals(baseline.result.blobCount),
          reason: 'Blob count mismatch on concurrency $c',
        );

        // Bit-exact packfile verification across worker core counts
        expect(
          current.packSha256,
          equals(baseline.packSha256),
          reason: 'Packfile SHA-256 mismatch between c=1 and c=$c',
        );

        // Verify manifest artifacts bit-exact ordering
        final baseArtifacts = baseline.result.manifest.artifacts;
        final currArtifacts = current.result.manifest.artifacts;
        expect(currArtifacts.length, equals(baseArtifacts.length));
        for (int i = 0; i < baseArtifacts.length; i++) {
          expect(currArtifacts[i].path, equals(baseArtifacts[i].path));
          expect(
            currArtifacts[i].routingType,
            equals(baseArtifacts[i].routingType),
          );
          expect(
            currArtifacts[i].finalSize,
            equals(baseArtifacts[i].finalSize),
          );
          expect(
            currArtifacts[i].finalHash,
            equals(baseArtifacts[i].finalHash),
          );
        }
      }
    });

    test('Parallel chunk deduplication across multi-isolate workers', () async {
      final dupSdkDir = Directory(p.join(tempDir.path, 'dup_sdk'))
        ..createSync(recursive: true);

      // Create 8 files with repeated, shared identical content chunks
      final sharedBytes = Uint8List.fromList(
        List.generate(65536, (i) => (i * 19) % 256),
      );

      for (int i = 0; i < 8; i++) {
        final f = File(p.join(dupSdkDir.path, 'shared_$i.dill'));
        f.writeAsBytesSync(sharedBytes);
      }

      final dbPath = p.join(tempDir.path, 'manifest_dup.db');
      final packPath = p.join(tempDir.path, 'manifest_dup.pack');

      final builder = CiManifestBuilder(casPool: casPool, concurrency: 4);

      final result = await builder.buildManifest(
        sourceDir: dupSdkDir,
        version: '1.0.0',
        outputDbPath: dbPath,
        outputPackPath: packPath,
      );

      expect(result.totalFiles, equals(8));
      // All 8 files share identical chunks, so uniqueChunks should equal chunks for 1 file (+ 1 dict)
      expect(result.uniqueChunks, lessThan(result.totalChunks));
      expect(File(packPath).existsSync(), isTrue);

      // Inspect packfile header to verify deduplication in pack TOC
      final header = PackfileReader.readHeaderFromFileSync(File(packPath));
      expect(header.entryCount, equals(result.uniqueChunks));
    });

    test('Perfetto trace integration records parallel ingestion and chunk compression events', () async {
      final traceSdkDir = Directory(p.join(tempDir.path, 'trace_sdk'))
        ..createSync(recursive: true);

      for (int i = 0; i < 4; i++) {
        final f = File(p.join(traceSdkDir.path, 'file_$i.dill'));
        f.writeAsBytesSync(
          Uint8List.fromList(List.generate(16384, (idx) => (idx + i) % 256)),
        );
      }

      final dbPath = p.join(tempDir.path, 'manifest_trace.db');
      final packPath = p.join(tempDir.path, 'manifest_trace.pack');
      final rec = TraceRecorder(recordMetadata: false);

      final builder = CiManifestBuilder(
        casPool: casPool,
        tracer: rec,
        concurrency: 4,
      );

      final result = await builder.buildManifest(
        sourceDir: traceSdkDir,
        version: '1.0.0',
        outputDbPath: dbPath,
        outputPackPath: packPath,
      );

      expect(result.totalFiles, equals(4));

      final eventNames = rec.events.map((e) => e.name).toSet();
      expect(eventNames, contains('build_manifest'));
      expect(eventNames, contains('scan_files'));
      expect(eventNames, contains('parallel_file_ingestion'));
      expect(eventNames, contains('train_zstd_dict'));
      expect(eventNames, contains('parallel_chunk_compression'));
      expect(eventNames, contains('write_packfile'));
    });

    test('TriPathDispatcher compressZstd and decompressZstd roundtrip with gzip fallback', () {
      final sample = Uint8List.fromList(List.generate(50000, (i) => (i % 256)));
      final compressed = TriPathDispatcher.compressZstd(sample);
      expect(compressed.length, lessThan(sample.length));

      final decompressed = TriPathDispatcher.decompressZstd(compressed);
      expect(decompressed, equals(sample));

      // Test empty input
      final empty = Uint8List(0);
      expect(TriPathDispatcher.compressZstd(empty), isEmpty);
      expect(TriPathDispatcher.decompressZstd(empty), isEmpty);
    });

    test(
      'Empty directory ingestion produces valid empty manifest and packfile',
      () async {
        final emptySdkDir = Directory(p.join(tempDir.path, 'empty_sdk'))
          ..createSync(recursive: true);

        final dbPath = p.join(tempDir.path, 'manifest_empty.db');
        final packPath = p.join(tempDir.path, 'manifest_empty.pack');

        final builder = CiManifestBuilder(casPool: casPool, concurrency: 4);

        final result = await builder.buildManifest(
          sourceDir: emptySdkDir,
          version: '0.0.0',
          outputDbPath: dbPath,
          outputPackPath: packPath,
        );

        expect(result.totalFiles, equals(0));
        expect(result.totalUncompressedBytes, equals(0));
        expect(result.totalChunks, equals(0));
        expect(result.uniqueChunks, equals(0));
        expect(File(dbPath).existsSync(), isTrue);
        expect(File(packPath).existsSync(), isTrue);

        final manifest = ManifestConverter.load(dbPath);
        expect(manifest.artifacts, isEmpty);
        expect(manifest.releaseId, equals('0.0.0'));
      },
    );

    test('Unsorted internal archive entries produce bit-exact deterministic outputs across worker counts', () async {
      final unsortedSdkDir = Directory(p.join(tempDir.path, 'unsorted_sdk'))
        ..createSync(recursive: true);

      // Create an archive with deliberately reversed/unsorted entries
      final archiveFile = File(p.join(unsortedSdkDir.path, 'bundle.jar'));
      archiveFile.writeAsBytesSync(
        ArchiveUtil.createDeterministicZip([
          ArchiveEntry(
            name: 'z_last_file.txt',
            data: Uint8List.fromList('last'.codeUnits),
          ),
          ArchiveEntry(
            name: 'm_middle_file.txt',
            data: Uint8List.fromList('middle'.codeUnits),
          ),
          ArchiveEntry(
            name: 'a_first_file.txt',
            data: Uint8List.fromList('first'.codeUnits),
          ),
        ]),
      );

      final packHashes = <int, String>{};

      for (final c in [1, 2, 4]) {
        final dbPath = p.join(tempDir.path, 'manifest_unsorted_c$c.db');
        final packPath = p.join(tempDir.path, 'manifest_unsorted_c$c.pack');
        final runCasDir = Directory(p.join(tempDir.path, 'cas_unsorted_c$c'))
          ..createSync(recursive: true);

        final builder = CiManifestBuilder(
          casPool: CasPool(runCasDir),
          concurrency: c,
        );

        final res = await builder.buildManifest(
          sourceDir: unsortedSdkDir,
          version: '1.0.0',
          outputDbPath: dbPath,
          outputPackPath: packPath,
        );

        expect(res.totalFiles, equals(1));
        expect(
          res.manifest.artifacts.length,
          equals(4),
        ); // 1 archive + 3 members

        // Verify member artifacts are in sorted order
        expect(res.manifest.artifacts[0].path, equals('bundle.jar'));
        expect(
          res.manifest.artifacts[1].path,
          equals('bundle.jar\x1Fa_first_file.txt'),
        );
        expect(
          res.manifest.artifacts[2].path,
          equals('bundle.jar\x1Fm_middle_file.txt'),
        );
        expect(
          res.manifest.artifacts[3].path,
          equals('bundle.jar\x1Fz_last_file.txt'),
        );

        final packBytes = File(packPath).readAsBytesSync();
        packHashes[c] = sha256.convert(packBytes).toString();
      }

      // Concurrency 2 and 4 must match baseline concurrency 1 bit-for-bit
      expect(packHashes[2], equals(packHashes[1]));
      expect(packHashes[4], equals(packHashes[1]));
    });

    test(
      'Multi-isolate build throughput test with diverse multi-file workload',
      () async {
        final benchSdkDir = Directory(p.join(tempDir.path, 'bench_sdk'))
          ..createSync(recursive: true);

        // Create 12 files of various sizes (10 KB to 120 KB)
        for (int i = 0; i < 12; i++) {
          final f = File(
            p.join(benchSdkDir.path, 'dir_${i % 3}', 'data_$i.dill'),
          )..parent.createSync(recursive: true);
          f.writeAsBytesSync(
            Uint8List.fromList(
              List.generate(
                10240 + i * 10240,
                (idx) => (idx * 43 + i * 19) % 256,
              ),
            ),
          );
        }

        final dbPath = p.join(tempDir.path, 'manifest_bench.db');
        final packPath = p.join(tempDir.path, 'manifest_bench.pack');

        final builder = CiManifestBuilder(casPool: casPool, concurrency: 4);

        final result = await builder.buildManifest(
          sourceDir: benchSdkDir,
          version: '2.0.0',
          outputDbPath: dbPath,
          outputPackPath: packPath,
        );

        expect(result.totalFiles, equals(12));
        expect(result.totalChunks, greaterThan(10));
        expect(File(dbPath).existsSync(), isTrue);
        expect(File(packPath).existsSync(), isTrue);
        expect(result.duration.inMilliseconds, greaterThan(0));
      },
    );

    test('CompressionLevel and IngestStrategy enum definitions and CLI string parser', () {
      expect(CompressionLevel.fast.zstdLevel, equals(9));
      expect(CompressionLevel.fast.libdeflateLevel, equals(6));
      expect(CompressionLevel.balanced.zstdLevel, equals(15));
      expect(CompressionLevel.balanced.libdeflateLevel, equals(9));
      expect(CompressionLevel.ultra.zstdLevel, equals(22));
      expect(CompressionLevel.ultra.libdeflateLevel, equals(12));

      expect(
        CompressionLevel.fromString('fast'),
        equals(CompressionLevel.fast),
      );
      expect(
        CompressionLevel.fromString('FAST'),
        equals(CompressionLevel.fast),
      );
      expect(
        CompressionLevel.fromString('head'),
        equals(CompressionLevel.fast),
      );
      expect(
        CompressionLevel.fromString('balanced'),
        equals(CompressionLevel.balanced),
      );
      expect(
        CompressionLevel.fromString('release'),
        equals(CompressionLevel.balanced),
      );
      expect(
        CompressionLevel.fromString('ultra'),
        equals(CompressionLevel.ultra),
      );
      expect(
        CompressionLevel.fromString('release-ultra'),
        equals(CompressionLevel.ultra),
      );
      expect(
        CompressionLevel.fromString('RELEASE_ULTRA'),
        equals(CompressionLevel.ultra),
      );

      // IngestStrategy tests
      expect(IngestStrategy.sealed.name, equals('sealed'));
      expect(IngestStrategy.head.name, equals('head'));
      expect(
        IngestStrategy.fromString('sealed'),
        equals(IngestStrategy.sealed),
      );
      expect(
        IngestStrategy.fromString('SEALED'),
        equals(IngestStrategy.sealed),
      );
      expect(IngestStrategy.fromString('head'), equals(IngestStrategy.head));
      expect(IngestStrategy.fromString('HEAD'), equals(IngestStrategy.head));
      expect(IngestStrategy.fromString(null), equals(IngestStrategy.sealed));
    });

    test('CiManifestBuilder builds release across HEAD, RELEASE, and RELEASE-ULTRA modes', () async {
      final sampleSdk = Directory(p.join(tempDir.path, 'sample_sdk'))
        ..createSync(recursive: true);

      final sampleFile = File(p.join(sampleSdk.path, 'engine.dill'));
      sampleFile.writeAsBytesSync(
        Uint8List.fromList(List.generate(32768, (i) => (i * 37) % 256)),
      );

      for (final level in [
        CompressionLevel.fast,
        CompressionLevel.balanced,
        CompressionLevel.ultra,
      ]) {
        final dbPath = p.join(tempDir.path, 'manifest_${level.name}.db');
        final packPath = p.join(tempDir.path, 'manifest_${level.name}.pack');

        final builder = CiManifestBuilder(
          casPool: casPool,
          concurrency: 2,
          compression: level,
        );

        final result = await builder.buildManifest(
          sourceDir: sampleSdk,
          version: '3.45.0-${level.name}',
          outputDbPath: dbPath,
          outputPackPath: packPath,
        );

        expect(result.totalFiles, equals(1));
        expect(File(dbPath).existsSync(), isTrue);
        expect(File(packPath).existsSync(), isTrue);
        expect(result.packBytes, greaterThan(0));
      }
    });

    test('FastCover training with accel=10 produces valid dictionary', () {
      final samples = List.generate(
        20,
        (idx) => Uint8List.fromList(
          List.generate(1024, (i) => ((idx * 17) + (i % 64)) % 256),
        ),
      );

      final dict = TriPathDispatcher.trainZstdDictionary(
        samples,
        accel: 10,
        f: 20,
        d: 8,
        k: 200,
        compressionLevel: 9,
      );

      expect(dict.isNotEmpty, isTrue);
      expect(dict.length, lessThanOrEqualTo(112640));
    });

    test(
      'synthesizeDartSdkUrls generates URLs for all 7 host configurations',
      () {
        final urls = FlutterIngestHooks.synthesizeDartSdkUrls(
          dartSdkVersion: '3.7.0-290.0.dev',
        );

        expect(urls.length, equals(7));
        expect(
          urls[(hostOs: 'macos', hostArch: 'x64')],
          contains('dartsdk-macos-x64-release.zip'),
        );
        expect(
          urls[(hostOs: 'macos', hostArch: 'arm64')],
          contains('dartsdk-macos-arm64-release.zip'),
        );
        expect(
          urls[(hostOs: 'linux', hostArch: 'x64')],
          contains('dartsdk-linux-x64-release.zip'),
        );
        expect(
          urls[(hostOs: 'linux', hostArch: 'arm64')],
          contains('dartsdk-linux-arm64-release.zip'),
        );
        expect(
          urls[(hostOs: 'linux', hostArch: 'riscv64')],
          contains('dartsdk-linux-riscv64-release.zip'),
        );
        expect(
          urls[(hostOs: 'windows', hostArch: 'x64')],
          contains('dartsdk-windows-x64-release.zip'),
        );
        expect(
          urls[(hostOs: 'windows', hostArch: 'arm64')],
          contains('dartsdk-windows-arm64-release.zip'),
        );
      },
    );

    test('synthesizeEngineArtifactUrls generates URLs for host platforms', () {
      final urls = FlutterIngestHooks.synthesizeEngineArtifactUrls(
        engineRevision: 'abc123456789',
      );

      expect(urls.length, equals(6));
      expect(
        urls[(hostOs: 'linux', hostArch: 'x64')],
        equals(
          'https://storage.googleapis.com/flutter_infra_release/flutter/abc123456789/linux-x64/artifacts.zip',
        ),
      );
    });

    test('FlutterIngestHooks resolves engineRevision from engine_stamp.json content_hash', () async {
      File(p.join(sourceDir.path, 'bin', 'cache', 'engine_stamp.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          '{"git_revision": "rev12345", "content_hash": "hashcbf4877"}',
        );

      final meta = await FlutterIngestHooks.extractOrGenerateVersionMetadata(
        sourceDir,
        '3.44.9',
      );

      expect(meta['engineRevision'], equals('rev12345'));
    });

    test('extractOrGenerateVersionMetadata falls back to bin/internal/dart-sdk.version', () async {
      final internalVer = File(
        p.join(sourceDir.path, 'bin', 'internal', 'dart-sdk.version'),
      )..parent.createSync(recursive: true);
      internalVer.writeAsStringSync('3.8.0-123.0.dev\n');

      final meta = await FlutterIngestHooks.extractOrGenerateVersionMetadata(
        sourceDir,
        '3.47.1',
      );

      expect(meta['dartSdkVersion'], equals('3.8.0-123.0.dev'));
    });

    test('flutter_tools.dill is omitted for IngestStrategy.head and synthesized for IngestStrategy.sealed', () async {
      // Setup minimal framework with flutter_tools dart file
      final toolsFile = File(
        p.join(
          sourceDir.path,
          'packages',
          'flutter_tools',
          'bin',
          'flutter_tools.dart',
        ),
      )..parent.createSync(recursive: true);
      toolsFile.writeAsStringSync('void main() {}');

      // Sealed build with trim: true
      final sealedDbPath = p.join(tempDir.path, 'sealed.db');
      final builderSealed = CiManifestBuilder(
        casPool: casPool,
        strategy: IngestStrategy.sealed,
        trim: true,
      );
      await builderSealed.buildManifest(
        sourceDir: sourceDir,
        version: '3.47.1',
        outputDbPath: sealedDbPath,
        strategy: IngestStrategy.sealed,
        trim: true,
      );
      final sealedManifest = ManifestConverter.load(sealedDbPath);
      expect(
        sealedManifest.artifacts.any(
          (a) => a.path == 'bin/cache/flutter_tools.dill',
        ),
        isTrue,
      );

      // Head build with trim: true
      final headDbPath = p.join(tempDir.path, 'head.db');
      final builderHead = CiManifestBuilder(
        casPool: casPool,
        strategy: IngestStrategy.head,
        trim: true,
      );
      await builderHead.buildManifest(
        sourceDir: sourceDir,
        version: '3.47.1',
        outputDbPath: headDbPath,
        strategy: IngestStrategy.head,
        trim: true,
      );
      final headManifest = ManifestConverter.load(headDbPath);
      expect(
        headManifest.artifacts.any(
          (a) => a.path == 'bin/cache/flutter_tools.dill',
        ),
        isFalse,
      );
    });

    test('scanEntities filters temporary artifacts (.tmp_, .pack, .fast_cache.json) under bin/cache in git repo', () {
      // Initialize git in sourceDir
      Process.runSync('git', [
        'init',
        '-b',
        'master',
      ], workingDirectory: sourceDir.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'test@flutter.dev',
      ], workingDirectory: sourceDir.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'Flutter Test',
      ], workingDirectory: sourceDir.path);

      File(p.join(sourceDir.path, 'lib.dart'))
          .writeAsStringSync('void f() {}\n');
      Process.runSync('git', ['add', '.'], workingDirectory: sourceDir.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'init',
      ], workingDirectory: sourceDir.path);

      // Add valid cache file and garbage cache files
      File(p.join(sourceDir.path, 'bin', 'cache', 'engine.stamp'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('rev123\n');
      File(p.join(sourceDir.path, 'bin', 'cache', '.tmp_junk'))
        ..writeAsStringSync('temp\n');
      File(p.join(sourceDir.path, 'bin', 'cache', 'test.pack'))
        ..writeAsStringSync('pack\n');
      File(p.join(sourceDir.path, 'bin', 'cache', '.fast_cache.json'))
        ..writeAsStringSync('cache\n');
      File(p.join(sourceDir.path, 'bin', 'cache', '.source_packages.json'))
        ..writeAsStringSync('{"linux-x64/artifacts.zip": 30723276}\n');

      final builder = CiManifestBuilder(casPool: casPool);
      final entities = builder.scanEntities(sourceDir, trim: false);
      final paths = entities
          .map(
            (e) =>
                p.relative(e.path, from: sourceDir.path).replaceAll('\\', '/'),
          )
          .toList();

      expect(paths, contains('bin/cache/engine.stamp'));
      expect(paths, isNot(contains('bin/cache/.tmp_junk')));
      expect(paths, isNot(contains('bin/cache/test.pack')));
      expect(paths, isNot(contains('bin/cache/.fast_cache.json')));
      expect(paths, isNot(contains('bin/cache/.source_packages.json')));
    });

    test('buildManifest handles sparse fileIndex when symlinks and directories precede files across parallel workers', () async {
      // Create symlinks and empty directories that sort before regular files so
      // that FileIngestJob.fileIndex >= jobs.length when processed in parallel.
      Directory(p.join(sourceDir.path, 'a_empty_dir_1'))
          .createSync(recursive: true);
      Directory(p.join(sourceDir.path, 'a_empty_dir_2'))
          .createSync(recursive: true);
      Link(p.join(sourceDir.path, 'a_symlink_1')).createSync('z_file_1.txt');
      Link(p.join(sourceDir.path, 'a_symlink_2')).createSync('z_file_2.txt');

      File(p.join(sourceDir.path, 'bin', 'cache', '.source_packages.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{"linux-x64/artifacts.zip": 30723276}\n');
      File(
          p.join(
            sourceDir.path,
            'bin',
            'cache',
            'artifacts',
            'engine',
            'linux-x64',
            'flutter_tester',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(Uint8List.fromList(List.filled(4096, 0x42)));
      File(p.join(sourceDir.path, 'z_file_1.txt'))
          .writeAsStringSync('first trailing file\n');
      File(p.join(sourceDir.path, 'z_file_2.txt'))
          .writeAsStringSync('second trailing file\n');

      final dbPath = p.join(tempDir.path, 'sparse_manifest.fb');
      final packPath = p.join(tempDir.path, 'sparse_manifest.pack');

      final builder = CiManifestBuilder(
        casPool: casPool,
        concurrency: 2,
        trim: false,
      );

      final result = await builder.buildManifest(
        sourceDir: sourceDir,
        version: '3.47.4',
        outputDbPath: dbPath,
        outputPackPath: packPath,
      );

      expect(result.totalFiles, greaterThanOrEqualTo(5));
      final fbManifest = ManifestConverter.load(dbPath);
      final artifactPaths = fbManifest.artifacts.map((a) => a.path).toSet();

      expect(artifactPaths, contains('a_symlink_1'));
      expect(artifactPaths, contains('a_symlink_2'));
      expect(artifactPaths, contains('z_file_1.txt'));
      expect(artifactPaths, contains('z_file_2.txt'));
      expect(
        artifactPaths,
        contains('bin/cache/artifacts/engine/linux-x64/flutter_tester'),
      );
      expect(artifactPaths, isNot(contains('bin/cache/.source_packages.json')));

      final packHeader = PackfileReader.parseHeader(
        File(packPath).readAsBytesSync(),
      );
      expect(
        packHeader.sourcePackages.any(
          (pkg) =>
              pkg.name == 'linux-x64/artifacts.zip' &&
              pkg.wireBytes == 30723276,
        ),
        isTrue,
      );
    });

    test('ManifestPipelineCore.createSymlinkPayload uses canonical 0xA1FF mode and UTF-8 byte length', () {
      const target = 'Versions/Current/FlutterMacOS_π';
      final payload = ManifestPipelineCore.createSymlinkPayload(
        path: 'bin/cache/FlutterMacOS.framework/FlutterMacOS',
        target: target,
        tag: const (
          component: 'engine',
          subComponent: 'macos',
          hostOs: 'macos',
          hostArch: 'arm64',
          targetAbi: 'macos-arm64',
          buildMode: 'release',
          isRequired: false,
          isDebugSymbol: false,
        ),
      );
      expect(payload.mode, equals(0xA1FF));
      expect(payload.finalSize, equals(utf8.encode(target).length));
      expect(payload.compressedSize, equals(utf8.encode(target).length));
      expect(payload.finalHash, equals('symlink:$target'));
    });

    test('CiManifestBuilder.selectDictionarySampleEntries caps sample count and total bytes', () {
      final largeCorpus = List.generate(
        10000,
        (i) => PackChunkQueueEntry(
          hashBlob: Uint8List(16),
          hashHex: i.toRadixString(16).padLeft(32, '0'),
          size: 8 * 1024, // 8 KiB each -> 80 MiB total if uncapped
        ),
      );
      final sampled = CiManifestBuilder.selectDictionarySampleEntries(
        largeCorpus,
      );
      expect(
        sampled.length,
        lessThanOrEqualTo(CiManifestBuilder.kMaxDictSampleCount),
      );
      final totalSampledBytes = sampled.fold<int>(0, (sum, e) => sum + e.size);
      expect(
        totalSampledBytes,
        lessThanOrEqualTo(CiManifestBuilder.kMaxDictSampleBytes),
      );
    });

    test('CiManifestBuilder.trainDictionaryInWorker fails fast when worker isolate crashes or exits early', () async {
      final samples = [Uint8List.fromList(List.filled(1024, 0x61))];
      await expectLater(
        CiManifestBuilder.trainDictionaryInWorker(
          samples,
          3,
          workerEntryPoint: _crashingDictWorker,
        ),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        CiManifestBuilder.trainDictionaryInWorker(
          samples,
          3,
          workerEntryPoint: _silentExitDictWorker,
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('ManifestPipelineCore.bindArtifactPackOffsets throws StateError on missing chunk in TOC', () {
      final artifacts = [
        ManifestArtifact(
          path: 'bin/flutter',
          routingType: 'cdc',
          finalSize: 128,
          finalHash: 'sha256:00',
          chunks: const [
            ManifestChunk(
              hash: 'xxh128:deadbeefdeadbeefdeadbeefdeadbeef',
              size: 128,
            ),
          ],
        ),
      ];
      expect(
        () => ManifestPipelineCore.bindArtifactPackOffsets(artifacts, const {}),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('missing from new packfile TOC'),
          ),
        ),
      );
    });

    test('End-to-end build and ZeroCasEngine upgrade when B_refs exceeds kRefsCdcThresholdBytes (256 KB)', () async {
      final v1Dir = Directory(p.join(tempDir.path, 'large_refs_v1'))
        ..createSync(recursive: true);
      final v2Dir = Directory(p.join(tempDir.path, 'large_refs_v2'))
        ..createSync(recursive: true);
      final installDir = Directory(p.join(tempDir.path, 'large_refs_install'))
        ..createSync(recursive: true);

      // With codeSize = 384 KiB and callStride = 8, ~49,000 rel32 CALL/JMP
      // instructions are emitted -> B_refs is ~392 KB (> 256 KB threshold).
      final peV1 = SampleReleaseGenerator.createSyntheticPe32Plus(
        variant: 8,
        codeSize: 384 * 1024,
        callStride: 8,
      );
      final peV2 = SampleReleaseGenerator.createSyntheticPe32Plus(
        variant: 9,
        codeSize: 384 * 1024,
        callStride: 8,
      );

      final relDllPath = p.join(
        'bin',
        'cache',
        'artifacts',
        'engine',
        'windows-x64',
        'flutter_windows.dll',
      );
      File(p.join(v1Dir.path, relDllPath))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(peV1);
      File(p.join(v2Dir.path, relDllPath))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(peV2);
      File(p.join(installDir.path, relDllPath))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(peV1);

      final dbV1 = p.join(tempDir.path, 'manifest_large_v1.fb');
      final packV1 = p.join(tempDir.path, 'large_v1.pack');
      final dbV2 = p.join(tempDir.path, 'manifest_large_v2.fb');
      final packV2 = p.join(tempDir.path, 'large_v2.pack');

      final builderV1 = CiManifestBuilder(casPool: casPool, trim: false);
      await builderV1.buildManifest(
        sourceDir: v1Dir,
        version: '1.0.0',
        outputDbPath: dbV1,
        outputPackPath: packV1,
      );

      final casPoolV2 = CasPool(Directory(p.join(tempDir.path, 'cas_v2')));
      final builderV2 = CiManifestBuilder(casPool: casPoolV2, trim: false);
      await builderV2.buildManifest(
        sourceDir: v2Dir,
        version: '2.0.0',
        outputDbPath: dbV2,
        outputPackPath: packV2,
      );

      final manifestV1 = ManifestConverter.load(dbV1);
      final manifestV2 = ManifestConverter.load(dbV2);
      final dllArtV2 = manifestV2.artifacts.singleWhere(
        (a) =>
            a.path ==
            'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll',
      );

      expect(dllArtV2.normalization, isNotNull);
      expect(dllArtV2.normalization!.refsSize, greaterThan(256 * 1024));
      expect(dllArtV2.normalization!.refsChunks, isNotNull);
      expect(dllArtV2.normalization!.refsChunks!.length, greaterThan(1));

      // Monolithic refsHash must NOT be stored in CAS when B_refs > 256 KB
      expect(
        casPoolV2.hasChunk(dllArtV2.normalization!.refsHash),
        isFalse,
        reason:
            'Monolithic compressedRefs should be skipped when B_refs > 256 KB',
      );
      for (final rc in dllArtV2.normalization!.refsChunks!) {
        expect(casPoolV2.hasChunk(rc.hash), isTrue);
        expect(rc.packLength, greaterThan(0));
      }

      // Verify ZeroCasEngine upgrades v1 -> v2 using chunked B_refs
      final engine = ZeroCasEngine();
      final upgradeResult = await engine.upgrade(
        targetDir: installDir,
        sourceManifest: manifestV1,
        targetManifest: manifestV2,
        localPackFile: File(packV2),
      );
      expect(
        upgradeResult.isSuccess,
        isTrue,
        reason: 'Upgrade failed: ${upgradeResult.errors}',
      );
      final upgradedBytes = File(p.join(installDir.path, relDllPath))
          .readAsBytesSync();
      expect(upgradedBytes, equals(peV2));
    });

    test('ManifestPipelineCore.stageBuildPayloadChunks derives 16-byte XXH128 hashBlob for 64-char SHA-256 CAS-staged stream', () {
      final precompressedPayload = TriPathDispatcher.compressZstd(
        Uint8List.fromList('synthetic precompressed stream'.codeUnits),
      );
      final sha256Hex = sha256.convert(precompressedPayload).toString();
      expect(sha256Hex.length, equals(64));

      casPool.putByHash(sha256Hex, precompressedPayload, cacheInMemory: false);

      final uniqueChunkHashes = <String>{};
      final allChunksQueue = <PackChunkQueueEntry>[];
      final payload = ProcessedArtifactPayload(
        path: 'bin/blob_item.bin',
        routingType: 'blob',
        finalSize: 30,
        finalHash: 'sha256:$sha256Hex',
        blobHash: 'sha256:$sha256Hex',
        blobUrl: 'https://cdn.flutter.dev/blobs/1.0.0/bin/blob_item.bin.zstd',
        compressedSize: precompressedPayload.length,
        compressedBlob: null,
        blobStagedInCas: true,
      );

      ManifestPipelineCore.stageBuildPayloadChunks(
        payload: payload,
        relativePath: payload.path,
        casPool: casPool,
        uniqueChunkHashes: uniqueChunkHashes,
        allChunksQueue: allChunksQueue,
        refsDir: null,
        blobDir: null,
        version: '1.0.0',
      );

      expect(allChunksQueue, hasLength(1));
      expect(allChunksQueue.single.hashBlob.length, equals(16));
      expect(
        allChunksQueue.single.hashBlob,
        equals(xxh3_128(precompressedPayload).toBytes()),
      );
    });
  });
}

void _crashingDictWorker(List<dynamic> _) {
  throw StateError('Simulated dictionary worker crash');
}

void _silentExitDictWorker(List<dynamic> _) {
  // Exits without sending a message to resultPort.
}
