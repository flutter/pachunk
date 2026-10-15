import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:path/path.dart' as p;

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/tracing.dart';

void main() {
  group('End-to-End CI & Client Delivery Lifecycle', () {
    late Directory tempDir;
    late Directory ciSrcDirV1;
    late Directory ciSrcDirV2;
    late Directory ciCasDir;
    late Directory clientDir;
    late Directory clientReconstructedDir;
    late CasPool ciCasPool;
    late TraceRecorder tracer;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('e2e_ci_client_');
      ciSrcDirV1 = Directory(p.join(tempDir.path, 'v1_source'))
        ..createSync(recursive: true);
      ciSrcDirV2 = Directory(p.join(tempDir.path, 'v2_source'))
        ..createSync(recursive: true);
      ciCasDir = Directory(p.join(tempDir.path, 'ci_cas_pool'))
        ..createSync(recursive: true);
      clientDir = Directory(p.join(tempDir.path, 'client'))
        ..createSync(recursive: true);
      clientReconstructedDir = Directory(
        p.join(clientDir.path, 'installed_sdk'),
      )..createSync(recursive: true);
      ciCasPool = CasPool(ciCasDir);
      tracer = TraceRecorder(recordMetadata: false);
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Full Release Build, Missing Chunk Download, Bit-Exact Reconstitution, and GC Upgrade', () async {
      // -----------------------------------------------------------------------
      // Step 1: Prepare v1.0.0 SDK directory with diverse assets
      // -----------------------------------------------------------------------
      // 1a. CDC artifact: large dill AST snapshot
      final dillV1 = File(
        p.join(ciSrcDirV1.path, 'bin', 'cache', 'flutter_tools.snapshot'),
      )..parent.createSync(recursive: true);
      final dillDataV1 = Uint8List.fromList(
        List.generate(100000, (i) => (i * 29 + 7) & 0xFF),
      );
      dillV1.writeAsBytesSync(dillDataV1);

      // 1b. Direct static asset
      final assetV1 = File(
        p.join(ciSrcDirV1.path, 'packages', 'flutter', 'version'),
      )..parent.createSync(recursive: true);
      assetV1.writeAsStringSync('1.0.0-release');

      // 1c. Blob artifact (.pdb)
      final pdbV1 = File(
        p.join(ciSrcDirV1.path, 'bin', 'cache', 'flutter_windows.dll.pdb'),
      )..parent.createSync(recursive: true);
      final pdbDataV1 = Uint8List.fromList(
        List.generate(50000, (i) => (i * 41 + 13) & 0xFF),
      );
      pdbV1.writeAsBytesSync(pdbDataV1);

      final dllV1 = File(
        p.join(
          ciSrcDirV1.path,
          'bin',
          'cache',
          'artifacts',
          'engine',
          'windows-x64',
          'flutter_windows.dll',
        ),
      )..parent.createSync(recursive: true);
      dllV1.writeAsBytesSync(
        SampleReleaseGenerator.createSyntheticPe32Plus(variant: 9),
      );

      // -----------------------------------------------------------------------
      // Step 2: CI builds manifest_1.0.0.db and populates CI CAS pool
      // -----------------------------------------------------------------------
      final manifestV1DbPath = p.join(tempDir.path, 'manifest_1.0.0.db');
      final ciBuilder = CiManifestBuilder(casPool: ciCasPool, tracer: tracer);

      final buildResultV1 = await ciBuilder.buildManifest(
        sourceDir: ciSrcDirV1,
        version: '1.0.0',
        outputDbPath: manifestV1DbPath,
      );

      expect(buildResultV1.totalFiles, equals(4));
      expect(File(manifestV1DbPath).existsSync(), isTrue);

      // -----------------------------------------------------------------------
      // Step 3: Client initializes local cas.db and imports manifest_1.0.0.db
      // -----------------------------------------------------------------------
      final clientCasDbPath = p.join(clientDir.path, 'cas.db');
      final clientDb = ClientCasDb.open(clientCasDbPath, tracer: tracer);

      clientDb.importManifestDb(manifestV1DbPath);
      expect(clientDb.totalArtifactsCount, equals(4));

      // -----------------------------------------------------------------------
      // Step 4: Client computes missing chunks and downloads them from CDN/CAS
      // -----------------------------------------------------------------------
      final missingChunksV1 = clientDb.getMissingChunks('1.0.0');
      expect(missingChunksV1, isNotEmpty);
      expect(clientDb.isVersionComplete('1.0.0'), isFalse);

      // Simulate CDN chunk download by fetching from ciCasPool into clientDb
      for (final mc in missingChunksV1) {
        final chunkData = ciCasPool.getChunk(mc.hashHex);
        expect(chunkData, isNotNull);
        clientDb.putChunk(mc.hashBlob, chunkData!);
      }

      expect(clientDb.getMissingChunks('1.0.0'), isEmpty);
      expect(clientDb.isVersionComplete('1.0.0'), isTrue);

      // -----------------------------------------------------------------------
      // Step 5: Client reconstructs v1.0.0 SDK into installation directory
      // -----------------------------------------------------------------------
      final reconReportV1 = await clientDb.reconstructVersion(
        '1.0.0',
        clientReconstructedDir,
      );
      expect(reconReportV1.isSuccess, isTrue);
      expect(reconReportV1.succeeded, equals(4));
      expect(reconReportV1.failed, equals(0));

      // Bit-exact verification against ciSrcDirV1
      for (final srcFile in ciBuilder.scanFiles(ciSrcDirV1)) {
        final relPath = srcFile.path
            .substring(ciSrcDirV1.path.length + 1)
            .replaceAll('\\', '/');
        final reconFile = File(p.join(clientReconstructedDir.path, relPath));
        expect(reconFile.existsSync(), isTrue, reason: 'Missing $relPath');
        expect(reconFile.lengthSync(), equals(srcFile.lengthSync()));
        expect(
          ClientCasDb.computeSha256(reconFile.readAsBytesSync()),
          equals(ClientCasDb.computeSha256(srcFile.readAsBytesSync())),
          reason: 'Mismatch on $relPath',
        );
        if (!Platform.isWindows) {
          final expectedMode = ArchiveUtil.determineEffectiveMode(
            relPath,
            srcFile.readAsBytesSync(),
            srcFile.statSync().mode,
          );
          final actualMode = reconFile.statSync().mode & 0x1FF;
          expect(
            actualMode,
            equals(expectedMode),
            reason:
                'Mode bits mismatch on $relPath: expected 0${expectedMode.toRadixString(8)}, got 0${actualMode.toRadixString(8)}',
          );
        }
      }

      // -----------------------------------------------------------------------
      // Step 6: Create v1.1.0 (with 1 modified dill, 1 same version file, 1 new file)
      // -----------------------------------------------------------------------
      // Modified dill (simulating small code edit in middle)
      final dillDataV2 = Uint8List.fromList(dillDataV1);
      for (int i = 40000; i < 40100; i++) {
        dillDataV2[i] = (dillDataV2[i] + 1) & 0xFF;
      }
      final dillV2 = File(
        p.join(ciSrcDirV2.path, 'bin', 'cache', 'flutter_tools.snapshot'),
      )..parent.createSync(recursive: true);
      dillV2.writeAsBytesSync(dillDataV2);

      // Same asset
      final assetV2 = File(
        p.join(ciSrcDirV2.path, 'packages', 'flutter', 'version'),
      )..parent.createSync(recursive: true);
      assetV2.writeAsStringSync('1.0.0-release'); // Unchanged

      // New asset added in v2
      final newFileV2 = File(
        p.join(ciSrcDirV2.path, 'packages', 'flutter', 'new_feature.txt'),
      )..parent.createSync(recursive: true);
      newFileV2.writeAsStringSync('new feature enabled');

      // Same blob
      final pdbV2 = File(
        p.join(ciSrcDirV2.path, 'bin', 'cache', 'flutter_windows.dll.pdb'),
      )..parent.createSync(recursive: true);
      pdbV2.writeAsBytesSync(pdbDataV1);

      // CI builds v1.1.0
      final manifestV2DbPath = p.join(tempDir.path, 'manifest_1.1.0.db');
      final buildResultV2 = await ciBuilder.buildManifest(
        sourceDir: ciSrcDirV2,
        version: '1.1.0',
        outputDbPath: manifestV2DbPath,
      );

      // -----------------------------------------------------------------------
      // Step 7: Client upgrades to v1.1.0, queries delta chunks, reconstructs v1.1.0
      // -----------------------------------------------------------------------
      clientDb.importManifestDb(manifestV2DbPath);

      final missingChunksV2 = clientDb.getMissingChunks('1.1.0');
      // The majority of chunks are already in clientDb from v1.0.0! Only new delta chunks needed!
      expect(missingChunksV2.length, lessThan(buildResultV2.totalChunks));

      for (final mc in missingChunksV2) {
        final chunkData = ciCasPool.getChunk(mc.hashHex);
        expect(chunkData, isNotNull);
        clientDb.putChunk(mc.hashBlob, chunkData!);
      }

      final reconDirV2 = Directory(p.join(clientDir.path, 'installed_sdk_v2'))
        ..createSync(recursive: true);
      final reconReportV2 = await clientDb.reconstructVersion(
        '1.1.0',
        reconDirV2,
      );
      expect(reconReportV2.isSuccess, isTrue);

      // Verify v1.1.0 bit-exactness
      for (final srcFile in ciBuilder.scanFiles(ciSrcDirV2)) {
        final relPath = srcFile.path
            .substring(ciSrcDirV2.path.length + 1)
            .replaceAll('\\', '/');
        final reconFile = File(p.join(reconDirV2.path, relPath));
        expect(reconFile.existsSync(), isTrue);
        expect(
          ClientCasDb.computeSha256(reconFile.readAsBytesSync()),
          equals(ClientCasDb.computeSha256(srcFile.readAsBytesSync())),
        );
        if (!Platform.isWindows) {
          final expectedMode = ArchiveUtil.determineEffectiveMode(
            relPath,
            srcFile.readAsBytesSync(),
            srcFile.statSync().mode,
          );
          final actualMode = reconFile.statSync().mode & 0x1FF;
          expect(
            actualMode,
            equals(expectedMode),
            reason:
                'Mode bits mismatch on $relPath: expected 0${expectedMode.toRadixString(8)}, got 0${actualMode.toRadixString(8)}',
          );
        }
      }

      // -----------------------------------------------------------------------
      // Step 8: Client prunes v1.0.0 and verifies GC
      // -----------------------------------------------------------------------
      expect(clientDb.storedVersions, containsAll(['1.0.0', '1.1.0']));
      final gcResult = clientDb.pruneVersion(
        '1.0.0',
        pruneUnreferencedChunks: true,
      );

      expect(gcResult.version, equals('1.0.0'));
      expect(gcResult.deletedArtifacts, greaterThan(0));
      expect(clientDb.storedVersions, equals(['1.1.0']));

      // Chunks still needed by 1.1.0 are intact!
      expect(clientDb.isVersionComplete('1.1.0'), isTrue);

      clientDb.dispose();
    });
  });
}
