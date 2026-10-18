import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/src/cli/pack_cli_runner.dart';

import 'package:pachunk/cas_storage.dart';

void main() {
  group('CasPool Lifecycle & Cleanup API', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('cas_lifecycle_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('CasPool.cleanUp(deleteDir: true) removes storage directory and clears cache', () {
      final casDir = Directory(p.join(tempDir.path, 'cas_store'));
      final cas = CasPool(casDir);
      final hash = cas.putChunk(Uint8List.fromList([1, 2, 3, 4]));

      expect(casDir.existsSync(), isTrue);
      expect(cas.hasEntry(hash), isTrue);

      cas.cleanUp(deleteDir: true);
      expect(casDir.existsSync(), isFalse);
      expect(cas.hasEntry(hash), isFalse);
    });

    test('CasPool.cleanUp(deleteDir: false) empties storage directory but retains directory', () {
      final casDir = Directory(p.join(tempDir.path, 'cas_store'));
      final cas = CasPool(casDir);
      final hash = cas.putChunk(Uint8List.fromList([5, 6, 7, 8]));

      expect(casDir.existsSync(), isTrue);
      expect(cas.count, equals(1));

      cas.cleanUp(deleteDir: false);
      expect(casDir.existsSync(), isTrue);
      expect(casDir.listSync().isEmpty, isTrue);
      expect(cas.hasEntry(hash), isFalse);
    });

    test('CasPool.dispose() deletes storage directory', () {
      final casDir = Directory(p.join(tempDir.path, 'cas_store'));
      final cas = CasPool(casDir);
      cas.putChunk(Uint8List.fromList([9, 10, 11]));

      expect(casDir.existsSync(), isTrue);
      cas.dispose();
      expect(casDir.existsSync(), isFalse);
    });

    test('CasPool.count and totalStoredBytes return 0 safely when directory is deleted', () {
      final casDir = Directory(p.join(tempDir.path, 'cas_store_deleted'));
      final cas = CasPool(casDir);
      cas.putChunk(Uint8List.fromList([1, 2, 3]));
      expect(cas.count, equals(1));
      expect(cas.totalStoredBytes, equals(3));

      cas.dispose();
      expect(casDir.existsSync(), isFalse);
      expect(cas.count, equals(0));
      expect(cas.totalStoredBytes, equals(0));
    });

    test('CasPool.putByHash re-creates storage directory if deleted after instantiation', () {
      final casDir = Directory(p.join(tempDir.path, 'cas_recreate'));
      final cas = CasPool(casDir);
      cas.dispose();
      expect(casDir.existsSync(), isFalse);

      final hash = cas.putChunk(Uint8List.fromList([10, 20, 30]));
      expect(casDir.existsSync(), isTrue);
      expect(cas.hasEntry(hash), isTrue);
      expect(cas.getChunk(hash), equals(Uint8List.fromList([10, 20, 30])));
    });

    test('CasPool.dispose() is idempotent and safe to call multiple times', () {
      final casDir = Directory(p.join(tempDir.path, 'cas_idempotent'));
      final cas = CasPool(casDir);
      cas.putChunk(Uint8List.fromList([100, 101]));

      expect(() => cas.dispose(), returnsNormally);
      expect(() => cas.dispose(), returnsNormally);
      expect(casDir.existsSync(), isFalse);
    });

    test('CasPool.inMemory() creates and disposes temporary CAS directory', () {
      final cas = CasPool.inMemory();
      expect(cas.storageDir.existsSync(), isTrue);

      final hash = cas.putChunk(Uint8List.fromList([7, 8, 9]));
      expect(cas.hasEntry(hash), isTrue);

      cas.dispose();
      expect(cas.storageDir.existsSync(), isFalse);
    });
  });

  group('CLI Ingest / BuildCommand Temporary CAS Pool Cleanup', () {
    late Directory tempDir;
    late Directory mockSdkDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('cli_cas_build_test_');
      mockSdkDir = Directory(p.join(tempDir.path, 'mock_sdk'))
        ..createSync(recursive: true);

      // Populate minimal mock SDK files
      File(p.join(mockSdkDir.path, 'version')).writeAsStringSync('3.44.8\n');
      File(p.join(mockSdkDir.path, 'README.md'))
          .writeAsStringSync('# Mock SDK\n');
      File(p.join(mockSdkDir.path, 'bin', 'cache', 'engine.stamp'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('stamp-content-12345\n');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('BuildCommand cleans up temporary CAS subfolder by default while preserving parent directory', () async {
      final casDir = Directory(p.join(tempDir.path, 'temp_cas_pool'));
      final outDb = p.join(tempDir.path, 'out.db');
      final outPack = p.join(tempDir.path, 'out.pack');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(BuildCommand());

      await runner.run([
        'build',
        '3.44.8',
        mockSdkDir.path,
        outDb,
        '-p',
        outPack,
        '--cas-pool',
        casDir.path,
      ]);

      expect(File(outDb).existsSync(), isTrue);
      expect(File(outPack).existsSync(), isTrue);
      expect(
        casDir.existsSync(),
        isTrue,
        reason: 'Parent directory passed to --cas-pool must never be deleted',
      );
      expect(
        casDir.listSync(),
        isEmpty,
        reason: 'Temporary cas_pool_* subfolder should be cleaned up on exit by default',
      );
    });

    test('BuildCommand preserves temporary CAS subfolder when --keep-cas-pool is passed', () async {
      final casDir = Directory(p.join(tempDir.path, 'temp_cas_pool'));
      final outDb = p.join(tempDir.path, 'out.db');
      final outPack = p.join(tempDir.path, 'out.pack');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(BuildCommand());

      await runner.run([
        'build',
        '3.44.8',
        mockSdkDir.path,
        outDb,
        '-p',
        outPack,
        '--cas-pool',
        casDir.path,
        '--keep-cas-pool',
      ]);

      expect(File(outDb).existsSync(), isTrue);
      expect(File(outPack).existsSync(), isTrue);
      expect(
        casDir.existsSync(),
        isTrue,
        reason:
            'Parent directory should be kept when --keep-cas-pool is provided',
      );
      final subfolders = casDir.listSync().whereType<Directory>().toList();
      expect(
        subfolders.isNotEmpty,
        isTrue,
        reason: 'cas_pool_* subfolder should be preserved in parent directory',
      );
      expect(subfolders.first.listSync().isNotEmpty, isTrue);
    });

    test('BuildCommand preserves temporary CAS subfolder when --keep-cas alias is passed', () async {
      final casDir = Directory(p.join(tempDir.path, 'temp_cas_pool'));
      final outDb = p.join(tempDir.path, 'out.db');
      final outPack = p.join(tempDir.path, 'out.pack');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(BuildCommand());

      await runner.run([
        'ingest',
        mockSdkDir.path,
        '-v',
        '3.44.8',
        '-o',
        outDb,
        '-p',
        outPack,
        '--cas-dir',
        casDir.path,
        '--keep-cas',
      ]);

      expect(File(outDb).existsSync(), isTrue);
      expect(File(outPack).existsSync(), isTrue);
      expect(
        casDir.existsSync(),
        isTrue,
        reason: 'CAS pool should be kept when --keep-cas is provided',
      );
      expect(casDir.listSync().isNotEmpty, isTrue);
    });

    test('BuildCommand cleans up default /tmp/cas_pool on ingest', () async {
      final defaultCasDir = Directory(
        p.join(Directory.systemTemp.path, 'cas_pool'),
      );
      final outDb = p.join(tempDir.path, 'out_default.db');
      final outPack = p.join(tempDir.path, 'out_default.pack');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(BuildCommand());

      await runner.run([
        'ingest',
        mockSdkDir.path,
        '-v',
        '3.44.8',
        '-o',
        outDb,
        '-p',
        outPack,
      ]);

      expect(File(outDb).existsSync(), isTrue);
      expect(File(outPack).existsSync(), isTrue);
      expect(
        defaultCasDir.existsSync(),
        isFalse,
        reason: 'Default /tmp/cas_pool must be deleted after ingest',
      );
    });

    test('manifest-build alias preserves temporary CAS directory when --keep-cas-pool is passed', () async {
      final casDir = Directory(p.join(tempDir.path, 'temp_manifest_build_cas'));
      final outDb = p.join(tempDir.path, 'manifest_build.db');
      final outPack = p.join(tempDir.path, 'manifest_build.pack');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(BuildCommand());

      await runner.run([
        'manifest-build',
        '3.44.8',
        mockSdkDir.path,
        outDb,
        '-p',
        outPack,
        '--cas-pool',
        casDir.path,
        '--keep-cas-pool',
      ]);

      expect(File(outDb).existsSync(), isTrue);
      expect(File(outPack).existsSync(), isTrue);
      expect(casDir.existsSync(), isTrue);
      expect(casDir.listSync().isNotEmpty, isTrue);
    });

    test('BuildCommand cleans up temporary CAS subfolder when --no-keep-cas-pool is explicitly passed', () async {
      final casDir = Directory(p.join(tempDir.path, 'temp_nokeep_cas'));
      final outDb = p.join(tempDir.path, 'out_nokeep.db');
      final outPack = p.join(tempDir.path, 'out_nokeep.pack');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(BuildCommand());

      await runner.run([
        'build',
        '3.44.8',
        mockSdkDir.path,
        outDb,
        '-p',
        outPack,
        '--cas-pool',
        casDir.path,
        '--no-keep-cas-pool',
      ]);

      expect(File(outDb).existsSync(), isTrue);
      expect(File(outPack).existsSync(), isTrue);
      expect(casDir.existsSync(), isTrue);
      expect(casDir.listSync(), isEmpty);
    });
  });

  group('CLI InjectCommand Temporary CAS Pool Cleanup', () {
    late Directory tempDir;
    late Directory mockSdkDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('cli_cas_inject_test_');
      mockSdkDir = Directory(p.join(tempDir.path, 'mock_sdk'))
        ..createSync(recursive: true);

      // Populate minimal mock SDK files
      File(p.join(mockSdkDir.path, 'version')).writeAsStringSync('3.44.8\n');
      File(p.join(mockSdkDir.path, 'README.md'))
          .writeAsStringSync('# Mock SDK\n');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test(
      'InjectCommand cleans up temporary CAS subfolder by default',
      () async {
        final casDir = Directory(p.join(tempDir.path, 'inject_cas_pool'));
        final servedDir = p.join(tempDir.path, 'served_releases');

        final runner = CommandRunner<void>('flutter_pack', 'CLI test')
          ..addCommand(InjectCommand());

        await runner.run([
          'inject',
          '3.44.8',
          mockSdkDir.path,
          '--dir',
          servedDir,
          '--cas-pool',
          casDir.path,
        ]);

        final manifestDb = File(
          p.join(servedDir, 'manifests', 'manifest_3.44.8.fb.zst'),
        );
        final packFile = File(p.join(servedDir, 'packs', '3.44.8.pack'));
        expect(manifestDb.existsSync(), isTrue);
        expect(packFile.existsSync(), isTrue);

        expect(casDir.existsSync(), isTrue);
        expect(
          casDir.listSync(),
          isEmpty,
          reason:
              'InjectCommand should clean up cas_pool_* subfolder by default',
        );
      },
    );

    test('InjectCommand preserves temporary CAS directory when --keep-cas-pool is passed', () async {
      final casDir = Directory(p.join(tempDir.path, 'inject_cas_pool'));
      final servedDir = p.join(tempDir.path, 'served_releases');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(InjectCommand());

      await runner.run([
        'inject',
        '3.44.8',
        mockSdkDir.path,
        '--dir',
        servedDir,
        '--cas-pool',
        casDir.path,
        '--keep-cas-pool',
      ]);

      expect(
        casDir.existsSync(),
        isTrue,
        reason: 'CAS pool should be preserved with --keep-cas-pool',
      );
      expect(casDir.listSync().isNotEmpty, isTrue);
    });

    test('InjectCommand preserves temporary CAS directory when --keep-cas alias is passed', () async {
      final casDir = Directory(p.join(tempDir.path, 'inject_cas_pool'));
      final servedDir = p.join(tempDir.path, 'served_releases');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(InjectCommand());

      await runner.run([
        'inject',
        '3.44.8',
        mockSdkDir.path,
        '--dir',
        servedDir,
        '--cas-dir',
        casDir.path,
        '--keep-cas',
      ]);

      expect(
        casDir.existsSync(),
        isTrue,
        reason: 'CAS pool should be preserved with --keep-cas',
      );
      expect(casDir.listSync().isNotEmpty, isTrue);
    });

    test('InjectCommand cleans up default /tmp/cas_pool on inject', () async {
      final defaultCasDir = Directory(
        p.join(Directory.systemTemp.path, 'cas_pool'),
      );
      final servedDir = p.join(tempDir.path, 'served_releases_default');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(InjectCommand());

      await runner.run([
        'inject',
        '3.44.8',
        mockSdkDir.path,
        '--dir',
        servedDir,
      ]);

      expect(
        defaultCasDir.existsSync(),
        isFalse,
        reason: 'Default /tmp/cas_pool must be deleted after inject',
      );
    });

    test('pack alias preserves temporary CAS directory when --keep-cas-pool is passed', () async {
      final casDir = Directory(p.join(tempDir.path, 'pack_cas_keep'));
      final servedDir = p.join(tempDir.path, 'served_pack');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(InjectCommand());

      await runner.run([
        'pack',
        '3.44.8',
        mockSdkDir.path,
        '--dir',
        servedDir,
        '--cas-pool',
        casDir.path,
        '--keep-cas-pool',
      ]);

      expect(casDir.existsSync(), isTrue);
      expect(casDir.listSync().isNotEmpty, isTrue);
    });

    test('InjectCommand cleans up temporary CAS subfolder when --no-keep-cas-pool is passed', () async {
      final casDir = Directory(p.join(tempDir.path, 'inject_cas_nokeep'));
      final servedDir = p.join(tempDir.path, 'served_nokeep');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(InjectCommand());

      await runner.run([
        'inject',
        '3.44.8',
        mockSdkDir.path,
        '--dir',
        servedDir,
        '--cas-pool',
        casDir.path,
        '--no-keep-cas-pool',
      ]);

      expect(casDir.existsSync(), isTrue);
      expect(casDir.listSync(), isEmpty);
    });
  });

  group('Error Recovery & Finally Cleanup Invariants', () {
    late Directory tempDir;
    late Directory badSdkDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('cli_cas_err_test_');
      badSdkDir = Directory(p.join(tempDir.path, 'bad_sdk'))
        ..createSync(recursive: true);
      // SDK without required files or empty
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('BuildCommand cleans up temporary cas_pool_* subfolder while preserving parent directory files', () async {
      final casDir = Directory(p.join(tempDir.path, 'err_cas_pool'))
        ..createSync(recursive: true);
      final sentinelFile = File(p.join(casDir.path, 'dummy_chunk'))
        ..writeAsStringSync('dummy');

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(BuildCommand());

      // Attempting to build with invalid/empty sdkDir will still run through try/finally
      await runner.run([
        'build',
        '1.0.0',
        badSdkDir.path,
        p.join(tempDir.path, 'err.db'),
        '--cas-pool',
        casDir.path,
      ]);

      expect(
        casDir.existsSync(),
        isTrue,
        reason: 'Parent directory must never be deleted',
      );
      expect(
        sentinelFile.existsSync(),
        isTrue,
        reason: 'Existing files in parent directory must never be deleted',
      );
      expect(
        casDir.listSync().whereType<Directory>().where(
          (d) => p.basename(d.path).startsWith('cas_pool_'),
        ),
        isEmpty,
        reason: 'cas_pool_* subfolder must be cleaned up in finally block',
      );
    });
  });

  group('Subprocess CLI Execution', () {
    late Directory tempDir;
    late Directory mockSdkDir;
    final cliScript = p.join(
      Directory.current.path,
      'bin',
      'pachunk_pack.dart',
    );

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('cli_subproc_test_');
      mockSdkDir = Directory(p.join(tempDir.path, 'mock_sdk'))
        ..createSync(recursive: true);

      File(p.join(mockSdkDir.path, 'version')).writeAsStringSync('3.44.8\n');
      File(p.join(mockSdkDir.path, 'pubspec.yaml'))
          .writeAsStringSync('name: mock_flutter\n');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('Subprocess ingest cleans up cas_pool_* subfolder while preserving parent directory', () async {
      final casDir = Directory(p.join(tempDir.path, 'subproc_cas'));
      final outDb = p.join(tempDir.path, 'subproc.db');
      final outPack = p.join(tempDir.path, 'subproc.pack');

      final res = await Process.run(Platform.executable, [
        cliScript,
        'ingest',
        mockSdkDir.path,
        '-v',
        '3.44.8',
        '-o',
        outDb,
        '-p',
        outPack,
        '--cas-pool',
        casDir.path,
      ]);

      expect(res.exitCode, equals(0), reason: 'Process failed: ${res.stderr}');
      expect(File(outDb).existsSync(), isTrue);
      expect(File(outPack).existsSync(), isTrue);
      expect(casDir.existsSync(), isTrue);
      expect(casDir.listSync(), isEmpty);
    });

    test(
      'Subprocess ingest preserves CAS directory with --keep-cas-pool',
      () async {
        final casDir = Directory(p.join(tempDir.path, 'subproc_cas_keep'));
        final outDb = p.join(tempDir.path, 'subproc_keep.db');
        final outPack = p.join(tempDir.path, 'subproc_keep.pack');

        final res = await Process.run(Platform.executable, [
          cliScript,
          'ingest',
          mockSdkDir.path,
          '-v',
          '3.44.8',
          '-o',
          outDb,
          '-p',
          outPack,
          '--cas-pool',
          casDir.path,
          '--keep-cas-pool',
        ]);

        expect(
          res.exitCode,
          equals(0),
          reason: 'Process failed: ${res.stderr}',
        );
        expect(File(outDb).existsSync(), isTrue);
        expect(File(outPack).existsSync(), isTrue);
        expect(casDir.existsSync(), isTrue);
        expect(casDir.listSync().isNotEmpty, isTrue);
      },
    );

    test('Subprocess inject cleans up cas_pool_* subfolder while preserving parent directory', () async {
      final casDir = Directory(p.join(tempDir.path, 'subproc_inject_cas'));
      final servedDir = p.join(tempDir.path, 'subproc_served');

      final res = await Process.run(Platform.executable, [
        cliScript,
        'inject',
        '3.44.8',
        mockSdkDir.path,
        '--dir',
        servedDir,
        '--cas-pool',
        casDir.path,
      ]);

      expect(res.exitCode, equals(0), reason: 'Process failed: ${res.stderr}');
      expect(casDir.existsSync(), isTrue);
      expect(casDir.listSync(), isEmpty);
    });

    test('Subprocess inject preserves CAS directory with --keep-cas', () async {
      final casDir = Directory(p.join(tempDir.path, 'subproc_inject_cas_keep'));
      final servedDir = p.join(tempDir.path, 'subproc_served_keep');

      final res = await Process.run(Platform.executable, [
        cliScript,
        'inject',
        '3.44.8',
        mockSdkDir.path,
        '--dir',
        servedDir,
        '--cas-dir',
        casDir.path,
        '--keep-cas',
      ]);

      expect(res.exitCode, equals(0), reason: 'Process failed: ${res.stderr}');
      expect(casDir.existsSync(), isTrue);
      expect(casDir.listSync().isNotEmpty, isTrue);
    });

    test('CasPool supports cacheInMemory: false and clearMemoryCache()', () {
      final casDir = Directory(p.join(tempDir.path, 'cas_low_mem'));
      final cas = CasPool(casDir);

      final chunk1 = Uint8List.fromList([1, 2, 3, 4, 5]);
      final h1 = cas.putChunk(chunk1, cacheInMemory: false);

      // Verify file exists on disk
      expect(cas.getEntryFile(h1).existsSync(), isTrue);
      expect(cas.hasEntry(h1), isTrue);

      // Read with cacheInMemory: false
      final readBytes = cas.getByHash(h1, cacheInMemory: false);
      expect(readBytes, equals(chunk1));

      // Test clearMemoryCache()
      cas.clearMemoryCache();
      expect(cas.hasEntry(h1), isTrue);
      expect(cas.getChunk(h1, cacheInMemory: false), equals(chunk1));
    });

    test('CasPool.sanitizeHash rejects invalid or path-traversal hashes', () {
      expect(() => CasPool.sanitizeHash('../etc/passwd'), throwsArgumentError);
      expect(
        () => CasPool.sanitizeHash('xxh128:not_a_valid_hex'),
        throwsArgumentError,
      );
      expect(
        CasPool.sanitizeHash('XXH128:00112233445566778899AABBCCDDEEFF'),
        equals('00112233445566778899aabbccddeeff'),
      );
    });

    test('CasPool.stageBytesToDir lazily creates missing directory and heals truncated file', () {
      final nestedCasPath = p.join(tempDir.path, 'nested', 'cas_dir');
      final payload = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
      const hash = '0123456789abcdef0123456789abcdef';

      // 1. Lazy creation when nestedCasPath does not exist
      CasPool.stageBytesToDir(nestedCasPath, hash, payload);
      final staged = File(p.join(nestedCasPath, hash));
      expect(staged.existsSync(), isTrue);
      expect(staged.readAsBytesSync(), equals(payload));

      // 2. Corrupt/truncate the file to wrong size and verify stageBytesToDir heals it
      staged.writeAsBytesSync([1, 2], flush: true);
      CasPool.stageBytesToDir(nestedCasPath, hash, payload);
      expect(staged.readAsBytesSync(), equals(payload));

      // 3. Verify knownStagedHashes short-circuits and records clean hash
      final known = <String>{};
      CasPool.stageBytesToDir(
        nestedCasPath,
        'xxh128:$hash',
        payload,
        knownStagedHashes: known,
      );
      expect(known, contains(hash));
    });

    test('CasPool.stageBytesToDir handles concurrent multi-isolate staging of identical hash without error', () async {
      final casDir = Directory(p.join(tempDir.path, 'stage_race_cas'))
        ..createSync(recursive: true);
      final payload = Uint8List.fromList(
        List.generate(65_536, (i) => i & 0xFF),
      );
      const hash = 'fedcba9876543210fedcba9876543210';
      final dirPath = casDir.path;

      await Future.wait(
        List.generate(
          8,
          (_) => Isolate.run(() {
            for (var i = 0; i < 20; i++) {
              CasPool.stageBytesToDir(dirPath, hash, payload);
            }
          }),
        ),
      );

      final finalFile = File(p.join(dirPath, hash));
      expect(finalFile.existsSync(), isTrue);
      expect(finalFile.readAsBytesSync(), equals(payload));
      final leftovers = casDir.listSync().where((e) => e.path.contains('.tmp'));
      expect(leftovers, isEmpty);
    });

    test('BuildCommand rejects invalid --concurrency and whitespace-only --cas-pool', () async {
      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(BuildCommand());

      await expectLater(
        runner.run([
          'build',
          '3.44.8',
          mockSdkDir.path,
          p.join(tempDir.path, 'invalid_j.db'),
          '-j',
          '0',
        ]),
        throwsA(isA<UsageException>()),
      );

      await expectLater(
        runner.run([
          'build',
          '3.44.8',
          mockSdkDir.path,
          p.join(tempDir.path, 'empty_cas.db'),
          '--cas-pool',
          '   ',
        ]),
        throwsA(isA<CliExitException>()),
      );

      final existingFile = File(p.join(tempDir.path, 'not_a_directory.txt'))
        ..writeAsStringSync('file');
      await expectLater(
        runner.run([
          'build',
          '3.44.8',
          mockSdkDir.path,
          p.join(tempDir.path, 'file_cas.db'),
          '--cas-pool',
          existingFile.path,
        ]),
        throwsA(
          isA<CliExitException>().having(
            (e) => e.message,
            'message',
            contains('points to an existing file, not a directory'),
          ),
        ),
      );
    });
  });
}
