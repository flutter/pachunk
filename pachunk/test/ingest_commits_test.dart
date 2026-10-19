// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../example/ingest_flutter_sdk.dart';

void main() {
  group('example/ingest_flutter_sdk.dart CLI & Ref Resolution Tests', () {
    late Directory tempDir;
    late Directory gitRepo;
    late Directory outputDir;
    final commitHashes = <String>[];
    final tags = ['3.44.7', '3.44.8', '3.44.9', '3.47.0', '3.47.1'];

    setUpAll(() {
      tempDir = Directory.systemTemp.createTempSync('ingest_flutter_sdk_test_');
      gitRepo = Directory(p.join(tempDir.path, 'test_sdk'))..createSync();
      outputDir = Directory(p.join(tempDir.path, 'output'))..createSync();

      Process.runSync('git', [
        'init',
        '-b',
        'master',
      ], workingDirectory: gitRepo.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'test@flutter.dev',
      ], workingDirectory: gitRepo.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'Flutter Test',
      ], workingDirectory: gitRepo.path);

      for (var i = 0; i < tags.length; i++) {
        File(p.join(gitRepo.path, 'version.txt'))
            .writeAsStringSync('Version ${tags[i]}\n');
        Process.runSync('git', ['add', '.'], workingDirectory: gitRepo.path);
        Process.runSync('git', [
          'commit',
          '-m',
          'Commit for ${tags[i]}',
        ], workingDirectory: gitRepo.path);
        Process.runSync('git', [
          'tag',
          tags[i],
        ], workingDirectory: gitRepo.path);

        final revResult = Process.runSync('git', [
          'rev-parse',
          'HEAD',
        ], workingDirectory: gitRepo.path);
        commitHashes.add((revResult.stdout as String).trim());
      }

      Process.runSync('git', [
        'branch',
        'release-branch',
      ], workingDirectory: gitRepo.path);

      Process.runSync('git', [
        'tag',
        '-a',
        'v3.99.0',
        '-m',
        'Annotated release tag',
      ], workingDirectory: gitRepo.path);
    });

    tearDownAll(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    Future<({int exitCode, String stdout, String stderr})> runExample(
      List<String> args, {
      String? sdkDirOverride,
      bool includeDryRun = true,
      Future<void> Function(List<String> packArgs)? packRunner,
    }) async {
      final outBuf = StringBuffer();
      final errBuf = StringBuffer();
      final code = await runIngestFlutterSdk(
        [
          '--sdk-dir=${sdkDirOverride ?? gitRepo.path}',
          '--output-dir=${outputDir.path}',
          if (includeDryRun) '--dry-run',
          ...args,
        ],
        out: outBuf,
        err: errBuf,
        packRunner: packRunner,
      );
      return (
        exitCode: code,
        stdout: outBuf.toString(),
        stderr: errBuf.toString(),
      );
    }

    test(
      '1. Single positional version tag ingests ONLY that single commit',
      () async {
        final res = await runExample(['3.44.8']);
        expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
        expect(res.stdout, contains('Found 1 commit(s) to process'));
        expect(res.stdout, contains(commitHashes[1]));
        expect(res.stdout, isNot(contains(commitHashes[0])));
        expect(res.stdout, isNot(contains(commitHashes[2])));
        expect(res.stdout, contains('Successfully processed 1 commit(s)'));
      },
    );

    test(
      '2. Sequential single version invocations each process exactly 1 commit',
      () async {
        for (var i = 0; i < tags.length; i++) {
          final res = await runExample([tags[i]]);
          expect(res.exitCode, equals(0));
          expect(res.stdout, contains('Found 1 commit(s) to process'));
          expect(res.stdout, contains(commitHashes[i]));
          expect(res.stdout, contains('Successfully processed 1 commit(s)'));
        }
      },
    );

    test(
      '3. Multiple positional arguments process all specified commits in order',
      () async {
        final res = await runExample(['3.44.7', '3.44.9', '3.47.1']);
        expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
        expect(res.stdout, contains('Found 3 commit(s) to process'));
        expect(res.stdout, contains(commitHashes[0]));
        expect(res.stdout, contains(commitHashes[2]));
        expect(res.stdout, contains(commitHashes[4]));
        expect(res.stdout, isNot(contains(commitHashes[1])));
        expect(res.stdout, isNot(contains(commitHashes[3])));
        expect(res.stdout, contains('Successfully processed 3 commit(s)'));
      },
    );

    test('4. --version option ingests only specified version', () async {
      final res1 = await runExample(['--version=3.44.8']);
      expect(res1.exitCode, equals(0));
      expect(res1.stdout, contains('Found 1 commit(s) to process'));
      expect(res1.stdout, contains(commitHashes[1]));

      final res2 = await runExample(['-v', '3.47.0']);
      expect(res2.exitCode, equals(0));
      expect(res2.stdout, contains('Found 1 commit(s) to process'));
      expect(res2.stdout, contains(commitHashes[3]));
    });

    test('5. --commit option ingests only specified commit SHA', () async {
      final res1 = await runExample(['--commit=${commitHashes[2]}']);
      expect(res1.exitCode, equals(0));
      expect(res1.stdout, contains('Found 1 commit(s) to process'));
      expect(res1.stdout, contains(commitHashes[2]));

      final res2 = await runExample(['--commit', commitHashes[3]]);
      expect(res2.exitCode, equals(0));
      expect(res2.stdout, contains('Found 1 commit(s) to process'));
      expect(res2.stdout, contains(commitHashes[3]));
    });

    test('6. Multiple --version and --commit flags are aggregated', () async {
      final res = await runExample([
        '--version=3.44.8',
        '--commit=${commitHashes[3]}',
        '-v',
        '3.47.1',
      ]);
      expect(res.exitCode, equals(0));
      expect(res.stdout, contains('Found 3 commit(s) to process'));
      expect(res.stdout, contains(commitHashes[1]));
      expect(res.stdout, contains(commitHashes[3]));
      expect(res.stdout, contains(commitHashes[4]));
    });

    test(
      '7. Tag with "v" prefix resolves correctly to un-prefixed tag',
      () async {
        final res = await runExample(['v3.44.8']);
        expect(res.exitCode, equals(0));
        expect(res.stdout, contains('Found 1 commit(s) to process'));
        expect(res.stdout, contains(commitHashes[1]));
      },
    );

    test('8. Short SHA resolves correctly to full commit SHA', () async {
      final shortSha = commitHashes[2].substring(0, 8);
      final res = await runExample([shortSha]);
      expect(res.exitCode, equals(0));
      expect(res.stdout, contains('Found 1 commit(s) to process'));
      expect(res.stdout, contains(commitHashes[2]));
    });

    test('9. Branch name resolves correctly', () async {
      final res = await runExample(['release-branch']);
      expect(res.exitCode, equals(0));
      expect(res.stdout, contains('Found 1 commit(s) to process'));
      expect(res.stdout, contains(commitHashes.last));
    });

    test('10. Explicit --count with anchor ref processes N commits ending at anchor', () async {
      final res = await runExample(['--count=3', '3.47.0']);
      expect(res.exitCode, equals(0));
      expect(res.stdout, contains('Found 3 commit(s) to process'));
      expect(res.stdout, contains(commitHashes[1]));
      expect(res.stdout, contains(commitHashes[2]));
      expect(res.stdout, contains(commitHashes[3]));
      expect(res.stdout, isNot(contains(commitHashes[4])));
    });

    test(
      '11. Explicit --count without ref processes N commits ending at HEAD',
      () async {
        final res = await runExample(['-n', '2']);
        expect(res.exitCode, equals(0));
        expect(res.stdout, contains('Found 2 commit(s) to process'));
        expect(res.stdout, contains(commitHashes[3]));
        expect(res.stdout, contains(commitHashes[4]));
      },
    );

    test('12. Default invocation with no ref and no count processes default 4 commits ending at HEAD', () async {
      final res = await runExample([]);
      expect(res.exitCode, equals(0));
      expect(res.stdout, contains('Found 4 commit(s) to process'));
      expect(res.stdout, contains(commitHashes[1]));
      expect(res.stdout, contains(commitHashes[2]));
      expect(res.stdout, contains(commitHashes[3]));
      expect(res.stdout, contains(commitHashes[4]));
    });

    test('13. Help option shows usage and exits with 0', () async {
      final outBuf = StringBuffer();
      final errBuf = StringBuffer();
      final exitCode = await runIngestFlutterSdk(
        ['--help'],
        out: outBuf,
        err: errBuf,
      );
      expect(exitCode, equals(0));
      final stdout = outBuf.toString();
      expect(stdout, contains('Usage: ingest_flutter_sdk.dart [OPTIONS]'));
      expect(stdout, contains('--commit'));
      expect(stdout, contains('--version'));
      expect(stdout, contains('--count'));
    });

    test('14. Unknown option exits with code 1 and error message', () async {
      final res = await runExample(['--invalid-flag-123']);
      expect(res.exitCode, equals(1));
      expect(res.stderr, contains('invalid-flag-123'));
    });

    test(
      '15. Missing option argument exits with code 1 and error message',
      () async {
        final res = await runExample(['--count']);
        expect(res.exitCode, equals(1));
        expect(res.stderr, contains('count'));
      },
    );

    test(
      '16. Non-existent git ref exits with code 1 and error message',
      () async {
        final res = await runExample(['non_existent_ref_xyz']);
        expect(res.exitCode, equals(1));
        expect(
          res.stderr,
          contains("Could not resolve git ref 'non_existent_ref_xyz'"),
        );
      },
    );

    test('17. Non-git directory exits with code 1', () async {
      final nonGitDir = Directory(p.join(tempDir.path, 'not_git'))
        ..createSync();
      final res = await runExample([], sdkDirOverride: nonGitDir.path);
      expect(res.exitCode, equals(1));
      expect(res.stderr, contains('is not a git repository'));
    });

    test(
      '18. End-of-options delimiter (--) allows passing positional refs',
      () async {
        final res = await runExample(['--', '3.44.8']);
        expect(res.exitCode, equals(0));
        expect(res.stdout, contains('Found 1 commit(s) to process'));
        expect(res.stdout, contains(commitHashes[1]));
      },
    );

    test('19. Annotated tag resolves to commit SHA and unprefixed name resolves to v-prefixed tag', () async {
      final res = await runExample(['3.99.0']);
      expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
      expect(res.stdout, contains('Found 1 commit(s) to process'));
      expect(res.stdout, contains(commitHashes.last));
    });

    test('20. Revision expression HEAD~1 resolves correctly', () async {
      final res = await runExample(['HEAD~1']);
      expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
      expect(res.stdout, contains('Found 1 commit(s) to process'));
      expect(res.stdout, contains(commitHashes[3]));
    });

    test('21. Invalid --count values exit with code 1', () async {
      for (final bad in [
        ['--count=0'],
        ['-n', '-5'],
        ['--count=abc'],
      ]) {
        final res = await runExample(bad);
        expect(res.exitCode, equals(1));
        expect(res.stderr, contains('--count must be a positive integer'));
      }
    });

    test(
      '22. Combining --count with multiple commit arguments exits with code 1',
      () async {
        final res = await runExample(['--count=2', '3.44.8', '3.44.9']);
        expect(res.exitCode, equals(1));
        expect(
          res.stderr,
          contains(
            '--count cannot be combined with multiple commit/version arguments',
          ),
        );
      },
    );

    test(
      '23. Compression, strategy, and trace flags are forwarded to packRunner',
      () async {
        final capturedCalls = <List<String>>[];
        final res = await runExample(
          ['--compression=ultra', '--strategy=head', '--trace', '3.44.8'],
          includeDryRun: false,
          packRunner: (packArgs) async {
            capturedCalls.add(packArgs);
          },
        );
        expect(res.exitCode, equals(0));
        expect(capturedCalls, hasLength(1));
        expect(capturedCalls.single, contains('--compression=ultra'));
        expect(capturedCalls.single, contains('--strategy=head'));
        expect(capturedCalls.single, contains('--trace'));
      },
    );

    test('24. Empty string ref argument exits with code 1 and error', () async {
      final res = await runExample(['']);
      expect(res.exitCode, equals(1));
      expect(res.stderr, contains("Could not resolve git ref ''"));
    });

    test('25. Tag alias links are generated for version tags', () async {
      final res = await runExample(['-v', '3.47.0']);
      expect(res.exitCode, equals(0));
      expect(res.stdout, contains('Linking alias 3.47.0 ->'));
      expect(res.stdout, contains('Linking alias v3.47.0 ->'));
    });

    test('26. Git repository cleanliness check aborts on modified files unless --force is given', () async {
      final dirtyRepo = Directory(p.join(tempDir.path, 'dirty_sdk'))
        ..createSync();
      Process.runSync('git', [
        'init',
        '-b',
        'master',
      ], workingDirectory: dirtyRepo.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'test@flutter.dev',
      ], workingDirectory: dirtyRepo.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'Flutter Test',
      ], workingDirectory: dirtyRepo.path);

      final trackedFile = File(p.join(dirtyRepo.path, 'file.txt'))
        ..writeAsStringSync('initial\n');
      Process.runSync('git', ['add', '.'], workingDirectory: dirtyRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'initial',
      ], workingDirectory: dirtyRepo.path);

      trackedFile.writeAsStringSync('modified content\n');

      final abortRes = await runExample(
        ['HEAD'],
        sdkDirOverride: dirtyRepo.path,
        includeDryRun: false,
      );
      expect(abortRes.exitCode, equals(1));
      expect(abortRes.stderr, contains('Staged or modified changes detected'));

      final forceRes = await runExample([
        '--force',
        'HEAD',
      ], sdkDirOverride: dirtyRepo.path);
      expect(forceRes.exitCode, equals(0));
    });

    test('27. Untracked files trigger warning and are cleaned when --clean is specified', () async {
      final untrackedRepo = Directory(p.join(tempDir.path, 'untracked_sdk'))
        ..createSync();
      Process.runSync('git', [
        'init',
        '-b',
        'master',
      ], workingDirectory: untrackedRepo.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'test@flutter.dev',
      ], workingDirectory: untrackedRepo.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'Flutter Test',
      ], workingDirectory: untrackedRepo.path);

      File(p.join(untrackedRepo.path, 'file.txt'))
          .writeAsStringSync('initial\n');
      Process.runSync('git', [
        'add',
        '.',
      ], workingDirectory: untrackedRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'initial',
      ], workingDirectory: untrackedRepo.path);

      final untrackedFile = File(p.join(untrackedRepo.path, 'untracked.txt'))
        ..writeAsStringSync('untracked\n');

      final warnRes = await runExample([
        'HEAD',
      ], sdkDirOverride: untrackedRepo.path);
      expect(warnRes.exitCode, equals(0));
      expect(warnRes.stderr, contains('Untracked files detected'));
      expect(untrackedFile.existsSync(), isTrue);

      final cleanRes = await runExample([
        '--clean',
        'HEAD',
      ], sdkDirOverride: untrackedRepo.path);
      expect(cleanRes.exitCode, equals(0));
      expect(cleanRes.stdout, contains('Cleaning untracked'));
      expect(cleanRes.stdout, contains('[DRY-RUN] git -C'));
      expect(untrackedFile.existsSync(), isTrue);
    });

    test('28. didEngineChange detects engine vs framework commits', () {
      final engineTestRepo = Directory(p.join(tempDir.path, 'engine_test_sdk'))
        ..createSync();
      Process.runSync('git', [
        'init',
        '-b',
        'master',
      ], workingDirectory: engineTestRepo.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'test@flutter.dev',
      ], workingDirectory: engineTestRepo.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'Flutter Test',
      ], workingDirectory: engineTestRepo.path);

      File(p.join(engineTestRepo.path, 'framework.dart'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      Process.runSync('git', [
        'add',
        '.',
      ], workingDirectory: engineTestRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'framework commit',
      ], workingDirectory: engineTestRepo.path);
      final commit1 = Process.runSync('git', [
        'rev-parse',
        'HEAD',
      ], workingDirectory: engineTestRepo.path).stdout.toString().trim();

      File(p.join(engineTestRepo.path, 'DEPS'))
          .writeAsStringSync('vars = {}\n');
      Process.runSync('git', [
        'add',
        '.',
      ], workingDirectory: engineTestRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'deps commit',
      ], workingDirectory: engineTestRepo.path);
      final commit2 = Process.runSync('git', [
        'rev-parse',
        'HEAD',
      ], workingDirectory: engineTestRepo.path).stdout.toString().trim();

      File(p.join(engineTestRepo.path, 'engine', 'src', 'engine.cc'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('// engine\n');
      Process.runSync('git', [
        'add',
        '.',
      ], workingDirectory: engineTestRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'engine commit',
      ], workingDirectory: engineTestRepo.path);
      final commit3 = Process.runSync('git', [
        'rev-parse',
        'HEAD',
      ], workingDirectory: engineTestRepo.path).stdout.toString().trim();

      File(
          p.join(
            engineTestRepo.path,
            'bin',
            'internal',
            'release-candidate-branch.version',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('rc-3.47\n');
      Process.runSync('git', [
        'add',
        '.',
      ], workingDirectory: engineTestRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'rc commit',
      ], workingDirectory: engineTestRepo.path);
      final commit4 = Process.runSync('git', [
        'rev-parse',
        'HEAD',
      ], workingDirectory: engineTestRepo.path).stdout.toString().trim();

      expect(didEngineChange(engineTestRepo.path, commit1), isFalse);
      expect(didEngineChange(engineTestRepo.path, commit2), isTrue);
      expect(didEngineChange(engineTestRepo.path, commit3), isTrue);
      expect(didEngineChange(engineTestRepo.path, commit4), isTrue);
    });

    test('29. extractEngineContentSha extracts content hash in priority order', () {
      final shaTestRepo = Directory(p.join(tempDir.path, 'sha_test_sdk'))
        ..createSync();
      Process.runSync('git', [
        'init',
        '-b',
        'master',
      ], workingDirectory: shaTestRepo.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'test@flutter.dev',
      ], workingDirectory: shaTestRepo.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'Flutter Test',
      ], workingDirectory: shaTestRepo.path);

      // 1. bin/cache/engine.version (lowest)
      File(p.join(shaTestRepo.path, 'bin', 'cache', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('cache_eng_ver_456\n');
      expect(
        extractEngineContentSha(shaTestRepo.path),
        equals('cache_eng_ver_456'),
      );

      // 2. bin/cache/engine.stamp takes precedence over bin/cache/engine.version
      File(p.join(shaTestRepo.path, 'bin', 'cache', 'engine.stamp'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('engine_stamp_hash_888\n');
      expect(
        extractEngineContentSha(shaTestRepo.path),
        equals('engine_stamp_hash_888'),
      );

      // 3. bin/internal/engine.version takes precedence over engine.stamp
      File(p.join(shaTestRepo.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('eng_ver_12345\n');
      expect(
        extractEngineContentSha(shaTestRepo.path),
        equals('eng_ver_12345'),
      );

      // 4. bin/cache/engine_stamp.json takes precedence over engine.version
      File(p.join(shaTestRepo.path, 'bin', 'cache', 'engine_stamp.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{"content_hash": "eng_stamp_content_hash_999"}\n');
      expect(
        extractEngineContentSha(shaTestRepo.path),
        equals('eng_stamp_content_hash_999'),
      );

      // 5. content_aware_hash script takes top precedence on master and release
      final scriptPath = Platform.isWindows
          ? p.join(
              shaTestRepo.path,
              'bin',
              'internal',
              'content_aware_hash.ps1',
            )
          : p.join(
              shaTestRepo.path,
              'bin',
              'internal',
              'content_aware_hash.sh',
            );
      File(scriptPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          Platform.isWindows
              ? 'Write-Output "content_aware_sha_top"\n'
              : '#!/bin/sh\necho "content_aware_sha_top"\n',
        );
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['+x', scriptPath]);
      }
      expect(
        extractEngineContentSha(shaTestRepo.path),
        equals('content_aware_sha_top'),
      );
    });

    test(
      '30. Ingestion creates dual-keying alias links for engine content SHA',
      () async {
        final dualKeyRepo = Directory(p.join(tempDir.path, 'dualkey_test_sdk'))
          ..createSync();
        Process.runSync('git', [
          'init',
          '-b',
          'master',
        ], workingDirectory: dualKeyRepo.path);
        Process.runSync('git', [
          'config',
          'user.email',
          'test@flutter.dev',
        ], workingDirectory: dualKeyRepo.path);
        Process.runSync('git', [
          'config',
          'user.name',
          'Flutter Test',
        ], workingDirectory: dualKeyRepo.path);

        File(p.join(dualKeyRepo.path, 'bin', 'internal', 'engine.version'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('engine_content_sha_abcdef\n');
        File(p.join(dualKeyRepo.path, 'version')).writeAsStringSync('3.44.8\n');
        Process.runSync('git', [
          'add',
          '.',
        ], workingDirectory: dualKeyRepo.path);
        Process.runSync('git', [
          'commit',
          '-m',
          'release 3.44.8',
        ], workingDirectory: dualKeyRepo.path);

        final res = await runExample([
          'HEAD',
        ], sdkDirOverride: dualKeyRepo.path);
        expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
        expect(
          res.stdout,
          contains('Linking alias engine_content_sha_abcdef ->'),
        );
      },
    );

    test('31. Non-dry-run creates real manifest/pack alias links, normalizes slash refs, and extracts per-commit engine hashes', () async {
      final multiRepo = Directory(p.join(tempDir.path, 'multi_commit_sdk'))
        ..createSync();
      Process.runSync('git', [
        'init',
        '-b',
        'master',
      ], workingDirectory: multiRepo.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'test@flutter.dev',
      ], workingDirectory: multiRepo.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'Flutter Test',
      ], workingDirectory: multiRepo.path);

      // Commit 1 with DEPS v1
      File(p.join(multiRepo.path, 'DEPS')).writeAsStringSync('deps_v1\n');
      Process.runSync('git', ['add', '.'], workingDirectory: multiRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'c1',
      ], workingDirectory: multiRepo.path);
      final c1 = Process.runSync('git', [
        'rev-parse',
        'HEAD',
      ], workingDirectory: multiRepo.path).stdout.toString().trim();
      Process.runSync('git', [
        'tag',
        '3.44.8',
      ], workingDirectory: multiRepo.path);

      // Commit 2 with DEPS v2
      File(p.join(multiRepo.path, 'DEPS')).writeAsStringSync('deps_v2\n');
      Process.runSync('git', ['add', '.'], workingDirectory: multiRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'c2',
      ], workingDirectory: multiRepo.path);
      final c2 = Process.runSync('git', [
        'rev-parse',
        'HEAD',
      ], workingDirectory: multiRepo.path).stdout.toString().trim();

      final sha1ForC1 = extractEngineContentSha(multiRepo.path, commit: c1);
      final sha1ForC2 = extractEngineContentSha(multiRepo.path, commit: c2);
      expect(sha1ForC1, isNotNull);
      expect(sha1ForC2, isNotNull);
      expect(sha1ForC1, isNot(equals(sha1ForC2)));

      final realOutDir = Directory(p.join(tempDir.path, 'real_out'))
        ..createSync();
      final res = await runExample(
        ['-o', realOutDir.path, 'refs/tags/3.44.8', c2],
        sdkDirOverride: multiRepo.path,
        includeDryRun: false,
        packRunner: (packArgs) async {
          final vIdx = packArgs.indexOf('-v');
          final v = packArgs[vIdx + 1];
          File(p.join(realOutDir.path, 'manifests', 'manifest_$v.fb.zst'))
              .writeAsStringSync('manifest-$v');
          File(p.join(realOutDir.path, 'packs', '$v.pack'))
              .writeAsStringSync('pack-$v');
        },
      );
      expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');

      for (final alias in ['3.44.8', 'v3.44.8', sha1ForC1!]) {
        final mFile = File(
          p.join(realOutDir.path, 'manifests', 'manifest_$alias.fb.zst'),
        );
        final pFile = File(p.join(realOutDir.path, 'packs', '$alias.pack'));
        expect(mFile.existsSync(), isTrue, reason: 'Missing $alias manifest');
        expect(pFile.existsSync(), isTrue, reason: 'Missing $alias pack');
        expect(mFile.readAsStringSync(), equals('manifest-$c1'));
        expect(pFile.readAsStringSync(), equals('pack-$c1'));
      }
    });

    test('32. --cas-pool (--cas), --keep-cas-pool, and -j/--concurrency flags are validated and forwarded', () async {
      for (final bad in [
        ['-j', '0'],
        ['--concurrency=-2'],
        ['--concurrency=abc'],
      ]) {
        final badRes = await runExample(bad);
        expect(badRes.exitCode, equals(1));
        expect(
          badRes.stderr,
          contains('--concurrency must be a positive integer'),
        );
      }

      final capturedCalls = <List<String>>[];
      final res = await runExample(
        ['--cas=/srv/tmp/cas_custom', '--keep-cas-pool', '-j', '4', '3.44.8'],
        includeDryRun: false,
        packRunner: (packArgs) async {
          capturedCalls.add(packArgs);
        },
      );
      expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
      expect(capturedCalls, hasLength(1));
      expect(capturedCalls.single, contains('--cas-pool=/srv/tmp/cas_custom'));
      expect(capturedCalls.single, contains('--keep-cas-pool'));
      expect(capturedCalls.single, contains('--concurrency=4'));
    });

    test('33. --stable, --beta, --master, --main, and --channel flags validate conflicts and forward --channel', () async {
      for (final conflict in [
        ['--stable', '--beta', '3.44.8'],
        ['--master', '--main', '3.44.8'],
        ['--channel=beta', '--stable', '3.44.8'],
      ]) {
        final bad = await runExample(conflict);
        expect(bad.exitCode, equals(1));
        expect(bad.stderr, contains('Conflicting channel flags'));
      }

      for (final entry in [
        (['--stable', '3.44.8'], 'stable', 'balanced'),
        (['--beta', '3.44.8'], 'beta', 'balanced'),
        (['--master', '3.44.8'], 'master', 'fast'),
        (['--main', '3.44.8'], 'main', 'fast'),
        (['--channel=beta', '3.44.8'], 'beta', 'balanced'),
        (['--stable', '-c', 'fast', '3.44.8'], 'stable', 'fast'),
        (['--beta', '-c', 'ultra', '3.44.8'], 'beta', 'ultra'),
      ]) {
        final captured = <List<String>>[];
        final res = await runExample(
          entry.$1,
          includeDryRun: false,
          packRunner: (packArgs) async {
            captured.add(packArgs);
          },
        );
        expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
        expect(captured.single, contains('--channel=${entry.$2}'));
        expect(captured.single, contains('--compression=${entry.$3}'));
      }
    });
  });
}
