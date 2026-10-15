import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/tracing.dart';
import 'package:pachunk/server/pack_server.dart';

void main() {
  group('End-to-End HTTP Delivery & Full Patching Lifecycle', () {
    late Directory tempDir;
    late Directory serverDir;
    late Directory srcDir3447;
    late Directory srcDir3448;
    late Directory srcDir3449;
    late Directory clientCasDir;
    late Directory clientInstallDir;

    late PackServer server;
    late PackDownloader downloader;
    late ClientCasDb clientDb;
    late CasPool ciCasPool;
    late TraceRecorder tracer;

    String computeSha256(Uint8List bytes) {
      return 'sha256:${sha256.convert(bytes).toString()}';
    }

    void assertDirectoriesIdentical(
      Directory reconstructed,
      Directory source,
      String version,
    ) {
      final srcFiles =
          source
              .listSync(recursive: true, followLinks: false)
              .whereType<File>()
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));

      expect(
        srcFiles,
        isNotEmpty,
        reason: 'Source directory for $version should not be empty',
      );

      for (final srcFile in srcFiles) {
        final relPath = srcFile.path
            .substring(source.path.length + 1)
            .replaceAll('\\', '/');
        final reconFile = File(p.join(reconstructed.path, relPath));

        expect(
          reconFile.existsSync(),
          isTrue,
          reason: '[$version] Missing reconstructed file at $relPath',
        );

        final srcBytes = srcFile.readAsBytesSync();
        final reconBytes = reconFile.readAsBytesSync();

        expect(
          reconBytes.length,
          equals(srcBytes.length),
          reason:
              '[$version] File size mismatch on $relPath: expected ${srcBytes.length}, got ${reconBytes.length}',
        );

        final srcHash = computeSha256(srcBytes);
        final reconHash = computeSha256(reconBytes);

        expect(
          reconHash,
          equals(srcHash),
          reason: '[$version] Bit-exact SHA-256 hash mismatch on $relPath',
        );

        // Check file mode permissions on POSIX systems (e.g. 0755 vs 0644)
        if (!Platform.isWindows) {
          final expectedMode = srcFile.statSync().mode & 0x1FF;
          final actualMode = reconFile.statSync().mode & 0x1FF;
          expect(
            actualMode,
            equals(expectedMode),
            reason:
                '[$version] Mode bits mismatch on $relPath: expected 0${expectedMode.toRadixString(8)}, got 0${actualMode.toRadixString(8)}',
          );
        }

        // If the file is a JAR or ZIP, also verify the unrolled archive member contents
        if (ArchiveUtil.isArchive(relPath)) {
          final srcEntries = ArchiveUtil.unrollArchive(srcBytes);
          final reconEntries = ArchiveUtil.unrollArchive(reconBytes);

          expect(reconEntries.length, equals(srcEntries.length));
          for (int i = 0; i < srcEntries.length; i++) {
            expect(reconEntries[i].name, equals(srcEntries[i].name));
            expect(reconEntries[i].data, equals(srcEntries[i].data));
            expect(reconEntries[i].mode, equals(srcEntries[i].mode));
          }
        }
      }
    }

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('e2e_http_test_');
      serverDir = Directory(p.join(tempDir.path, 'server'))
        ..createSync(recursive: true);
      srcDir3447 = Directory(p.join(tempDir.path, 'src_3.44.7'))
        ..createSync(recursive: true);
      srcDir3448 = Directory(p.join(tempDir.path, 'src_3.44.8'))
        ..createSync(recursive: true);
      srcDir3449 = Directory(p.join(tempDir.path, 'src_3.44.9'))
        ..createSync(recursive: true);

      clientCasDir = Directory(p.join(tempDir.path, 'client_cas'))
        ..createSync(recursive: true);
      clientInstallDir = Directory(p.join(tempDir.path, 'installed_flutter'))
        ..createSync(recursive: true);

      ciCasPool = CasPool(Directory(p.join(tempDir.path, 'ci_cas_pool')));
      tracer = TraceRecorder(recordMetadata: false);

      // 1. Generate representative sample releases 3.44.7, 3.44.8, and 3.44.9 (synthetic for fast test runs)
      await SampleReleaseGenerator.generateRelease(
        targetDir: srcDir3447,
        version: '3.44.7',
        forceSynthetic: true,
      );
      await SampleReleaseGenerator.generateRelease(
        targetDir: srcDir3448,
        version: '3.44.8',
        forceSynthetic: true,
      );
      await SampleReleaseGenerator.generateRelease(
        targetDir: srcDir3449,
        version: '3.44.9',
        forceSynthetic: true,
      );

      // 2. Ingest and build manifests and packfiles into server directory
      final ciBuilder = CiManifestBuilder(casPool: ciCasPool, tracer: tracer);

      final manifestsDir = Directory(p.join(serverDir.path, 'manifests'))
        ..createSync(recursive: true);
      final packsDir = Directory(p.join(serverDir.path, 'packs'))
        ..createSync(recursive: true);

      // Ingest 3.44.7
      await ciBuilder.buildManifest(
        sourceDir: srcDir3447,
        version: '3.44.7',
        outputDbPath: p.join(manifestsDir.path, 'manifest_3.44.7.db'),
        outputPackPath: p.join(packsDir.path, '3.44.7.pack'),
        packUrl: '/packs/3.44.7.pack',
      );

      // Ingest 3.44.8
      await ciBuilder.buildManifest(
        sourceDir: srcDir3448,
        version: '3.44.8',
        outputDbPath: p.join(manifestsDir.path, 'manifest_3.44.8.db'),
        outputPackPath: p.join(packsDir.path, '3.44.8.pack'),
        packUrl: '/packs/3.44.8.pack',
      );

      // Ingest 3.44.9
      await ciBuilder.buildManifest(
        sourceDir: srcDir3449,
        version: '3.44.9',
        outputDbPath: p.join(manifestsDir.path, 'manifest_3.44.9.db'),
        outputPackPath: p.join(packsDir.path, '3.44.9.pack'),
        packUrl: '/packs/3.44.9.pack',
      );

      // 3. Start local HTTP server
      server = await PackServer.startServer(rootDir: serverDir, port: 0);

      // 4. Initialize client
      downloader = PackDownloader(tracer: tracer);
      clientDb = ClientCasDb.open(
        p.join(clientCasDir.path, 'cas.db'),
        tracer: tracer,
      );
    });

    tearDown(() async {
      downloader.close();
      clientDb.dispose();
      await server.stop();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Full End-to-End HTTP Lifecycle: Fresh Install 3.44.7 -> Delta Upgrade 3.44.9 -> Delta Downgrade 3.44.8', () async {
      // =======================================================================
      // Phase 1: Fresh Installation of 3.44.7 from Scratch via HTTP
      // =======================================================================
      expect(clientDb.listVersions(), isEmpty);

      final report3447 = await downloader.downloadRelease(
        serverUrl: server.url,
        version: '3.44.7',
        clientDb: clientDb,
        outputDir: clientInstallDir,
      );

      expect(report3447.isSuccess, isTrue);
      expect(report3447.failed, equals(0));
      expect(report3447.succeeded, greaterThan(0));
      expect(clientDb.isVersionComplete('3.44.7'), isTrue);

      // Bit-exact verification against source 3.44.7
      assertDirectoriesIdentical(clientInstallDir, srcDir3447, '3.44.7');

      final totalChunksAfter3447 = clientDb.totalChunksCount;
      expect(totalChunksAfter3447, greaterThan(0));

      // =======================================================================
      // Phase 2: Delta Upgrade to 3.44.9 via HTTP Range Requests
      // =======================================================================
      // Step 2a: Download and import manifest for 3.44.9
      final manifest3449File = File(
        p.join(tempDir.path, 'temp_manifest_3.44.9.db'),
      );
      await downloader.fetchManifest(
        serverUrl: server.url,
        version: '3.44.9',
        destinationFile: manifest3449File,
      );
      clientDb.importManifestDb(manifest3449File.path);

      // Step 2b: Query missing chunks for 3.44.9
      final missingChunks3449 = clientDb.getMissingChunks('3.44.9');
      expect(missingChunks3449, isNotEmpty);

      // CRITICAL DELTA ASSERTION: Most chunks are already present in local CAS from 3.44.7!
      // Missing delta chunks must be significantly fewer than total chunks needed for 3.44.9.
      final recipes3449 = clientDb.getAssemblyRecipes('3.44.9');
      final totalChunks3449Count = recipes3449.fold<int>(
        0,
        (sum, r) => sum + r.chunks.length,
      );
      expect(missingChunks3449.length, lessThan(totalChunks3449Count));

      // Step 2c: Download missing delta chunks over HTTP Range requests
      final downloadStats3449 = await downloader.downloadMissingChunks(
        serverUrl: server.url,
        version: '3.44.9',
        missingChunks: missingChunks3449,
        clientDb: clientDb,
        packUrl: '/packs/3.44.9.pack',
      );

      expect(downloadStats3449.totalChunks, equals(missingChunks3449.length));
      expect(downloadStats3449.httpRequests, greaterThan(0));
      expect(clientDb.isVersionComplete('3.44.9'), isTrue);

      // Step 2d: Reconstruct 3.44.9 into installation directory
      final report3449 = await clientDb.reconstructVersion(
        '3.44.9',
        clientInstallDir,
      );
      expect(report3449.isSuccess, isTrue);
      expect(report3449.failed, equals(0));

      // Bit-exact verification against source 3.44.9
      assertDirectoriesIdentical(clientInstallDir, srcDir3449, '3.44.9');

      final totalChunksAfter3449 = clientDb.totalChunksCount;
      expect(totalChunksAfter3449, greaterThan(totalChunksAfter3447));

      // =======================================================================
      // Phase 3: Delta Downgrade to 3.44.8 via HTTP Range Requests
      // =======================================================================
      // Step 3a: Download and import manifest for 3.44.8
      final manifest3448File = File(
        p.join(tempDir.path, 'temp_manifest_3.44.8.db'),
      );
      await downloader.fetchManifest(
        serverUrl: server.url,
        version: '3.44.8',
        destinationFile: manifest3448File,
      );
      clientDb.importManifestDb(manifest3448File.path);

      // Step 3b: Query missing chunks for 3.44.8
      final missingChunks3448 = clientDb.getMissingChunks('3.44.8');

      // Step 3c: Download missing delta chunks
      if (missingChunks3448.isNotEmpty) {
        final downloadStats3448 = await downloader.downloadMissingChunks(
          serverUrl: server.url,
          version: '3.44.8',
          missingChunks: missingChunks3448,
          clientDb: clientDb,
          packUrl: '/packs/3.44.8.pack',
        );
        expect(downloadStats3448.totalChunks, equals(missingChunks3448.length));
      }

      expect(clientDb.isVersionComplete('3.44.8'), isTrue);

      // Step 3d: Reconstruct 3.44.8 into installation directory
      final report3448 = await clientDb.reconstructVersion(
        '3.44.8',
        clientInstallDir,
      );
      expect(report3448.isSuccess, isTrue);
      expect(report3448.failed, equals(0));

      // Bit-exact verification against source 3.44.8
      assertDirectoriesIdentical(clientInstallDir, srcDir3448, '3.44.8');

      // =======================================================================
      // Phase 4: Version Pruning, Garbage Collection & Integrity Check
      // =======================================================================
      expect(
        clientDb.listVersions(),
        containsAll(['3.44.7', '3.44.8', '3.44.9']),
      );

      // Prune 3.44.7 and 3.44.9
      final gc3447 = clientDb.pruneVersion(
        '3.44.7',
        pruneUnreferencedChunks: false,
      );
      expect(gc3447.deletedArtifacts, greaterThan(0));

      final gc3449 = clientDb.pruneVersion(
        '3.44.9',
        pruneUnreferencedChunks: true,
      );
      expect(gc3449.deletedArtifacts, greaterThan(0));

      expect(clientDb.listVersions(), equals(['3.44.8']));

      // 3.44.8 is still 100% complete and reconstitutable from remaining chunks!
      expect(clientDb.isVersionComplete('3.44.8'), isTrue);

      final freshVerifyDir = Directory(
        p.join(tempDir.path, 'fresh_verify_3.44.8'),
      )..createSync(recursive: true);
      final verifyReport = await clientDb.reconstructVersion(
        '3.44.8',
        freshVerifyDir,
      );
      expect(verifyReport.isSuccess, isTrue);
      assertDirectoriesIdentical(freshVerifyDir, srcDir3448, '3.44.8');
    });

    test(
      'CLI End-to-End Execution: inject -> download -> diff -r verification',
      () async {
        final cliServerDir = Directory(p.join(tempDir.path, 'cli_server'))
          ..createSync(recursive: true);
        final cliClientDir = Directory(
          p.join(tempDir.path, 'cli_client_install'),
        )..createSync(recursive: true);
        final cliCasDbFile = File(
          p.join(tempDir.path, 'cli_client_cas', 'cas.db'),
        )..parent.createSync(recursive: true);

        final cliPackScript = p.join(
          Directory.current.path,
          'bin',
          'pachunk_pack.dart',
        );
        final cliScript = p.join(
          Directory.current.path,
          'bin',
          'pachunk_patch.dart',
        );

        // 1. Inject 3.44.7, 3.44.8, 3.44.9 into server directory
        for (final v in ['3.44.7', '3.44.8', '3.44.9']) {
          final src = switch (v) {
            '3.44.7' => srcDir3447,
            '3.44.8' => srcDir3448,
            '3.44.9' => srcDir3449,
            _ => srcDir3447,
          };
          final injectRes = await Process.run(Platform.executable, [
            cliPackScript,
            'inject',
            v,
            src.path,
            '--out-dir=${cliServerDir.path}',
          ]);
          expect(
            injectRes.exitCode,
            equals(0),
            reason: 'Inject $v failed: ${injectRes.stderr}',
          );
        }

        // 2. Start PackServer on cliServerDir
        final cliServer = await PackServer.startServer(
          rootDir: cliServerDir,
          port: 0,
        );

        try {
          // 3. Download 3.44.7 from scratch via CLI
          final dl3447 = await Process.run(Platform.executable, [
            cliScript,
            'download',
            '3.44.7',
            cliClientDir.path,
            '--server=${cliServer.url}',
            '--db=${cliCasDbFile.path}',
          ]);
          expect(
            dl3447.exitCode,
            equals(0),
            reason: 'Download 3.44.7 failed: ${dl3447.stderr}',
          );
          assertDirectoriesIdentical(cliClientDir, srcDir3447, '3.44.7');

          // Optional shell diff -r verification
          if (!Platform.isWindows) {
            final diff7 = await Process.run('diff', [
              '-r',
              '-x',
              '.*',
              srcDir3447.path,
              cliClientDir.path,
            ]);
            expect(
              diff7.exitCode,
              equals(0),
              reason: 'diff -r mismatch on 3.44.7: ${diff7.stdout}',
            );
          }

          // 4. Upgrade to 3.44.9 via CLI
          final dl3449 = await Process.run(Platform.executable, [
            cliScript,
            'download',
            '3.44.9',
            cliClientDir.path,
            '--server=${cliServer.url}',
            '--db=${cliCasDbFile.path}',
          ]);
          expect(
            dl3449.exitCode,
            equals(0),
            reason: 'Download 3.44.9 failed: ${dl3449.stderr}',
          );
          assertDirectoriesIdentical(cliClientDir, srcDir3449, '3.44.9');

          if (!Platform.isWindows) {
            final diff9 = await Process.run('diff', [
              '-r',
              '-x',
              '.*',
              srcDir3449.path,
              cliClientDir.path,
            ]);
            expect(
              diff9.exitCode,
              equals(0),
              reason: 'diff -r mismatch on 3.44.9: ${diff9.stdout}',
            );
          }

          // 5. Downgrade to 3.44.8 via CLI
          final dl3448 = await Process.run(Platform.executable, [
            cliScript,
            'download',
            '3.44.8',
            cliClientDir.path,
            '--server=${cliServer.url}',
            '--db=${cliCasDbFile.path}',
          ]);
          expect(
            dl3448.exitCode,
            equals(0),
            reason: 'Download 3.44.8 failed: ${dl3448.stderr}',
          );
          assertDirectoriesIdentical(cliClientDir, srcDir3448, '3.44.8');

          if (!Platform.isWindows) {
            final diff8 = await Process.run('diff', [
              '-r',
              '-x',
              '.*',
              srcDir3448.path,
              cliClientDir.path,
            ]);
            expect(
              diff8.exitCode,
              equals(0),
              reason: 'diff -r mismatch on 3.44.8: ${diff8.stdout}',
            );
          }
        } finally {
          await cliServer.stop();
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });
}
