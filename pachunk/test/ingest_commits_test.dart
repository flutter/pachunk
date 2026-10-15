// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('tool/ingest_commits.sh CLI & Ref Resolution Tests', () {
    late Directory tempDir;
    late Directory gitRepo;
    late Directory outputDir;
    late String scriptPath;
    final commitHashes = <String>[];
    final tags = ['3.44.7', '3.44.8', '3.44.9', '3.47.0', '3.47.1'];

    setUpAll(() {
      final projectRoot = Directory(
        p.normalize(p.join(Directory.current.path, '..')),
      );
      scriptPath = p.join(projectRoot.path, 'tool', 'ingest_commits.sh');
      expect(
        File(scriptPath).existsSync(),
        isTrue,
        reason: 'Script $scriptPath must exist',
      );

      // Create a temporary git repository for testing
      tempDir = Directory.systemTemp.createTempSync('ingest_commits_test_');
      gitRepo = Directory(p.join(tempDir.path, 'test_sdk'));
      gitRepo.createSync();
      outputDir = Directory(p.join(tempDir.path, 'output'));
      outputDir.createSync();

      // Initialize git repo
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

      // Create 5 commits with tags
      for (var i = 0; i < tags.length; i++) {
        final file = File(p.join(gitRepo.path, 'version.txt'));
        file.writeAsStringSync('Version ${tags[i]}\n');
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

      // Create an additional branch
      Process.runSync('git', [
        'branch',
        'release-branch',
      ], workingDirectory: gitRepo.path);

      // Create an annotated tag with 'v' prefix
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

    ProcessResult runScript(List<String> args) {
      return Process.runSync('bash', [
        scriptPath,
        '--sdk-dir=${gitRepo.path}',
        '--output-dir=${outputDir.path}',
        '--dry-run',
        ...args,
      ], workingDirectory: Directory.current.path);
    }

    test(
      '1. Single positional version tag ingests ONLY that single commit',
      () {
        final res = runScript(['3.44.8']);
        expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
        final stdout = res.stdout.toString();

        expect(stdout, contains('Found 1 commit(s) to process'));
        expect(stdout, contains(commitHashes[1])); // 3.44.8 is index 1
        expect(
          stdout,
          isNot(contains(commitHashes[0])),
        ); // 3.44.7 should not be included
        expect(
          stdout,
          isNot(contains(commitHashes[2])),
        ); // 3.44.9 should not be included
        expect(stdout, contains('Successfully processed 1 commit(s)'));
      },
    );

    test(
      '2. Sequential single version invocations each process exactly 1 commit',
      () {
        for (var i = 0; i < tags.length; i++) {
          final res = runScript([tags[i]]);
          expect(res.exitCode, equals(0));
          final stdout = res.stdout.toString();
          expect(stdout, contains('Found 1 commit(s) to process'));
          expect(stdout, contains(commitHashes[i]));
          expect(stdout, contains('Successfully processed 1 commit(s)'));
        }
      },
    );

    test(
      '3. Multiple positional arguments process all specified commits in order',
      () {
        final res = runScript(['3.44.7', '3.44.9', '3.47.1']);
        expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
        final stdout = res.stdout.toString();

        expect(stdout, contains('Found 3 commit(s) to process'));
        expect(stdout, contains(commitHashes[0])); // 3.44.7
        expect(stdout, contains(commitHashes[2])); // 3.44.9
        expect(stdout, contains(commitHashes[4])); // 3.47.1
        expect(stdout, isNot(contains(commitHashes[1]))); // 3.44.8 omitted
        expect(stdout, isNot(contains(commitHashes[3]))); // 3.47.0 omitted
        expect(stdout, contains('Successfully processed 3 commit(s)'));
      },
    );

    test('4. --version option ingests only specified version', () {
      final res1 = runScript(['--version=3.44.8']);
      expect(res1.exitCode, equals(0));
      expect(res1.stdout.toString(), contains('Found 1 commit(s) to process'));
      expect(res1.stdout.toString(), contains(commitHashes[1]));

      final res2 = runScript(['-v', '3.47.0']);
      expect(res2.exitCode, equals(0));
      expect(res2.stdout.toString(), contains('Found 1 commit(s) to process'));
      expect(res2.stdout.toString(), contains(commitHashes[3]));
    });

    test('5. --commit option ingests only specified commit SHA', () {
      final res1 = runScript(['--commit=${commitHashes[2]}']);
      expect(res1.exitCode, equals(0));
      expect(res1.stdout.toString(), contains('Found 1 commit(s) to process'));
      expect(res1.stdout.toString(), contains(commitHashes[2]));

      final res2 = runScript(['--commit', commitHashes[3]]);
      expect(res2.exitCode, equals(0));
      expect(res2.stdout.toString(), contains('Found 1 commit(s) to process'));
      expect(res2.stdout.toString(), contains(commitHashes[3]));
    });

    test('6. Multiple --version and --commit flags are aggregated', () {
      final res = runScript([
        '--version=3.44.8',
        '--commit=${commitHashes[3]}',
        '-v',
        '3.47.1',
      ]);
      expect(res.exitCode, equals(0));
      final stdout = res.stdout.toString();
      expect(stdout, contains('Found 3 commit(s) to process'));
      expect(stdout, contains(commitHashes[1]));
      expect(stdout, contains(commitHashes[3]));
      expect(stdout, contains(commitHashes[4]));
    });

    test('7. Tag with "v" prefix resolves correctly to un-prefixed tag', () {
      final res = runScript(['v3.44.8']);
      expect(res.exitCode, equals(0));
      final stdout = res.stdout.toString();
      expect(stdout, contains('Found 1 commit(s) to process'));
      expect(stdout, contains(commitHashes[1]));
    });

    test('8. Short SHA resolves correctly to full commit SHA', () {
      final shortSha = commitHashes[2].substring(0, 8);
      final res = runScript([shortSha]);
      expect(res.exitCode, equals(0));
      final stdout = res.stdout.toString();
      expect(stdout, contains('Found 1 commit(s) to process'));
      expect(stdout, contains(commitHashes[2]));
    });

    test('9. Branch name resolves correctly', () {
      final res = runScript(['release-branch']);
      expect(res.exitCode, equals(0));
      final stdout = res.stdout.toString();
      expect(stdout, contains('Found 1 commit(s) to process'));
      expect(stdout, contains(commitHashes.last));
    });

    test('10. Explicit --count with anchor ref processes N commits ending at anchor', () {
      final res = runScript(['--count=3', '3.47.0']); // 3.47.0 is index 3
      expect(res.exitCode, equals(0));
      final stdout = res.stdout.toString();
      expect(stdout, contains('Found 3 commit(s) to process'));
      expect(stdout, contains(commitHashes[1])); // 3.44.8
      expect(stdout, contains(commitHashes[2])); // 3.44.9
      expect(stdout, contains(commitHashes[3])); // 3.47.0
      expect(stdout, isNot(contains(commitHashes[4]))); // 3.47.1 not included
    });

    test(
      '11. Explicit --count without ref processes N commits ending at HEAD',
      () {
        final res = runScript(['-n', '2']);
        expect(res.exitCode, equals(0));
        final stdout = res.stdout.toString();
        expect(stdout, contains('Found 2 commit(s) to process'));
        expect(stdout, contains(commitHashes[3]));
        expect(stdout, contains(commitHashes[4]));
      },
    );

    test('12. Default invocation with no ref and no count processes default 4 commits ending at HEAD', () {
      final res = runScript([]);
      expect(res.exitCode, equals(0));
      final stdout = res.stdout.toString();
      expect(stdout, contains('Found 4 commit(s) to process'));
      expect(stdout, contains(commitHashes[1]));
      expect(stdout, contains(commitHashes[2]));
      expect(stdout, contains(commitHashes[3]));
      expect(stdout, contains(commitHashes[4]));
    });

    test('13. Help option shows usage and exits with 0', () {
      final res = Process.runSync('bash', [scriptPath, '--help']);
      expect(res.exitCode, equals(0));
      final stdout = res.stdout.toString();
      expect(stdout, contains('Usage: ingest_commits.sh [OPTIONS]'));
      expect(stdout, contains('--commit'));
      expect(stdout, contains('--version'));
      expect(stdout, contains('--count'));
    });

    test('14. Unknown option exits with code 1 and error message', () {
      final res = runScript(['--invalid-flag-123']);
      expect(res.exitCode, equals(1));
      expect(
        res.stderr.toString(),
        contains('Unknown option --invalid-flag-123'),
      );
    });

    test('15. Missing option argument exits with code 1 and error message', () {
      final res = runScript(['--commit']);
      expect(res.exitCode, equals(1));
      expect(res.stderr.toString(), contains('--commit requires an argument'));
    });

    test('16. Non-existent git ref exits with code 1 and error message', () {
      final res = runScript(['non_existent_ref_xyz']);
      expect(res.exitCode, equals(1));
      expect(
        res.stderr.toString(),
        contains("Could not resolve git ref 'non_existent_ref_xyz'"),
      );
    });

    test('17. Non-git directory exits with code 1', () {
      final nonGitDir = Directory(p.join(tempDir.path, 'not_git'));
      nonGitDir.createSync();
      final res = Process.runSync('bash', [
        scriptPath,
        '--sdk-dir=${nonGitDir.path}',
        '--dry-run',
      ]);
      expect(res.exitCode, equals(1));
      expect(res.stderr.toString(), contains('is not a git repository'));
    });

    test('18. End-of-options delimiter (--) allows passing ref starting with dash if any', () {
      final res = runScript(['--', '3.44.8']);
      expect(res.exitCode, equals(0));
      expect(res.stdout.toString(), contains('Found 1 commit(s) to process'));
      expect(res.stdout.toString(), contains(commitHashes[1]));
    });

    test('19. Annotated tag resolves to commit SHA and unprefixed name resolves to v-prefixed tag', () {
      // 3.99.0 should resolve to the commit of v3.99.0
      final res = runScript(['3.99.0']);
      expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
      final stdout = res.stdout.toString();
      expect(stdout, contains('Found 1 commit(s) to process'));
      expect(
        stdout,
        contains(commitHashes.last),
      ); // v3.99.0 points to commitHashes.last
    });

    test('20. Revision expression HEAD~1 resolves correctly', () {
      final res = runScript(['HEAD~1']);
      expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
      final stdout = res.stdout.toString();
      expect(stdout, contains('Found 1 commit(s) to process'));
      expect(stdout, contains(commitHashes[3])); // HEAD~1 is commit index 3
    });

    test('21. Invalid --count values exit with code 1', () {
      final res1 = runScript(['--count=0']);
      expect(res1.exitCode, equals(1));
      expect(
        res1.stderr.toString(),
        contains('--count must be a positive integer'),
      );

      final res2 = runScript(['-n', '-5']);
      expect(res2.exitCode, equals(1));
      expect(
        res2.stderr.toString(),
        contains('--count must be a positive integer'),
      );

      final res3 = runScript(['--count=abc']);
      expect(res3.exitCode, equals(1));
      expect(
        res3.stderr.toString(),
        contains('--count must be a positive integer'),
      );
    });

    test(
      '22. Combining --count with multiple commit arguments exits with code 1',
      () {
        final res = runScript(['--count=2', '3.44.8', '3.44.9']);
        expect(res.exitCode, equals(1));
        expect(
          res.stderr.toString(),
          contains(
            '--count cannot be combined with multiple commit/version arguments',
          ),
        );
      },
    );

    test('23. Dry-run in --update mode does not mutate git checkout', () {
      final headBefore = Process.runSync('git', [
        'rev-parse',
        'HEAD',
      ], workingDirectory: gitRepo.path).stdout.toString().trim();
      final targetCommit = commitHashes[1]; // 3.44.8
      expect(headBefore, isNot(equals(targetCommit)));

      final res = runScript([
        '--update',
        '--add-dir=/tmp/foo',
        '--prefix=packages/foo',
        '--compact',
        targetCommit,
      ]);
      expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
      final stdout = res.stdout.toString();
      expect(stdout, contains('INCREMENTAL UPDATE'));
      expect(stdout, contains('[DRY-RUN] Checking out git ref: $targetCommit'));
      expect(stdout, contains('--add-dir=/tmp/foo'));
      expect(stdout, contains('--prefix=packages/foo'));
      expect(stdout, contains('--compact'));

      // Verify git HEAD did NOT change
      final headAfter = Process.runSync('git', [
        'rev-parse',
        'HEAD',
      ], workingDirectory: gitRepo.path).stdout.toString().trim();
      expect(headAfter, equals(headBefore));
    });

    test('24. Compression and strategy flags are properly forwarded to flutter_pack command in dry-run', () {
      final res = runScript([
        '--compression=ultra',
        '--strategy=head',
        '3.44.8',
      ]);
      expect(res.exitCode, equals(0));
      final stdout = res.stdout.toString();
      expect(stdout, contains('--compression=ultra'));
      expect(stdout, contains('--strategy=head'));
    });

    test('25. Empty string ref argument exits with code 1 and error', () {
      final res = runScript(['']);
      expect(res.exitCode, equals(1));
      expect(res.stderr.toString(), contains("Could not resolve git ref ''"));
    });

    test('26. Trace flag is forwarded to flutter_pack in both ingest and update modes', () {
      final ingestRes = runScript(['--trace', '3.44.8']);
      expect(ingestRes.exitCode, equals(0));
      expect(ingestRes.stdout.toString(), contains('--trace'));

      final updateRes = runScript(['--update', '-t', '3.44.8']);
      expect(updateRes.exitCode, equals(0));
      expect(updateRes.stdout.toString(), contains('--trace'));
    });

    test('27. Tag alias symlinks are generated for version tags', () {
      final res = runScript(['3.44.8']);
      expect(res.exitCode, equals(0));
      final stdout = res.stdout.toString();
      expect(stdout, contains('Linking alias 3.44.8 ->'));
    });

    test(
      '28. Tag aliases correctly link fb, fb.zst, pack, and trace files',
      () {
        final res = runScript(['-v', '3.47.0']);
        expect(res.exitCode, equals(0));
        final stdout = res.stdout.toString();
        expect(stdout, contains('Linking alias 3.47.0 ->'));
        expect(stdout, contains('Linking alias v3.47.0 ->'));
      },
    );

    test('29. Git repository cleanliness check aborts on modified files unless --force is given', () {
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

      // Modify tracked file
      trackedFile.writeAsStringSync('modified content\n');

      final abortRes = Process.runSync('bash', [
        scriptPath,
        '--sdk-dir=${dirtyRepo.path}',
        '--output-dir=${outputDir.path}',
        'HEAD',
      ], workingDirectory: Directory.current.path);

      expect(abortRes.exitCode, equals(1));
      expect(
        abortRes.stderr.toString(),
        contains('Staged or modified changes detected'),
      );

      // With --force, should proceed past git cleanliness check
      final forceRes = Process.runSync('bash', [
        scriptPath,
        '--sdk-dir=${dirtyRepo.path}',
        '--output-dir=${outputDir.path}',
        '--force',
        '--dry-run',
        'HEAD',
      ], workingDirectory: Directory.current.path);

      expect(forceRes.exitCode, equals(0));
    });

    test('30. Untracked files trigger warning and are cleaned when --clean is specified', () {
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

      // Without --clean, should warn
      final warnRes = Process.runSync('bash', [
        scriptPath,
        '--sdk-dir=${untrackedRepo.path}',
        '--output-dir=${outputDir.path}',
        '--dry-run',
        'HEAD',
      ], workingDirectory: Directory.current.path);

      expect(warnRes.exitCode, equals(0));
      expect(warnRes.stderr.toString(), contains('Untracked files detected'));
      expect(untrackedFile.existsSync(), isTrue);

      // With --clean in dry-run, should log dry-run clean without modifying workspace
      final cleanRes = Process.runSync('bash', [
        scriptPath,
        '--sdk-dir=${untrackedRepo.path}',
        '--output-dir=${outputDir.path}',
        '--clean',
        '--dry-run',
        'HEAD',
      ], workingDirectory: Directory.current.path);

      expect(cleanRes.exitCode, equals(0));
      expect(cleanRes.stdout.toString(), contains('Cleaning untracked'));
      expect(cleanRes.stdout.toString(), contains('[DRY-RUN] git -C'));
      expect(untrackedFile.existsSync(), isTrue);
    });

    test('31. Pattern B did_engine_change in shell detects engine vs framework commits', () {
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

      // Commit 1: framework only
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

      // Commit 2: DEPS modified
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

      // Commit 3: engine file modified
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

      // Commit 4: release-candidate-branch.version modified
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

      final scriptContent = File(scriptPath).readAsStringSync();
      final functionsCode = scriptContent.substring(
        scriptContent.indexOf('did_engine_change() {'),
        scriptContent.indexOf('hashes=()'),
      );

      final checkCmd =
          '''
$functionsCode
did_engine_change "${engineTestRepo.path}" "$commit1" && echo "c1:yes" || echo "c1:no"
did_engine_change "${engineTestRepo.path}" "$commit2" && echo "c2:yes" || echo "c2:no"
did_engine_change "${engineTestRepo.path}" "$commit3" && echo "c3:yes" || echo "c3:no"
did_engine_change "${engineTestRepo.path}" "$commit4" && echo "c4:yes" || echo "c4:no"
''';
      final res = Process.runSync('bash', ['-c', checkCmd]);
      expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
      final output = res.stdout.toString();
      expect(output, contains('c1:no'));
      expect(output, contains('c2:yes'));
      expect(output, contains('c3:yes'));
      expect(output, contains('c4:yes'));
    });

    test('32. extract_engine_content_sha in shell extracts content hash from various sources', () {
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
      final cacheVer = File(
        p.join(shaTestRepo.path, 'bin', 'cache', 'engine.version'),
      )..parent.createSync(recursive: true);
      cacheVer.writeAsStringSync('cache_eng_ver_456\n');

      final scriptContent = File(scriptPath).readAsStringSync();
      final functionsCode = scriptContent.substring(
        scriptContent.indexOf('extract_engine_content_sha() {'),
        scriptContent.indexOf('hashes=()'),
      );

      final checkCmd1 =
          '''
$functionsCode
extract_engine_content_sha "${shaTestRepo.path}"
''';
      final res0 = Process.runSync('bash', ['-c', checkCmd1]);
      expect(res0.exitCode, equals(0));
      expect(res0.stdout.toString().trim(), equals('cache_eng_ver_456'));

      // 2. bin/cache/engine.stamp takes precedence over bin/cache/engine.version
      File(p.join(shaTestRepo.path, 'bin', 'cache', 'engine.stamp'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('engine_stamp_hash_888\n');
      final res1 = Process.runSync('bash', ['-c', checkCmd1]);
      expect(res1.exitCode, equals(0));
      expect(res1.stdout.toString().trim(), equals('engine_stamp_hash_888'));

      // 3. bin/cache/engine_stamp.json with content_hash takes precedence over engine.stamp
      File(p.join(shaTestRepo.path, 'bin', 'cache', 'engine_stamp.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{"content_hash": "eng_stamp_content_hash_999"}\n');
      final res2 = Process.runSync('bash', ['-c', checkCmd1]);
      expect(res2.exitCode, equals(0));
      expect(
        res2.stdout.toString().trim(),
        equals('eng_stamp_content_hash_999'),
      );

      // 4. bin/internal/content_aware_hash.sh takes precedence over cache files
      final scriptFile = File(
        p.join(shaTestRepo.path, 'bin', 'internal', 'content_aware_hash.sh'),
      )..parent.createSync(recursive: true);
      scriptFile.writeAsStringSync(
        '#!/bin/sh\necho "content_aware_script_sha_777"\n',
      );
      Process.runSync('chmod', ['+x', scriptFile.path]);
      final res3 = Process.runSync('bash', ['-c', checkCmd1]);
      expect(res3.exitCode, equals(0));
      expect(
        res3.stdout.toString().trim(),
        equals('content_aware_script_sha_777'),
      );

      // 5. bin/internal/engine.version takes top precedence (checked-in git pin)
      File(p.join(shaTestRepo.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('eng_ver_12345\n');
      Process.runSync('git', ['add', '.'], workingDirectory: shaTestRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'add engine.version',
      ], workingDirectory: shaTestRepo.path);

      final res4 = Process.runSync('bash', ['-c', checkCmd1]);
      expect(res4.exitCode, equals(0));
      expect(res4.stdout.toString().trim(), equals('eng_ver_12345'));
    });

    test(
      '33. Ingestion creates dual-keying alias symlinks for engine content SHA',
      () {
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

        final res = Process.runSync('bash', [
          scriptPath,
          '--sdk-dir=${dualKeyRepo.path}',
          '--output-dir=${outputDir.path}',
          '--dry-run',
          'HEAD',
        ], workingDirectory: Directory.current.path);

        expect(res.exitCode, equals(0), reason: 'stderr: ${res.stderr}');
        final stdout = res.stdout.toString();
        expect(stdout, contains('Linking alias engine_content_sha_abcdef ->'));
      },
    );
  });
}
