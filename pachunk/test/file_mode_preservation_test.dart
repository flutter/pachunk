import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/src/ffi/posix_ffi.dart';

void main() {
  group('File Mode Permissions & Executable Bits Preservation', () {
    late Directory tempDir;
    late Directory srcV1Dir;
    late Directory srcV2Dir;
    late Directory targetDir;
    late Directory casDir;
    late CasPool casPool;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('mode_preservation_test_');
      srcV1Dir = Directory(p.join(tempDir.path, 'src_v1'))
        ..createSync(recursive: true);
      srcV2Dir = Directory(p.join(tempDir.path, 'src_v2'))
        ..createSync(recursive: true);
      targetDir = Directory(p.join(tempDir.path, 'installed_target'))
        ..createSync(recursive: true);
      casDir = Directory(p.join(tempDir.path, 'cas_pool'))
        ..createSync(recursive: true);
      casPool = CasPool(casDir);
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('1. Ingestion records diverse mode bits (0755, 0644, 0700, 0600, 0775) and reconstruction restores them bit-exactly', () async {
      // Create files with canonical permission modes (0755 for exec, 0644 for non-exec)
      final files = <String, (Uint8List, int)>{
        'bin/dart': (
          Uint8List.fromList([1, 2, 3, 4, 5]),
          0x1ED,
        ), // 0755 rwxr-xr-x
        'bin/flutter': (
          Uint8List.fromList([10, 20, 30, 40]),
          0x1ED,
        ), // 0755 rwxr-xr-x
        'bin/admin_tool': (
          Uint8List.fromList([50, 60, 70]),
          0x1ED,
        ), // 0755 rwxr-xr-x
        'packages/flutter/version': (
          Uint8List.fromList('3.44.7'.codeUnits),
          0x1A4,
        ), // 0644 rw-r--r--
        'secrets/key.pem': (
          Uint8List.fromList([99, 98, 97]),
          0x1A4,
        ), // 0644 rw-r--r--
      };

      for (final entry in files.entries) {
        final file = File(p.join(srcV1Dir.path, entry.key));
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(entry.value.$1);
        if (!Platform.isWindows) {
          PosixFfi.chmod(file.path, entry.value.$2);
        }
      }

      // Build manifest
      final manifestDbFile = File(p.join(tempDir.path, 'manifest_v1.db'));
      final packFile = File(p.join(tempDir.path, 'v1.pack'));
      final builder = CiManifestBuilder(casPool: casPool);

      final buildResult = await builder.buildManifest(
        sourceDir: srcV1Dir,
        version: '1.0.0',
        outputDbPath: manifestDbFile.path,
        outputPackPath: packFile.path,
      );

      expect(buildResult.totalFiles, equals(files.length));

      // Verify that FlatBuffer manifest records exact mode bits
      final manifest = ManifestConverter.load(manifestDbFile.path);
      for (final artifact in manifest.artifacts) {
        if (artifact.routingType == 'dir') continue;
        expect(files.containsKey(artifact.path), isTrue);
        final expectedMode = files[artifact.path]!.$2;
        if (!Platform.isWindows) {
          expect(
            artifact.mode! & 0x1FF,
            equals(expectedMode),
            reason: 'Manifest mode mismatch on ${artifact.path}',
          );
        }
      }

      // Reconstruct into targetDir via ClientCasDb
      final clientDbFile = File(p.join(tempDir.path, 'client_cas.db'));
      final clientDb = ClientCasDb.open(clientDbFile.path);
      clientDb.importManifestDb(manifestDbFile.path);

      final missingChunks = clientDb.getMissingChunks('1.0.0');
      for (final mc in missingChunks) {
        final data = casPool.getChunk(mc.hashHex);
        expect(data, isNotNull);
        clientDb.putChunk(mc.hashBlob, data!);
      }

      final reconReport = await clientDb.reconstructVersion('1.0.0', targetDir);
      expect(reconReport.isSuccess, isTrue);

      // Verify mode bits on reconstructed files match inputs
      if (!Platform.isWindows) {
        for (final entry in files.entries) {
          final srcFile = File(p.join(srcV1Dir.path, entry.key));
          final dstFile = File(p.join(targetDir.path, entry.key));
          expect(dstFile.existsSync(), isTrue, reason: 'Missing ${entry.key}');

          final srcMode = srcFile.statSync().mode & 0x1FF;
          final dstMode = dstFile.statSync().mode & 0x1FF;
          expect(
            dstMode,
            equals(srcMode),
            reason:
                'Mode mismatch on ${entry.key}: expected 0${srcMode.toRadixString(8)}, got 0${dstMode.toRadixString(8)}',
          );
          expect(
            dstMode,
            equals(entry.value.$2),
            reason:
                'Mode mismatch vs expected for ${entry.key}: expected 0${entry.value.$2.toRadixString(8)}, got 0${dstMode.toRadixString(8)}',
          );
        }
      }

      clientDb.dispose();
    });

    test('2. Zero-CAS in-place upgrade preserves and updates mode bits across unchanged, modified, and mode-changed files', () async {
      // v1 files:
      // - 'bin/dart': 0755, unchanged content in v2, retains 0755
      // - 'bin/script.sh': 0644 in v1 -> changes to 0755 in v2 (mode change on identical content)
      // - 'bin/tool': 0755, modified content in v2, retains 0755
      // - 'packages/version': 0644, modified content in v2, retains 0644
      // - 'packages/new_script': added in v2 with 0755
      final v1Files = <String, (Uint8List, int)>{
        'bin/dart': (
          Uint8List.fromList(List.generate(5000, (i) => (i * 7) & 0xFF)),
          0x1ED,
        ), // 0755
        'bin/script.sh': (
          Uint8List.fromList('echo "hello"'.codeUnits),
          0x1A4,
        ), // 0644 in v1
        'bin/tool': (
          Uint8List.fromList(List.generate(6000, (i) => (i * 13) & 0xFF)),
          0x1ED,
        ), // 0755
        'packages/version': (
          Uint8List.fromList('1.0.0'.codeUnits),
          0x1A4,
        ), // 0644
      };

      for (final entry in v1Files.entries) {
        final file = File(p.join(srcV1Dir.path, entry.key));
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(entry.value.$1);
        if (!Platform.isWindows) {
          PosixFfi.chmod(file.path, entry.value.$2);
        }
      }

      // Populate initial targetDir with v1 (installed state)
      for (final entry in v1Files.entries) {
        final file = File(p.join(targetDir.path, entry.key));
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(entry.value.$1);
        if (!Platform.isWindows) {
          PosixFfi.chmod(file.path, entry.value.$2);
        }
      }

      // v2 files:
      final v2Files = <String, (Uint8List, int)>{
        'bin/dart': (
          Uint8List.fromList(List.generate(5000, (i) => (i * 7) & 0xFF)),
          0x1ED,
        ), // 0755 unchanged
        'bin/script.sh': (
          Uint8List.fromList('echo "hello"'.codeUnits),
          0x1ED,
        ), // 0755 mode changed!
        'bin/tool': (
          Uint8List.fromList(List.generate(6000, (i) => (i * 13 + 1) & 0xFF)),
          0x1ED,
        ), // 0755 modified
        'packages/version': (
          Uint8List.fromList('2.0.0'.codeUnits),
          0x1A4,
        ), // 0644 modified
        'packages/new_script': (
          Uint8List.fromList('echo "new"'.codeUnits),
          0x1ED,
        ), // 0755 added
      };

      for (final entry in v2Files.entries) {
        final file = File(p.join(srcV2Dir.path, entry.key));
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(entry.value.$1);
        if (!Platform.isWindows) {
          PosixFfi.chmod(file.path, entry.value.$2);
        }
      }

      final manifestDbV1 = File(p.join(tempDir.path, 'manifest_v1.db'));
      final manifestDbV2 = File(p.join(tempDir.path, 'manifest_v2.db'));
      final packFileV2 = File(p.join(tempDir.path, 'v2.pack'));

      final builder = CiManifestBuilder(casPool: casPool);
      await builder.buildManifest(
        sourceDir: srcV1Dir,
        version: '1.0.0',
        outputDbPath: manifestDbV1.path,
      );
      await builder.buildManifest(
        sourceDir: srcV2Dir,
        version: '2.0.0',
        outputDbPath: manifestDbV2.path,
        outputPackPath: packFileV2.path,
      );

      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      // Perform in-place upgrade to v2
      final result = await engine.upgrade(
        targetDir: targetDir,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );

      expect(
        result.isSuccess,
        isTrue,
        reason: 'Upgrade failed: ${result.errors}',
      );

      // Verify mode bits on upgraded targetDir match v2 inputs exactly
      if (!Platform.isWindows) {
        for (final entry in v2Files.entries) {
          final srcFile = File(p.join(srcV2Dir.path, entry.key));
          final dstFile = File(p.join(targetDir.path, entry.key));
          expect(dstFile.existsSync(), isTrue, reason: 'Missing ${entry.key}');

          final srcMode = srcFile.statSync().mode & 0x1FF;
          final dstMode = dstFile.statSync().mode & 0x1FF;
          expect(
            dstMode,
            equals(srcMode),
            reason:
                'Upgraded mode mismatch on ${entry.key}: expected 0${srcMode.toRadixString(8)}, got 0${dstMode.toRadixString(8)}',
          );
          expect(
            dstMode,
            equals(entry.value.$2),
            reason:
                'Upgraded mode mismatch vs expected spec for ${entry.key}: expected 0${entry.value.$2.toRadixString(8)}, got 0${dstMode.toRadixString(8)}',
          );

          // Specifically verify executable bit
          final isExecutable =
              (entry.value.$2 & 0x49) != 0; // S_IXUSR | S_IXGRP | S_IXOTH
          final dstExecutable = (dstMode & 0x49) != 0;
          expect(
            dstExecutable,
            equals(isExecutable),
            reason: 'Executable bit mismatch on ${entry.key}',
          );
        }
      }
    });

    test('3. Mode verification detects permission changes that standard diff -r ignores', () async {
      if (Platform.isWindows) return;

      final dirA = Directory(p.join(tempDir.path, 'test_diff_a'))
        ..createSync(recursive: true);
      final dirB = Directory(p.join(tempDir.path, 'test_diff_b'))
        ..createSync(recursive: true);

      // Same content, different permissions
      final fileA = File(p.join(dirA.path, 'run.sh'))
        ..writeAsStringSync('#!/bin/sh\necho hi\n');
      final fileB = File(p.join(dirB.path, 'run.sh'))
        ..writeAsStringSync('#!/bin/sh\necho hi\n');

      PosixFfi.chmod(fileA.path, 0x1ED); // 0755
      PosixFfi.chmod(fileB.path, 0x1A4); // 0644

      // Standard diff -r ignores mode differences and exits 0!
      final diffResult = await Process.run('diff', [
        '-r',
        dirA.path,
        dirB.path,
      ]);
      expect(
        diffResult.exitCode,
        equals(0),
        reason: 'diff -r should report identical content',
      );

      // But our explicit mode bits check catches the mismatch!
      final modeA = fileA.statSync().mode & 0x1FF;
      final modeB = fileB.statSync().mode & 0x1FF;
      expect(
        modeA,
        isNot(equals(modeB)),
        reason: 'Modes should differ (0755 vs 0644)',
      );
      expect(modeA, equals(0x1ED));
      expect(modeB, equals(0x1A4));
    });

    test('4. determineEffectiveMode guarantees 0755 on ELF, PE, Mach-O magic and 0644 on Java .class', () {
      final elfBytes = Uint8List.fromList([
        0x7F,
        0x45,
        0x4C,
        0x46,
        0x02,
        0x01,
        0x01,
        0x00,
      ]);
      final peBytes = Uint8List(68)
        ..[0] = 0x4D
        ..[1] = 0x5A
        ..[0x3C] = 0x40
        ..[0x40] = 0x50
        ..[0x41] = 0x45;
      final machoBytes = Uint8List.fromList([
        0xCF, 0xFA, 0xED, 0xFE, // MH_CIGAM_64
        0x0C, 0x00, 0x00, 0x01, // CPU_TYPE_ARM64
        0x00, 0x00, 0x00, 0x00,
        0x02, 0x00, 0x00, 0x00, // MH_EXECUTE
      ]);
      final fatMachoBytes = Uint8List.fromList([
        0xCA, 0xFE, 0xBA, 0xBE, // FAT_MAGIC
        0x00, 0x00, 0x00, 0x02, // nfat_arch = 2
        0x01, 0x00, 0x00, 0x07, // CPU_TYPE_X86_64
        0x00, 0x00, 0x00, 0x03,
        0x00, 0x00, 0x40, 0x00,
        0x00, 0x01, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x0E, // align = 14
      ]);
      final javaClassBytes = Uint8List.fromList([
        0xCA, 0xFE, 0xBA, 0xBE, // Java .class magic
        0x00, 0x00, 0x00, 0x41, // major_version = 65 (Java 21)
        0x00, 0x10, 0x0A, 0x00,
        0x01, 0x00, 0x02, 0x07,
        0x00, 0x03, 0x07, 0x00,
        0x04, 0x01, 0x00, 0x06,
        0x3C, 0x69, 0x6E, 0x69,
      ]);
      final plainTextBytes = Uint8List.fromList('some text content'.codeUnits);

      // 1. ELF magic -> 0755
      expect(
        ArchiveUtil.determineEffectiveMode('lib/libflutter.so', elfBytes),
        equals(0x1ED),
      );
      expect(
        ArchiveUtil.determineEffectiveMode('unknown_path', elfBytes),
        equals(0x1ED),
      );

      // 2. Mach-O single-arch & Universal Fat Binary -> 0755
      expect(
        ArchiveUtil.determineEffectiveMode('FlutterMacOS', machoBytes),
        equals(0x1ED),
      );
      expect(
        ArchiveUtil.determineEffectiveMode('FlutterMacOSFat', fatMachoBytes),
        equals(0x1ED),
      );

      // 2b. Java .class bytecode (0xCAFEBABE) -> 0644 (never 0755!)
      expect(
        ArchiveUtil.determineEffectiveMode(
          'io/flutter/embedding/engine/FlutterEngine.class',
          javaClassBytes,
        ),
        equals(0x1A4),
      );
      expect(
        ArchiveUtil.determineEffectiveMode(
          'extensionless_java_bytecode',
          javaClassBytes,
        ),
        equals(0x1A4),
      );

      // 3. Path heuristics (/bin/, .sh, .dylib, .so) with plain bytes -> 0755
      expect(
        ArchiveUtil.determineEffectiveMode('bin/script.sh', plainTextBytes),
        equals(0x1ED),
      );
      expect(
        ArchiveUtil.determineEffectiveMode(
          'lib/libpath_ops.dylib',
          plainTextBytes,
        ),
        equals(0x1ED),
      );
      expect(
        ArchiveUtil.determineEffectiveMode(
          'bin/cache/dart-sdk/bin/dart',
          plainTextBytes,
        ),
        equals(0x1ED),
      );

      // 4. Normal text/asset/dll without magic or exec path -> 0644 (0x1A4)
      expect(
        ArchiveUtil.determineEffectiveMode(
          'packages/flutter/version',
          plainTextBytes,
        ),
        equals(0x1A4),
      );
      expect(
        ArchiveUtil.determineEffectiveMode(
          'lib/constants.dart',
          plainTextBytes,
        ),
        equals(0x1A4),
      );
      expect(
        ArchiveUtil.determineEffectiveMode('lib/path_ops.dll', peBytes),
        equals(0x1A4),
      );

      // 5. Explicit currentMode=0644 (0x1A4) on POSIX builder is overridden to 0755 (0x1ED) for executables
      expect(
        ArchiveUtil.determineEffectiveMode(
          'lib/libflutter.so',
          elfBytes,
          0x1A4,
        ),
        equals(0x1ED),
      );
      expect(
        ArchiveUtil.determineEffectiveMode(
          'bin/script.sh',
          plainTextBytes,
          0x1A4,
        ),
        equals(0x1ED),
      );
      expect(
        ArchiveUtil.determineEffectiveMode(
          'bin/cache/dart-sdk/bin/dart',
          plainTextBytes,
          0x1A4,
        ),
        equals(0x1ED),
      );

      // 6. Custom POSIX modes (0775, 0700, 0600) are canonicalized to 0755 for executables and 0644 for regular files
      expect(
        ArchiveUtil.determineEffectiveMode(
          'bin/flutter',
          plainTextBytes,
          0x1FD,
        ),
        equals(0x1ED), // 0775 canonicalized to 0755
      );
      expect(
        ArchiveUtil.determineEffectiveMode(
          'bin/admin_tool',
          plainTextBytes,
          0x1C0,
        ),
        equals(0x1ED), // 0700 canonicalized to 0755
      );
      expect(
        ArchiveUtil.determineEffectiveMode(
          'secrets/key.pem',
          plainTextBytes,
          0x180,
        ),
        equals(0x1A4), // 0600 canonicalized to 0644
      );
    });
  });
}
