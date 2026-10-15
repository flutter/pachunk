import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:pachunk/tri_path_dispatcher.dart';

void main() {
  group('Dual-Mode E2E Upgrade: Zero-CAS vs CAS Mode', () {
    late Directory tempDir;
    late Directory serverRootDir;
    late Directory sdk3447Dir;
    late Directory sdk3448Dir;
    late Directory sdk3449Dir;
    late PackServer server;

    setUpAll(() async {
      tempDir = Directory.systemTemp.createTempSync('e2e_dual_mode_');
      serverRootDir = Directory(p.join(tempDir.path, 'server_root'))
        ..createSync(recursive: true);
      sdk3447Dir = Directory(p.join(tempDir.path, 'sdk_3.44.7'));
      sdk3448Dir = Directory(p.join(tempDir.path, 'sdk_3.44.8'));
      sdk3449Dir = Directory(p.join(tempDir.path, 'sdk_3.44.9'));

      // Generate releases
      await SampleReleaseGenerator.generateRelease(
        targetDir: sdk3447Dir,
        version: '3.44.7',
        forceSynthetic: true,
      );
      await SampleReleaseGenerator.generateRelease(
        targetDir: sdk3448Dir,
        version: '3.44.8',
        forceSynthetic: true,
      );
      await SampleReleaseGenerator.generateRelease(
        targetDir: sdk3449Dir,
        version: '3.44.9',
        forceSynthetic: true,
      );

      // Build manifests & packfiles for server
      final manifestsDir = Directory(p.join(serverRootDir.path, 'manifests'))
        ..createSync(recursive: true);
      final packsDir = Directory(p.join(serverRootDir.path, 'packs'))
        ..createSync(recursive: true);

      final casPool = CasPool(Directory(p.join(tempDir.path, 'cas_pool')));
      final builder = CiManifestBuilder(casPool: casPool);

      for (final v in ['3.44.7', '3.44.8', '3.44.9']) {
        final src = Directory(p.join(tempDir.path, 'sdk_$v'));
        final db = p.join(manifestsDir.path, 'manifest_$v.db');
        final pack = p.join(packsDir.path, '$v.pack');
        await builder.buildManifest(
          sourceDir: src,
          version: v,
          outputDbPath: db,
          outputPackPath: pack,
          packUrl: '/packs/$v.pack',
        );
      }

      // Start HTTP server
      server = await PackServer.startServer(rootDir: serverRootDir, port: 0);
    });

    tearDownAll(() async {
      await server.stop();
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('1. Consumer Zero-CAS in-place upgrade (3.44.7 -> 3.44.8 -> 3.44.9) produces 100% bit-exact SDK', () async {
      final installDir = Directory(p.join(tempDir.path, 'consumer_install'))
        ..createSync(recursive: true);

      // 1. Initial 3.44.7 install via Zero-CAS
      final m7File = File(
        p.join(serverRootDir.path, 'manifests', 'manifest_3.44.7.db'),
      );
      final manifest7 = ManifestConverter.load(m7File.path);
      final engine = ZeroCasEngine();

      final r1 = await engine.upgrade(
        targetDir: installDir,
        targetManifest: manifest7,
        serverUrl: server.url,
        allowArchiveSizeMismatch: true,
      );
      expect(r1.isSuccess, isTrue);

      // 2. Upgrade in-place from 3.44.7 to 3.44.8
      final m8File = File(
        p.join(serverRootDir.path, 'manifests', 'manifest_3.44.8.db'),
      );
      final manifest8 = ManifestConverter.load(m8File.path);

      final r2 = await engine.upgrade(
        targetDir: installDir,
        targetManifest: manifest8,
        serverUrl: server.url,
        allowArchiveSizeMismatch: true,
      );
      expect(r2.isSuccess, isTrue);
      expect(r2.preservedFiles, greaterThan(0));

      // Validate 3.44.8 bit-exactness
      for (final entity in sdk3448Dir.listSync(recursive: true)) {
        if (entity is File) {
          final rel = p.relative(entity.path, from: sdk3448Dir.path);
          final installedFile = File(p.join(installDir.path, rel));
          expect(installedFile.existsSync(), isTrue, reason: 'Missing $rel');
          if (!rel.endsWith('.jar') && !rel.endsWith('.zip')) {
            expect(
              TriPathDispatcher.computeSha256File(installedFile.path),
              equals(TriPathDispatcher.computeSha256File(entity.path)),
              reason: 'Content mismatch on $rel',
            );
          }
          if (!Platform.isWindows) {
            final expectedMode = entity.statSync().mode & 0x1FF;
            final actualMode = installedFile.statSync().mode & 0x1FF;
            expect(
              actualMode,
              equals(expectedMode),
              reason:
                  'Mode bits mismatch on $rel: expected 0${expectedMode.toRadixString(8)}, got 0${actualMode.toRadixString(8)}',
            );
          }
        }
      }

      // 3. Upgrade in-place from 3.44.8 to 3.44.9
      final m9File = File(
        p.join(serverRootDir.path, 'manifests', 'manifest_3.44.9.db'),
      );
      final manifest9 = ManifestConverter.load(m9File.path);

      final r3 = await engine.upgrade(
        targetDir: installDir,
        targetManifest: manifest9,
        serverUrl: server.url,
        allowArchiveSizeMismatch: true,
      );
      expect(r3.isSuccess, isTrue);

      // Validate 3.44.9 bit-exactness
      for (final entity in sdk3449Dir.listSync(recursive: true)) {
        if (entity is File) {
          final rel = p.relative(entity.path, from: sdk3449Dir.path);
          final installedFile = File(p.join(installDir.path, rel));
          expect(installedFile.existsSync(), isTrue, reason: 'Missing $rel');
          if (!rel.endsWith('.jar') && !rel.endsWith('.zip')) {
            expect(
              TriPathDispatcher.computeSha256File(installedFile.path),
              equals(TriPathDispatcher.computeSha256File(entity.path)),
              reason: 'Content mismatch on $rel',
            );
          }
          if (!Platform.isWindows) {
            final expectedMode = entity.statSync().mode & 0x1FF;
            final actualMode = installedFile.statSync().mode & 0x1FF;
            expect(
              actualMode,
              equals(expectedMode),
              reason:
                  'Mode bits mismatch on $rel: expected 0${expectedMode.toRadixString(8)}, got 0${actualMode.toRadixString(8)}',
            );
          }
        }
      }
    });

    test('2. Power-User CAS mode (--cas) populates cas.db and reconstructs bit-exact versions', () async {
      final casDbFile = File(p.join(tempDir.path, 'test_power_user.db'));
      final casDb = ClientCasDb.open(casDbFile.path);
      final downloader = PackDownloader();
      final reconstructDir = Directory(p.join(tempDir.path, 'cas_reconstruct'))
        ..createSync(recursive: true);

      try {
        final r = await downloader.downloadRelease(
          serverUrl: server.url,
          version: '3.44.8',
          clientDb: casDb,
          outputDir: reconstructDir,
          allowArchiveSizeMismatch: true,
        );

        expect(r.isSuccess, isTrue);
        expect(casDbFile.existsSync(), isTrue);
        expect(casDb.listVersions(), contains('3.44.8'));

        // Validate reconstructed files
        for (final entity in sdk3448Dir.listSync(recursive: true)) {
          if (entity is File) {
            final rel = p.relative(entity.path, from: sdk3448Dir.path);
            final reconstructedFile = File(p.join(reconstructDir.path, rel));
            expect(
              reconstructedFile.existsSync(),
              isTrue,
              reason: 'Missing $rel',
            );
            if (!rel.endsWith('.jar') && !rel.endsWith('.zip')) {
              expect(
                TriPathDispatcher.computeSha256File(reconstructedFile.path),
                equals(TriPathDispatcher.computeSha256File(entity.path)),
                reason: 'Content mismatch on $rel',
              );
            }
            if (!Platform.isWindows) {
              final expectedMode = entity.statSync().mode & 0x1FF;
              final actualMode = reconstructedFile.statSync().mode & 0x1FF;
              expect(
                actualMode,
                equals(expectedMode),
                reason:
                    'Mode bits mismatch on $rel: expected 0${expectedMode.toRadixString(8)}, got 0${actualMode.toRadixString(8)}',
              );
            }
          }
        }
      } finally {
        downloader.close();
        casDb.dispose();
      }
    });

    test('3. CLI flutter_patch download and upgrade print telemetry statistics in Zero-CAS mode', () async {
      final cliScript = p.join(
        Directory.current.path,
        'bin',
        'pachunk_patch.dart',
      );
      final cliZeroCasDir = Directory(
        p.join(tempDir.path, 'cli_zerocas_telemetry'),
      )..createSync(recursive: true);

      // 1. Download 3.44.7 via Zero-CAS CLI
      final dlRes = await Process.run(Platform.executable, [
        cliScript,
        'download',
        '3.44.7',
        cliZeroCasDir.path,
        '--server=${server.url}',
        '--zero-cas',
        '--ignore-archive-size-mismatch',
      ]);

      expect(
        dlRes.exitCode,
        equals(0),
        reason: 'CLI download failed: ${dlRes.stderr}',
      );
      expect(
        dlRes.stdout,
        contains('UPDATE SESSION TELEMETRY & STATUS REPORT'),
      );
      expect(dlRes.stdout, contains('Target Release:           3.44.7'));
      expect(dlRes.stdout, contains('Bandwidth Savings:'));
      expect(dlRes.stdout, contains('Effective Throughput:'));

      // 2. Upgrade to 3.44.8 via Zero-CAS CLI
      final upRes = await Process.run(Platform.executable, [
        cliScript,
        'upgrade',
        '3.44.8',
        cliZeroCasDir.path,
        '--server=${server.url}',
        '--zero-cas',
        '--ignore-archive-size-mismatch',
      ]);

      expect(
        upRes.exitCode,
        equals(0),
        reason: 'CLI upgrade failed: ${upRes.stderr}',
      );
      expect(
        upRes.stdout,
        contains('UPDATE SESSION TELEMETRY & STATUS REPORT'),
      );
      expect(
        upRes.stdout,
        contains('Target Release:           3.44.7 -> 3.44.8'),
      );
      expect(upRes.stdout, contains('Preserved Files:'));
      expect(upRes.stdout, contains('Local Slices Reused:'));
      expect(upRes.stdout, contains('Bandwidth Savings:'));
    });

    test('4. CLI flutter_patch download and upgrade print telemetry statistics in CAS mode', () async {
      final cliScript = p.join(
        Directory.current.path,
        'bin',
        'pachunk_patch.dart',
      );
      final cliCasDir = Directory(p.join(tempDir.path, 'cli_cas_telemetry'))
        ..createSync(recursive: true);
      final casDbPath = p.join(tempDir.path, 'cli_cas_telemetry.db');

      // 1. Download 3.44.7 via CAS CLI
      final dlRes = await Process.run(Platform.executable, [
        cliScript,
        'download',
        '3.44.7',
        cliCasDir.path,
        '--server=${server.url}',
        '--cas',
        '--db=$casDbPath',
        '--ignore-archive-size-mismatch',
      ]);

      expect(
        dlRes.exitCode,
        equals(0),
        reason: 'CLI CAS download failed: ${dlRes.stderr}',
      );
      expect(
        dlRes.stdout,
        contains('UPDATE SESSION TELEMETRY & STATUS REPORT'),
      );
      expect(dlRes.stdout, contains('Target Release:           3.44.7'));
      expect(dlRes.stdout, contains('Bandwidth Savings:'));

      // 2. Upgrade to 3.44.9 via CAS CLI with server
      final upRes = await Process.run(Platform.executable, [
        cliScript,
        'upgrade',
        '3.44.9',
        cliCasDir.path,
        '--server=${server.url}',
        '--cas',
        '--db=$casDbPath',
        '--ignore-archive-size-mismatch',
      ]);

      expect(
        upRes.exitCode,
        equals(0),
        reason: 'CLI CAS upgrade failed: ${upRes.stderr}',
      );
      expect(
        upRes.stdout,
        contains('UPDATE SESSION TELEMETRY & STATUS REPORT'),
      );
      expect(upRes.stdout, contains('Target Release:           3.44.9'));
      expect(upRes.stdout, contains('Effective Throughput:'));

      // 3. Offline upgrade / switch back to 3.44.7 via CAS CLI (without --server)
      final offlineRes = await Process.run(Platform.executable, [
        cliScript,
        'upgrade',
        '3.44.7',
        cliCasDir.path,
        '--cas',
        '--db=$casDbPath',
        '--ignore-archive-size-mismatch',
      ]);

      expect(
        offlineRes.exitCode,
        equals(0),
        reason: 'CLI CAS offline upgrade failed: ${offlineRes.stderr}',
      );
      expect(
        offlineRes.stdout,
        contains('UPDATE SESSION TELEMETRY & STATUS REPORT'),
      );
      expect(offlineRes.stdout, contains('Target Release:           3.44.7'));
      expect(offlineRes.stdout, contains('Local Slices Reused:'));
      expect(offlineRes.stdout, contains('Total Wire Download:      0 B'));
      expect(
        offlineRes.stdout,
        contains('Bandwidth Savings:        100.00% vs Full SDK'),
      );
    });

    test('5. CLI flutter_patch upgrade with local --manifest in Zero-CAS mode prints telemetry statistics', () async {
      final cliScript = p.join(
        Directory.current.path,
        'bin',
        'pachunk_patch.dart',
      );
      final cliZeroCasDir = Directory(
        p.join(tempDir.path, 'cli_zerocas_manifest_telemetry'),
      )..createSync(recursive: true);

      // 1. Initial download 3.44.7
      final dlRes = await Process.run(Platform.executable, [
        cliScript,
        'download',
        '3.44.7',
        cliZeroCasDir.path,
        '--server=${server.url}',
        '--zero-cas',
        '--ignore-archive-size-mismatch',
      ]);
      expect(dlRes.exitCode, equals(0));

      // 2. Upgrade to 3.44.8 using local manifest file
      final m8File = p.join(
        serverRootDir.path,
        'manifests',
        'manifest_3.44.8.db',
      );
      final upRes = await Process.run(Platform.executable, [
        cliScript,
        'upgrade',
        '3.44.8',
        cliZeroCasDir.path,
        '--manifest=$m8File',
        '--server=${server.url}',
        '--zero-cas',
        '--ignore-archive-size-mismatch',
      ]);

      expect(
        upRes.exitCode,
        equals(0),
        reason: 'CLI upgrade with local manifest failed: ${upRes.stderr}',
      );
      expect(
        upRes.stdout,
        contains('UPDATE SESSION TELEMETRY & STATUS REPORT'),
      );
      expect(
        upRes.stdout,
        contains('Target Release:           3.44.7 -> 3.44.8'),
      );
      expect(upRes.stdout, contains('Preserved Files:'));
      expect(upRes.stdout, contains('Local Slices Reused:'));
      expect(upRes.stdout, contains('Bandwidth Savings:'));
    });
  });
}
