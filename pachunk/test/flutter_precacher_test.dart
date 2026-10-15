// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/src/cli/pack_cli_runner.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/ci/flutter_precacher.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/manifest_converter.dart';

void main() {
  group('FlutterPrecacher Unit Tests', () {
    late Directory tempDir;
    late Directory sdkDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('precacher_test_');
      sdkDir = Directory(p.join(tempDir.path, 'flutter_sdk'))
        ..createSync(recursive: true);
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Engine Revision Detection: priority order and fallbacks', () {
      // Initially no files -> null
      expect(FlutterPrecacher.readEngineRevision(sdkDir), isNull);

      // 1. Fallback to bin/cache/engine.version (lowest)
      final cacheVersionFile = File(
        p.join(sdkDir.path, 'bin', 'cache', 'engine.version'),
      )..parent.createSync(recursive: true);
      cacheVersionFile.writeAsStringSync('rev_cache_version\n');
      expect(
        FlutterPrecacher.readEngineRevision(sdkDir),
        equals('rev_cache_version'),
      );

      // 2. Higher priority: bin/cache/engine_stamp.json
      final stampJsonFile = File(
        p.join(sdkDir.path, 'bin', 'cache', 'engine_stamp.json'),
      )..parent.createSync(recursive: true);
      stampJsonFile.writeAsStringSync('{"git_revision": "rev_stamp_json"}');
      expect(
        FlutterPrecacher.readEngineRevision(sdkDir),
        equals('rev_stamp_json'),
      );

      // 3. Higher priority: bin/cache/engine.stamp
      final stampFile = File(
        p.join(sdkDir.path, 'bin', 'cache', 'engine.stamp'),
      )..parent.createSync(recursive: true);
      stampFile.writeAsStringSync('rev_engine_stamp\r\n');
      expect(
        FlutterPrecacher.readEngineRevision(sdkDir),
        equals('rev_engine_stamp'),
      );

      // 4. Highest priority: bin/internal/engine.version (checked-in git pin)
      final internalVersionFile = File(
        p.join(sdkDir.path, 'bin', 'internal', 'engine.version'),
      )..parent.createSync(recursive: true);
      internalVersionFile.writeAsStringSync('  rev_internal_version  \n');
      expect(
        FlutterPrecacher.readEngineRevision(sdkDir),
        equals('rev_internal_version'),
      );
    });

    test('Platform Canonicalization', () {
      expect(
        FlutterPrecacher.canonicalPlatformName('windows-x64'),
        equals('windows-x64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('windows-arm64'),
        equals('windows-arm64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('linux-x64'),
        equals('linux-x64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('linux-arm64'),
        equals('linux-arm64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('darwin-x64'),
        equals('darwin-x64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('darwin-arm64'),
        equals('darwin-arm64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('macos-x64'),
        equals('darwin-x64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('macos-arm64'),
        equals('darwin-arm64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('mac-x64'),
        equals('darwin-x64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('mac-arm64'),
        equals('darwin-arm64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('macos'),
        equals('darwin-x64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('macos_arm64'),
        equals('darwin-arm64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('linux_x64'),
        equals('linux-x64'),
      );
      expect(
        FlutterPrecacher.canonicalPlatformName('windows_arm64'),
        equals('windows-arm64'),
      );
    });

    test('Current Host Platform detection', () {
      final host = FlutterPrecacher.currentHostPlatform();
      expect(host, isNotEmpty);
      expect([
        'linux-x64',
        'linux-arm64',
        'darwin-x64',
        'darwin-arm64',
        'windows-x64',
        'windows-arm64',
      ], contains(host));
    });

    test('URL Construction: formats correctly with default and custom baseUrl', () {
      const revision = '235db3e479d2df4cb43cb6e0339d37bbcb901b0f';

      final defaultUrl = FlutterPrecacher.constructArtifactUrl(
        engineRevision: revision,
        platform: 'windows-x64',
      );
      expect(
        defaultUrl,
        equals(
          'https://storage.googleapis.com/flutter_infra_release/flutter/$revision/windows-x64/artifacts.zip',
        ),
      );

      final macUrl = FlutterPrecacher.constructArtifactUrl(
        engineRevision: revision,
        platform: 'macos-arm64',
      );
      expect(
        macUrl,
        equals(
          'https://storage.googleapis.com/flutter_infra_release/flutter/$revision/darwin-arm64/artifacts.zip',
        ),
      );

      final customUrl = FlutterPrecacher.constructArtifactUrl(
        engineRevision: revision,
        platform: 'linux-x64',
        storageBaseUrl: 'https://mirror.flutter.example.com/',
      );
      expect(
        customUrl,
        equals(
          'https://mirror.flutter.example.com/flutter_infra_release/flutter/$revision/linux-x64/artifacts.zip',
        ),
      );
    });

    test('Git Checkout: invokes git with specified ref', () async {
      final executedCommands = <List<String>>[];
      final processRunner =
          (
            String exe,
            List<String> args, {
            String? workingDirectory,
            Map<String, String>? environment,
            bool includeParentEnvironment = true,
            bool runInShell = false,
          }) async {
            executedCommands.add([exe, ...args]);
            return ProcessResult(1234, 0, 'Switched to branch 3.44.8\n', '');
          };

      // Set engine revision so matrix expansion doesn't fail
      File(p.join(sdkDir.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('rev_12345');

      final result = await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdkDir,
        checkoutRef: '3.44.8',
        processRunner: processRunner,
        skipMatrixExpansion: true,
      );

      expect(result.engineRevision, equals('rev_12345'));
      expect(
        executedCommands.any(
          (cmd) =>
              cmd.length == 3 &&
              cmd[0] == 'git' &&
              cmd[1] == 'checkout' &&
              cmd[2] == '3.44.8',
        ),
        isTrue,
      );
    });

    test('Git Checkout: throws ProcessException when git fails', () async {
      final processRunner =
          (
            String exe,
            List<String> args, {
            String? workingDirectory,
            Map<String, String>? environment,
            bool includeParentEnvironment = true,
            bool runInShell = false,
          }) async {
            return ProcessResult(
              1234,
              1,
              '',
              'error: pathspec "invalid_tag" did not match',
            );
          };

      expect(
        () => FlutterPrecacher.prepareAndPrecache(
          sdkDir: sdkDir,
          checkoutRef: 'invalid_tag',
          processRunner: processRunner,
          skipMatrixExpansion: true,
        ),
        throwsA(isA<ProcessException>()),
      );
    });

    test('Tooling Bootstrap & Precache Arguments', () async {
      final executedCommands = <List<String>>[];
      File(FlutterPrecacher.findFlutterExecutable(sdkDir))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('#!/bin/sh\n');

      final processRunner =
          (
            String exe,
            List<String> args, {
            String? workingDirectory,
            Map<String, String>? environment,
            bool includeParentEnvironment = true,
            bool runInShell = false,
          }) async {
            executedCommands.add([exe, ...args]);
            return ProcessResult(1234, 0, 'ok\n', '');
          };

      File(p.join(sdkDir.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('rev_test');

      await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdkDir,
        allPlatforms: true,
        force: true,
        noFuchsia: true,
        processRunner: processRunner,
        skipMatrixExpansion: true,
      );

      expect(executedCommands.any((cmd) => cmd.contains('--version')), isTrue);
      expect(
        executedCommands.any(
          (cmd) =>
              cmd.contains('precache') &&
              cmd.contains('--all-platforms') &&
              cmd.contains('--force') &&
              cmd.contains('--no-fuchsia'),
        ),
        isTrue,
      );
    });

    test('isPlatformPrecached detects existing non-empty artifacts', () {
      expect(
        FlutterPrecacher.isPlatformPrecached(sdkDir, 'windows-x64'),
        isFalse,
      );

      final winDir = Directory(
        p.join(
          sdkDir.path,
          'bin',
          'cache',
          'artifacts',
          'engine',
          'windows-x64',
        ),
      )..createSync(recursive: true);

      // Directory exists but is empty
      expect(
        FlutterPrecacher.isPlatformPrecached(sdkDir, 'windows-x64'),
        isFalse,
      );

      // Non-empty file inside
      File(p.join(winDir.path, 'flutter_windows.dll'))
          .writeAsBytesSync([1, 2, 3, 4]);
      expect(
        FlutterPrecacher.isPlatformPrecached(sdkDir, 'windows-x64'),
        isTrue,
      );
      expect(
        FlutterPrecacher.isPlatformPrecached(sdkDir, 'macos-x64'),
        isFalse,
      );
    });

    test('Non-existent SDK directory throws FileSystemException', () async {
      final nonExistentDir = Directory(p.join(tempDir.path, 'does_not_exist'));
      expect(
        () => FlutterPrecacher.prepareAndPrecache(
          sdkDir: nonExistentDir,
          skipToolingBootstrap: true,
          skipStandardPrecache: true,
        ),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('Missing engine revision gracefully skips matrix expansion', () async {
      // sdkDir exists but has no engine version or stamp
      final result = await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdkDir,
        skipToolingBootstrap: true,
        skipStandardPrecache: true,
      );

      expect(result.engineRevision, isNull);
      expect(result.downloadedPlatforms, isEmpty);
      expect(result.precachedPlatforms, isEmpty);
      expect(result.totalFilesExtracted, equals(0));
    });

    test('Empty archive extraction returns 0 extracted files', () async {
      final targetDir = Directory(p.join(tempDir.path, 'empty_target'))
        ..createSync();
      final count = await FlutterPrecacher.extractEngineArtifacts(
        archiveBytes: Uint8List(0),
        targetDir: targetDir,
      );
      expect(count, equals(0));
    });
  });

  group('Multi-Host Matrix HTTP Download & Unroll', () {
    late Directory tempDir;
    late Directory sdkDir;
    late HttpServer mockServer;
    late String serverBaseUrl;
    const engineRev = 'abc123rev';

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('precacher_http_test_');
      sdkDir = Directory(p.join(tempDir.path, 'flutter_sdk'))
        ..createSync(recursive: true);

      File(p.join(sdkDir.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(engineRev);

      // Create deterministic mock artifacts.zip for testing
      final winEntries = [
        ArchiveEntry(
          name: 'flutter_windows.dll',
          data: Uint8List.fromList([0x4D, 0x5A, 0x90, 0x00, 1, 2, 3, 4]),
          mode: 0x1ED, // 0755
        ),
        ArchiveEntry(
          name: 'windows-x64/icudtl.dat',
          data: Uint8List.fromList([0x49, 0x43, 0x55, 0x00, 5, 6, 7, 8]),
          mode: 0x1A4, // 0644
        ),
      ];
      final winZip = ArchiveUtil.createDeterministicZip(winEntries);

      final linuxEntries = [
        ArchiveEntry(
          name: 'libflutter_linux_gtk.so',
          data: Uint8List.fromList([0x7F, 0x45, 0x4C, 0x46, 10, 11, 12, 13]),
          mode: 0x1ED, // 0755
        ),
        ArchiveEntry(
          name: 'flutter_tester',
          data: Uint8List.fromList([0x7F, 0x45, 0x4C, 0x46, 20, 21, 22, 23]),
          mode: 0x1ED, // 0755
        ),
      ];
      final linuxZip = ArchiveUtil.createDeterministicZip(linuxEntries);

      final macEntries = [
        ArchiveEntry(
          name: 'FlutterMacOS.framework/Versions/A/FlutterMacOS',
          data: Uint8List.fromList([0xFE, 0xED, 0xFA, 0xCF, 30, 31, 32, 33]),
          mode: 0x1ED, // 0755
        ),
        ArchiveEntry(
          name: 'FlutterMacOS.framework/Resources/Info.plist',
          data: Uint8List.fromList(
            utf8.encode('<plist version="1.0"></plist>'),
          ),
          mode: 0x1A4, // 0644
        ),
      ];
      final macZip = ArchiveUtil.createDeterministicZip(macEntries);

      // Start local HTTP server serving mock artifacts.zip
      mockServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      serverBaseUrl = 'http://${mockServer.address.address}:${mockServer.port}';

      mockServer.listen((HttpRequest request) {
        final path = request.uri.path;
        if (path.contains('/windows-x64/artifacts.zip')) {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType('application', 'zip')
            ..add(winZip)
            ..close();
        } else if (path.contains('/linux-x64/artifacts.zip')) {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType('application', 'zip')
            ..add(linuxZip)
            ..close();
        } else if (path.contains('/darwin-arm64/artifacts.zip')) {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType('application', 'zip')
            ..add(macZip)
            ..close();
        } else {
          request.response
            ..statusCode = HttpStatus.notFound
            ..write('Not Found: $path')
            ..close();
        }
      });
    });

    tearDown(() async {
      await mockServer.close(force: true);
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Downloads and unrolls multi-host engine archives with effective permissions', () async {
      final customMatrix = ['windows-x64', 'linux-x64', 'darwin-arm64'];

      final result = await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdkDir,
        storageBaseUrl: serverBaseUrl,
        hostMatrix: customMatrix,
        skipToolingBootstrap: true,
        skipStandardPrecache: true,
      );

      expect(result.engineRevision, equals(engineRev));
      expect(
        result.downloadedPlatforms,
        containsAll(['windows-x64', 'linux-x64', 'darwin-arm64']),
      );
      expect(
        result.precachedPlatforms,
        containsAll(['windows-x64', 'linux-x64', 'darwin-arm64']),
      );
      expect(result.totalFilesExtracted, equals(6));
      expect(result.totalBytesDownloaded, greaterThan(0));

      // Verify Windows engine files
      final winDll = File(
        p.join(
          sdkDir.path,
          'bin',
          'cache',
          'artifacts',
          'engine',
          'windows-x64',
          'flutter_windows.dll',
        ),
      );
      expect(winDll.existsSync(), isTrue);
      expect(winDll.lengthSync(), equals(8));

      // Verify Linux engine files & executable mode bits
      final linuxSo = File(
        p.join(
          sdkDir.path,
          'bin',
          'cache',
          'artifacts',
          'engine',
          'linux-x64',
          'libflutter_linux_gtk.so',
        ),
      );
      expect(linuxSo.existsSync(), isTrue);
      if (!Platform.isWindows) {
        final stat = linuxSo.statSync();
        // Mode includes executable bit (0x1ED / 0755 or 0111)
        expect(
          stat.mode & 0x49,
          greaterThan(0),
        ); // 0x49 = 0111 (x bit for u, g, o)
      }

      // Verify macOS framework files & nested structure
      final macBinary = File(
        p.join(
          sdkDir.path,
          'bin',
          'cache',
          'artifacts',
          'engine',
          'darwin-arm64',
          'FlutterMacOS.framework',
          'Versions',
          'A',
          'FlutterMacOS',
        ),
      );
      expect(macBinary.existsSync(), isTrue);

      final macPlist = File(
        p.join(
          sdkDir.path,
          'bin',
          'cache',
          'artifacts',
          'engine',
          'darwin-arm64',
          'FlutterMacOS.framework',
          'Resources',
          'Info.plist',
        ),
      );
      expect(macPlist.existsSync(), isTrue);
      expect(macPlist.readAsStringSync(), contains('<plist version="1.0">'));
    });

    test('Skips already precached platforms when force: false and re-downloads when force: true', () async {
      final customMatrix = ['windows-x64'];

      // First run: downloads windows-x64
      final result1 = await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdkDir,
        storageBaseUrl: serverBaseUrl,
        hostMatrix: customMatrix,
        force: false,
        skipToolingBootstrap: true,
        skipStandardPrecache: true,
      );
      expect(result1.downloadedPlatforms, contains('windows-x64'));
      expect(result1.skippedPlatforms, isEmpty);

      // Second run with force: false -> skipped
      final result2 = await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdkDir,
        storageBaseUrl: serverBaseUrl,
        hostMatrix: customMatrix,
        force: false,
        skipToolingBootstrap: true,
        skipStandardPrecache: true,
      );
      expect(result2.downloadedPlatforms, isEmpty);
      expect(result2.skippedPlatforms, contains('windows-x64'));

      // Third run with force: true -> re-downloaded
      final result3 = await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdkDir,
        storageBaseUrl: serverBaseUrl,
        hostMatrix: customMatrix,
        force: true,
        skipToolingBootstrap: true,
        skipStandardPrecache: true,
      );
      expect(result3.downloadedPlatforms, contains('windows-x64'));
      expect(result3.skippedPlatforms, isEmpty);
    });

    test(
      'Handles 404 HTTP errors gracefully without breaking matrix',
      () async {
        // Matrix includes a missing platform on server (e.g. windows-arm64) and a valid one
        final customMatrix = ['windows-x64', 'windows-arm64'];

        final result = await FlutterPrecacher.prepareAndPrecache(
          sdkDir: sdkDir,
          storageBaseUrl: serverBaseUrl,
          hostMatrix: customMatrix,
          skipToolingBootstrap: true,
          skipStandardPrecache: true,
        );

        expect(result.downloadedPlatforms, contains('windows-x64'));
        expect(result.failedPlatforms.containsKey('windows-arm64'), isTrue);
        expect(result.failedPlatforms['windows-arm64'], contains('404'));
      },
    );

    test('downloadArtifact throws HttpException on HTTP 500 error', () async {
      final uri = Uri.parse('$serverBaseUrl/non_existent_500');
      expect(
        () => FlutterPrecacher.downloadArtifact(uri),
        throwsA(isA<HttpException>()),
      );
    });

    test('extractEngineArtifacts prevents zip-slip path traversal', () async {
      final maliciousEntries = [
        ArchiveEntry(
          name: 'valid_engine.dll',
          data: Uint8List.fromList([1, 2, 3, 4]),
        ),
        ArchiveEntry(
          name: '../escaped_file.txt',
          data: Uint8List.fromList([5, 6, 7, 8]),
        ),
        ArchiveEntry(
          name: '../../root_escape.txt',
          data: Uint8List.fromList([9, 10, 11, 12]),
        ),
      ];
      expect(
        () => ArchiveUtil.createDeterministicZip(maliciousEntries),
        throwsArgumentError,
      );
      final maliciousZip = ArchiveUtil.createDeterministicZip(
        maliciousEntries,
        allowUnsafeEntryNames: true,
      );
      final targetDir = Directory(p.join(tempDir.path, 'safe_target'))
        ..createSync();

      final extracted = await FlutterPrecacher.extractEngineArtifacts(
        archiveBytes: maliciousZip,
        targetDir: targetDir,
      );

      expect(extracted, equals(1));
      expect(
        File(p.join(targetDir.path, 'valid_engine.dll')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(tempDir.path, 'escaped_file.txt')).existsSync(),
        isFalse,
      );
      expect(
        File(p.join(tempDir.path, 'root_escape.txt')).existsSync(),
        isFalse,
      );
    });

    test('prepareAndPrecache falls back to single host when allPlatforms and allTargets are false', () async {
      final host = FlutterPrecacher.currentHostPlatform();
      final result = await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdkDir,
        storageBaseUrl: serverBaseUrl,
        allPlatforms: false,
        allTargets: false,
        skipToolingBootstrap: true,
        skipStandardPrecache: true,
      );

      // Only current host is attempted for engine and dart-sdk
      expect(
        result.downloadedPlatforms.length +
            result.skippedPlatforms.length +
            result.failedPlatforms.length,
        equals(2),
      );
      expect(
        result.precachedPlatforms.contains(host) ||
            result.failedPlatforms.containsKey(host),
        isTrue,
      );
      expect(
        result.precachedPlatforms.contains('dart-sdk-$host') ||
            result.failedPlatforms.containsKey('dart-sdk-$host'),
        isTrue,
      );
    });
  });

  group('CLI Flag Parsing Tests', () {
    test('BuildCommand parses all precache and multi-host flags', () {
      final runner = CommandRunner<void>('flutter_pack', 'test runner')
        ..addCommand(BuildCommand());

      final results = runner.argParser.commands['build']!.parse([
        '3.44.8',
        '/tmp/sdk',
        '--precache',
        '--force-precache',
        '--all-platforms',
        '--all-targets',
        '--no-fuchsia',
        '--checkout',
        'tags/3.44.8',
      ]);

      expect(results['precache'], isTrue);
      expect(results['force-precache'], isTrue);
      expect(results['all-platforms'], isTrue);
      expect(results['all-targets'], isTrue);
      expect(results['no-fuchsia'], isTrue);
      expect(results['checkout'], equals('tags/3.44.8'));
    });

    test('BuildCommand defaults for precache flags', () {
      final runner = CommandRunner<void>('flutter_pack', 'test runner')
        ..addCommand(BuildCommand());

      final results = runner.argParser.commands['build']!.parse([
        '3.44.8',
        '/tmp/sdk',
      ]);

      expect(results['precache'], isFalse);
      expect(results['force-precache'], isFalse);
      expect(results['all-platforms'], isTrue);
      expect(results['all-targets'], isTrue);
      expect(results['no-fuchsia'], isTrue);
      expect(results['checkout'], isNull);
    });

    test('InjectCommand parses all precache and multi-host flags', () {
      final runner = CommandRunner<void>('flutter_pack', 'test runner')
        ..addCommand(InjectCommand());

      final results = runner.argParser.commands['inject']!.parse([
        '3.44.8',
        '/tmp/sdk',
        '--checkout',
        'release-candidate',
        '--force-precache',
      ]);

      expect(results['checkout'], equals('release-candidate'));
      expect(results['force-precache'], isTrue);
      expect(results['all-platforms'], isTrue);
      expect(results['all-targets'], isTrue);
      expect(results['no-fuchsia'], isTrue);
    });

    test('CLI Help text includes all precache flags', () {
      final buildCmd = BuildCommand();
      expect(buildCmd.argParser.options.containsKey('precache'), isTrue);
      expect(buildCmd.argParser.options.containsKey('force-precache'), isTrue);
      expect(buildCmd.argParser.options.containsKey('all-platforms'), isTrue);
      expect(buildCmd.argParser.options.containsKey('all-targets'), isTrue);
      expect(buildCmd.argParser.options.containsKey('no-fuchsia'), isTrue);
      expect(buildCmd.argParser.options.containsKey('checkout'), isTrue);

      final injectCmd = InjectCommand();
      expect(injectCmd.argParser.options.containsKey('precache'), isTrue);
      expect(injectCmd.argParser.options.containsKey('force-precache'), isTrue);
      expect(injectCmd.argParser.options.containsKey('all-platforms'), isTrue);
      expect(injectCmd.argParser.options.containsKey('all-targets'), isTrue);
      expect(injectCmd.argParser.options.containsKey('no-fuchsia'), isTrue);
      expect(injectCmd.argParser.options.containsKey('checkout'), isTrue);
    });
  });

  group('Integration: FlutterPrecacher with CiManifestBuilder', () {
    late Directory tempDir;
    late Directory sdkDir;
    late Directory casDir;
    late HttpServer mockServer;
    late String serverBaseUrl;
    const engineRev = 'release_hash_123';

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync(
        'precacher_manifest_integration_',
      );
      sdkDir = Directory(p.join(tempDir.path, 'flutter_sdk'))
        ..createSync(recursive: true);
      casDir = Directory(p.join(tempDir.path, 'cas_pool'))
        ..createSync(recursive: true);

      // Create base Flutter SDK files
      File(p.join(sdkDir.path, 'version')).writeAsStringSync('3.44.8');
      File(p.join(sdkDir.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(engineRev);
      File(p.join(sdkDir.path, 'packages', 'flutter', 'pubspec.yaml'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('name: flutter\n');

      // Create mock engine archives for Windows, Linux, and macOS
      final winEntries = [
        ArchiveEntry(
          name: 'flutter_windows.dll',
          data: Uint8List.fromList(List.generate(1024, (i) => (i * 7) & 0xFF)),
          mode: 0x1ED,
        ),
      ];
      final linuxEntries = [
        ArchiveEntry(
          name: 'libflutter_linux_gtk.so',
          data: Uint8List.fromList(List.generate(2048, (i) => (i * 11) & 0xFF)),
          mode: 0x1ED,
        ),
      ];
      final macEntries = [
        ArchiveEntry(
          name: 'FlutterMacOS.framework/FlutterMacOS',
          data: Uint8List.fromList(List.generate(4096, (i) => (i * 13) & 0xFF)),
          mode: 0x1ED,
        ),
      ];

      mockServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      serverBaseUrl = 'http://${mockServer.address.address}:${mockServer.port}';
      mockServer.listen((HttpRequest request) {
        final path = request.uri.path;
        if (path.contains('/windows-x64/artifacts.zip')) {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType('application', 'zip')
            ..add(ArchiveUtil.createDeterministicZip(winEntries))
            ..close();
        } else if (path.contains('/linux-x64/artifacts.zip')) {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType('application', 'zip')
            ..add(ArchiveUtil.createDeterministicZip(linuxEntries))
            ..close();
        } else if (path.contains('/darwin-x64/artifacts.zip')) {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType('application', 'zip')
            ..add(ArchiveUtil.createDeterministicZip(macEntries))
            ..close();
        } else {
          request.response
            ..statusCode = HttpStatus.notFound
            ..close();
        }
      });
    });

    tearDown(() async {
      await mockServer.close(force: true);
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Precaches multi-host matrix and generates release manifest with all engine files', () async {
      final precacheResult = await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdkDir,
        storageBaseUrl: serverBaseUrl,
        hostMatrix: ['windows-x64', 'linux-x64', 'darwin-x64'],
        skipToolingBootstrap: true,
        skipStandardPrecache: true,
      );

      expect(precacheResult.downloadedPlatforms.length, equals(3));
      expect(precacheResult.totalFilesExtracted, equals(3));

      // Build FlatBuffer manifest
      final casPool = CasPool(casDir);
      final outDbPath = p.join(tempDir.path, 'manifest_3.44.8.fb.zst');
      final outPackPath = p.join(tempDir.path, '3.44.8.pack');

      final builder = CiManifestBuilder(
        casPool: casPool,
        compression: CompressionLevel.fast,
      );

      final buildResult = await builder.buildManifest(
        sourceDir: sdkDir,
        version: '3.44.8',
        outputDbPath: outDbPath,
        outputPackPath: outPackPath,
      );

      expect(File(outDbPath).existsSync(), isTrue);
      expect(File(outPackPath).existsSync(), isTrue);
      expect(
        buildResult.totalFiles,
        greaterThanOrEqualTo(5),
      ); // version, engine.version, flutter pubspec, 3 engine files

      // Load and verify FlatBuffer manifest contents
      final manifest = ManifestConverter.load(outDbPath);

      expect(manifest.releaseId, equals('3.44.8'));

      final paths = manifest.artifacts.map((a) => a.path).toList();
      expect(
        paths.any(
          (p) => p.contains('artifacts/engine/windows-x64/flutter_windows.dll'),
        ),
        isTrue,
      );
      expect(
        paths.any(
          (p) =>
              p.contains('artifacts/engine/linux-x64/libflutter_linux_gtk.so'),
        ),
        isTrue,
      );
      expect(
        paths.any(
          (p) => p.contains(
            'artifacts/engine/darwin-x64/FlutterMacOS.framework/FlutterMacOS',
          ),
        ),
        isTrue,
      );

      casPool.dispose();
    });
  });

  group('Pattern B Engine Change Detection & Content SHA Tests', () {
    late Directory tempDir;
    late Directory gitDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('pattern_b_test_');
      gitDir = Directory(p.join(tempDir.path, 'git_sdk'))
        ..createSync(recursive: true);
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Pattern B Regex matching rules', () {
      final regex = FlutterPrecacher.kPatternBEngineChangeRegex;

      // Positive matches: DEPS, engine/**, bin/internal/release-candidate-branch.version
      expect(regex.hasMatch('DEPS'), isTrue);
      expect(
        regex.hasMatch('engine/src/flutter/shell/common/engine.cc'),
        isTrue,
      );
      expect(regex.hasMatch('engine/DEPS'), isTrue);
      expect(regex.hasMatch('engine/flutter/lib/ui/ui.dart'), isTrue);
      expect(
        regex.hasMatch('bin/internal/release-candidate-branch.version'),
        isTrue,
      );

      // Negative matches: framework, tools, unrelated files
      expect(
        regex.hasMatch('packages/flutter/lib/src/widgets/framework.dart'),
        isFalse,
      );
      expect(regex.hasMatch('bin/cache/flutter_tools.snapshot'), isFalse);
      expect(regex.hasMatch('bin/internal/engine.version'), isFalse);
      expect(regex.hasMatch('bin/cache/engine_stamp.json'), isFalse);
      expect(regex.hasMatch('README.md'), isFalse);
      expect(regex.hasMatch('dev/bots/test.dart'), isFalse);
      expect(regex.hasMatch('engine_stamp.json'), isFalse);
    });

    test(
      'didEngineChangeInCommit detects engine changes from git diff-tree',
      () async {
        final runnerEngineChange =
            (
              String exe,
              List<String> args, {
              String? workingDirectory,
              Map<String, String>? environment,
              bool includeParentEnvironment = true,
              bool runInShell = false,
            }) async {
              expect(exe, equals('git'));
              expect(args, contains('diff-tree'));
              expect(args, contains('--name-only'));
              return ProcessResult(
                1001,
                0,
                'packages/flutter/pubspec.yaml\nengine/src/flutter/shell/platform/embedder/embedder.cc\n',
                '',
              );
            };

        final changed = await FlutterPrecacher.didEngineChangeInCommit(
          gitDir: gitDir,
          commitSha: 'a6d9dcd729e16d9c85a223105a4772c7dcdc613e',
          processRunner: runnerEngineChange,
        );
        expect(changed, isTrue);

        final runnerDepsChange =
            (
              String exe,
              List<String> args, {
              String? workingDirectory,
              Map<String, String>? environment,
              bool includeParentEnvironment = true,
              bool runInShell = false,
            }) async {
              return ProcessResult(1002, 0, 'DEPS\n', '');
            };

        final depsChanged = await FlutterPrecacher.didEngineChangeInCommit(
          gitDir: gitDir,
          commitSha: 'b123456',
          processRunner: runnerDepsChange,
        );
        expect(depsChanged, isTrue);

        final runnerRcBranchChange =
            (
              String exe,
              List<String> args, {
              String? workingDirectory,
              Map<String, String>? environment,
              bool includeParentEnvironment = true,
              bool runInShell = false,
            }) async {
              return ProcessResult(
                1003,
                0,
                'bin/internal/release-candidate-branch.version\n',
                '',
              );
            };

        final rcChanged = await FlutterPrecacher.didEngineChangeInCommit(
          gitDir: gitDir,
          commitSha: 'c789012',
          processRunner: runnerRcBranchChange,
        );
        expect(rcChanged, isTrue);

        final runnerFrameworkOnlyChange =
            (
              String exe,
              List<String> args, {
              String? workingDirectory,
              Map<String, String>? environment,
              bool includeParentEnvironment = true,
              bool runInShell = false,
            }) async {
              return ProcessResult(
                1004,
                0,
                'packages/flutter/lib/src/material/button.dart\npackages/flutter_tools/lib/runner.dart\n',
                '',
              );
            };

        final frameworkOnlyChanged =
            await FlutterPrecacher.didEngineChangeInCommit(
              gitDir: gitDir,
              commitSha: 'd345678',
              processRunner: runnerFrameworkOnlyChange,
            );
        expect(frameworkOnlyChanged, isFalse);
      },
    );

    test(
      'didEngineChangeInCommit throws ProcessException on git error',
      () async {
        final runnerError =
            (
              String exe,
              List<String> args, {
              String? workingDirectory,
              Map<String, String>? environment,
              bool includeParentEnvironment = true,
              bool runInShell = false,
            }) async {
              return ProcessResult(1005, 128, '', 'fatal: bad object deadbeef');
            };

        expect(
          () => FlutterPrecacher.didEngineChangeInCommit(
            gitDir: gitDir,
            commitSha: 'deadbeef',
            processRunner: runnerError,
          ),
          throwsA(isA<ProcessException>()),
        );
      },
    );

    test('readEngineContentSha priority order and resolution', () {
      // 1. Initially null
      expect(FlutterPrecacher.readEngineContentSha(gitDir), isNull);

      // 2. cache/engine.version (lowest file priority)
      final cacheVerFile = File(
        p.join(gitDir.path, 'bin', 'cache', 'engine.version'),
      )..parent.createSync(recursive: true);
      cacheVerFile.writeAsStringSync('cache_ver_hash');
      expect(
        FlutterPrecacher.readEngineContentSha(gitDir),
        equals('cache_ver_hash'),
      );

      // 3. cache/engine.stamp
      final stampFile = File(
        p.join(gitDir.path, 'bin', 'cache', 'engine.stamp'),
      )..parent.createSync(recursive: true);
      stampFile.writeAsStringSync('stamp_hash');
      expect(
        FlutterPrecacher.readEngineContentSha(gitDir),
        equals('stamp_hash'),
      );

      // 4. internal/engine.version (release branch engine commit pin)
      final internalVerFile = File(
        p.join(gitDir.path, 'bin', 'internal', 'engine.version'),
      )..parent.createSync(recursive: true);
      internalVerFile.writeAsStringSync('internal_ver_hash');
      expect(
        FlutterPrecacher.readEngineContentSha(gitDir),
        equals('internal_ver_hash'),
      );

      // 5. cache/engine_stamp.json (git_revision)
      final stampJsonFile = File(
        p.join(gitDir.path, 'bin', 'cache', 'engine_stamp.json'),
      )..parent.createSync(recursive: true);
      stampJsonFile.writeAsStringSync('{"git_revision": "git_rev_from_json"}');
      expect(
        FlutterPrecacher.readEngineContentSha(gitDir),
        equals('git_rev_from_json'),
      );

      // 6. cache/engine_stamp.json (content_hash)
      stampJsonFile.writeAsStringSync(
        '{"content_hash": "content_aware_from_json"}',
      );
      expect(
        FlutterPrecacher.readEngineContentSha(gitDir),
        equals('content_aware_from_json'),
      );

      // 7. content_aware_hash script (highest priority on master and release)
      final scriptPath = Platform.isWindows
          ? p.join(gitDir.path, 'bin', 'internal', 'content_aware_hash.ps1')
          : p.join(gitDir.path, 'bin', 'internal', 'content_aware_hash.sh');
      final scriptFile = File(scriptPath)..parent.createSync(recursive: true);
      scriptFile.writeAsStringSync(
        Platform.isWindows
            ? 'Write-Output "script_engine_content_sha"\n'
            : '#!/bin/sh\necho "script_engine_content_sha"\n',
      );
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['+x', scriptPath]);
      }
      expect(
        FlutterPrecacher.readEngineContentSha(gitDir),
        equals('script_engine_content_sha'),
      );
    });

    test('isPlatformPrecached and isDartSdkPlatformPrecached invalidate cache when engineRevision changes across commits', () async {
      final sdk = Directory(p.join(tempDir.path, 'multi_commit_sdk'))
        ..createSync(recursive: true);
      final engineVerFile =
          File(p.join(sdk.path, 'bin', 'internal', 'engine.version'))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('rev_commit_1');

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://${server.address.address}:${server.port}';
      final requestedPaths = <String>[];

      server.listen((req) {
        requestedPaths.add(req.uri.path);
        final isRev2 = req.uri.path.contains('rev_commit_2');
        final entries = req.uri.path.contains('dart-sdk-')
            ? [
                ArchiveEntry(
                  name: 'dart-sdk/version',
                  data: Uint8List.fromList(
                    utf8.encode(isRev2 ? '3.11.2' : '3.11.1'),
                  ),
                ),
              ]
            : [
                ArchiveEntry(
                  name: 'flutter_tester',
                  data: Uint8List.fromList(isRev2 ? [9, 9, 9] : [1, 1, 1]),
                ),
              ];
        req.response
          ..statusCode = HttpStatus.ok
          ..add(ArchiveUtil.createDeterministicZip(entries))
          ..close();
      });

      try {
        // Commit 1: downloads both engine and dart-sdk for linux-x64 and writes .engine_stamp
        final res1 = await FlutterPrecacher.prepareAndPrecache(
          sdkDir: sdk,
          storageBaseUrl: baseUrl,
          hostMatrix: ['linux-x64'],
          dartSdkMatrix: ['linux-x64'],
          skipToolingBootstrap: true,
          skipStandardPrecache: true,
        );
        expect(
          res1.downloadedPlatforms,
          containsAll(['linux-x64', 'dart-sdk-linux-x64']),
        );
        expect(
          FlutterPrecacher.isPlatformPrecached(
            sdk,
            'linux-x64',
            engineRevision: 'rev_commit_1',
          ),
          isTrue,
        );
        expect(
          FlutterPrecacher.isDartSdkPlatformPrecached(
            sdk,
            'linux-x64',
            engineRevision: 'rev_commit_1',
          ),
          isTrue,
        );
        expect(
          FlutterPrecacher.isPlatformPrecached(
            sdk,
            'linux-x64',
            engineRevision: 'rev_commit_2',
          ),
          isFalse,
        );
        expect(
          FlutterPrecacher.isDartSdkPlatformPrecached(
            sdk,
            'linux-x64',
            engineRevision: 'rev_commit_2',
          ),
          isFalse,
        );

        // Re-run on same commit 1 -> skipped
        final resSame = await FlutterPrecacher.prepareAndPrecache(
          sdkDir: sdk,
          storageBaseUrl: baseUrl,
          hostMatrix: ['linux-x64'],
          dartSdkMatrix: ['linux-x64'],
          skipToolingBootstrap: true,
          skipStandardPrecache: true,
        );
        expect(resSame.downloadedPlatforms, isEmpty);
        expect(
          resSame.skippedPlatforms,
          containsAll(['linux-x64', 'dart-sdk-linux-x64']),
        );

        // Advance to Commit 2 -> must detect stamp mismatch and re-download both
        engineVerFile.writeAsStringSync('rev_commit_2');
        final res2 = await FlutterPrecacher.prepareAndPrecache(
          sdkDir: sdk,
          storageBaseUrl: baseUrl,
          hostMatrix: ['linux-x64'],
          dartSdkMatrix: ['linux-x64'],
          skipToolingBootstrap: true,
          skipStandardPrecache: true,
        );
        expect(
          res2.downloadedPlatforms,
          containsAll(['linux-x64', 'dart-sdk-linux-x64']),
        );
        expect(res2.skippedPlatforms, isEmpty);

        final dartVer = File(
          p.join(
            sdk.path,
            'bin',
            'cache',
            'artifacts',
            'dart-sdk',
            'linux-x64',
            'dart-sdk',
            'version',
          ),
        ).readAsStringSync();
        expect(dartVer, equals('3.11.2'));
      } finally {
        await server.close(force: true);
      }
    });

    test('FlutterPrecacher preserves linux-x64-flutter-gtk.zip gen_snapshot over linux-x64/artifacts.zip', () async {
      final sdk = Directory(p.join(tempDir.path, 'gtk_gen_snapshot_sdk'))
        ..createSync(recursive: true);
      const oldRev = 'rev_old_commit';
      const targetRev = 'rev_3_47_5_commit';

      File(p.join(sdk.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(targetRev);

      final artifactsZipGenSnapshot = Uint8List.fromList(
        utf8.encode('universal_artifacts_zip_gen_snapshot_7fd2f522'),
      );
      final gtkZipGenSnapshot = Uint8List.fromList(
        utf8.encode('linux_gtk_debug_zip_gen_snapshot_bee22249'),
      );

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://${server.address.address}:${server.port}';

      server.listen((req) {
        final path = req.uri.path;
        if (path.endsWith('/linux-x64/artifacts.zip')) {
          final entries = [
            ArchiveEntry(
              name: 'flutter_tester',
              data: Uint8List.fromList([0x7F, 0x45, 0x4C, 0x46, 1, 2]),
              mode: 0x1ED,
            ),
            ArchiveEntry(
              name: 'gen_snapshot',
              data: artifactsZipGenSnapshot,
              mode: 0x1ED,
            ),
          ];
          req.response
            ..statusCode = HttpStatus.ok
            ..add(ArchiveUtil.createDeterministicZip(entries))
            ..close();
        } else if (path.endsWith(
          '/linux-x64-debug/linux-x64-flutter-gtk.zip',
        )) {
          final entries = [
            ArchiveEntry(
              name: 'libflutter_linux_gtk.so',
              data: Uint8List.fromList([0x7F, 0x45, 0x4C, 0x46, 3, 4]),
              mode: 0x1ED,
            ),
            ArchiveEntry(
              name: 'gen_snapshot',
              data: gtkZipGenSnapshot,
              mode: 0x1ED,
            ),
          ];
          req.response
            ..statusCode = HttpStatus.ok
            ..add(ArchiveUtil.createDeterministicZip(entries))
            ..close();
        } else {
          req.response
            ..statusCode = HttpStatus.notFound
            ..close();
        }
      });

      try {
        final linuxEngineDir = Directory(
          p.join(sdk.path, 'bin', 'cache', 'artifacts', 'engine', 'linux-x64'),
        )..createSync(recursive: true);

        // 1. Simulate state after `flutter precache --all-platforms` on a worktree
        // that had a stale `.engine_stamp` from a previous commit:
        File(p.join(linuxEngineDir.path, FlutterPrecacher.kEngineStampFilename))
            .writeAsStringSync(oldRev);
        File(p.join(sdk.path, 'bin', 'cache', 'flutter_sdk.stamp'))
            .writeAsStringSync(targetRev);
        File(p.join(sdk.path, 'bin', 'cache', 'linux-sdk.stamp'))
            .writeAsStringSync(targetRev);
        final genSnapshotFile = File(
          p.join(linuxEngineDir.path, 'gen_snapshot'),
        )..writeAsBytesSync(gtkZipGenSnapshot);

        if (FlutterPrecacher.currentHostPlatform() == 'linux-x64') {
          expect(
            FlutterPrecacher.isPlatformPrecached(
              sdk,
              'linux-x64',
              engineRevision: targetRev,
            ),
            isTrue,
            reason: 'Should trust flutter_sdk.stamp / linux-sdk.stamp over stale .engine_stamp',
          );
        }

        final resCached = await FlutterPrecacher.prepareAndPrecache(
          sdkDir: sdk,
          storageBaseUrl: baseUrl,
          hostMatrix: ['linux-x64'],
          skipToolingBootstrap: true,
          skipStandardPrecache: true,
          skipDartSdkPrecache: true,
        );
        expect(
          genSnapshotFile.readAsBytesSync(),
          equals(gtkZipGenSnapshot),
          reason: 'prepareAndPrecache must not clobber GTK gen_snapshot with artifacts.zip gen_snapshot',
        );
        if (FlutterPrecacher.currentHostPlatform() == 'linux-x64') {
          expect(resCached.skippedPlatforms, contains('linux-x64'));
        }

        // 2. Now force multi-host matrix expansion from scratch (force: true)
        // and verify that linux-x64-flutter-gtk.zip's gen_snapshot still wins
        // over linux-x64/artifacts.zip's gen_snapshot!
        linuxEngineDir.deleteSync(recursive: true);
        final resForced = await FlutterPrecacher.prepareAndPrecache(
          sdkDir: sdk,
          storageBaseUrl: baseUrl,
          hostMatrix: ['linux-x64'],
          force: true,
          skipToolingBootstrap: true,
          skipStandardPrecache: true,
          skipDartSdkPrecache: true,
        );
        expect(resForced.downloadedPlatforms, contains('linux-x64'));
        expect(
          File(p.join(linuxEngineDir.path, 'flutter_tester')).existsSync(),
          isTrue,
        );
        expect(
          File(p.join(linuxEngineDir.path, 'libflutter_linux_gtk.so'))
              .existsSync(),
          isTrue,
        );
        expect(
          genSnapshotFile.readAsBytesSync(),
          equals(gtkZipGenSnapshot),
          reason: 'Multi-host matrix expansion for linux-x64 must preserve GTK gen_snapshot over artifacts.zip gen_snapshot',
        );
      } finally {
        await server.close(force: true);
      }
    });

    test('prepareAndPrecache wipes stale bin/cache files on checkout when engine changes and clears framework outputs when engine is unchanged', () async {
      final sdk = Directory(p.join(tempDir.path, 'back_to_back_sdk'))
        ..createSync(recursive: true);
      final engineVerFile =
          File(p.join(sdk.path, 'bin', 'internal', 'engine.version'))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('rev_3_47_4');

      // Seed bin/cache with artifacts and an obsolete file from 3.47.4
      final obsoleteArtifact =
          File(
              p.join(
                sdk.path,
                'bin',
                'cache',
                'artifacts',
                'obsolete_dir',
                'stale.jar',
              ),
            )
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('stale_from_3_47_4');
      final staleVersionJson = File(
        p.join(sdk.path, 'bin', 'cache', 'flutter.version.json'),
      )..writeAsStringSync('{"frameworkVersion":"3.47.4"}');
      final staleToolsDill = File(
        p.join(sdk.path, 'bin', 'cache', 'flutter_tools.dill'),
      )..writeAsStringSync('stale_dill_3_47_4');
      File(p.join(sdk.path, 'bin', 'cache', 'engine-dart-sdk.stamp'))
          .writeAsStringSync('rev_3_47_4');

      // 1. Checkout a commit with the SAME engine revision -> keeps bin/cache/artifacts
      //    but clears framework-bound outputs (flutter.version.json, flutter_tools.dill).
      await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdk,
        checkoutRef: '3.47.4-hotfix',
        processRunner: (
          exe,
          args, {
          workingDirectory,
          environment,
          includeParentEnvironment = true,
          runInShell = false,
        }) async => ProcessResult(1, 0, '', ''),
        skipToolingBootstrap: true,
        skipStandardPrecache: true,
        skipMatrixExpansion: true,
      );
      expect(obsoleteArtifact.existsSync(), isTrue);
      expect(staleVersionJson.existsSync(), isFalse);
      expect(staleToolsDill.existsSync(), isFalse);

      // 2. Checkout 3.47.5 where git checkout updates bin/internal/engine.version ->
      //    wipes the entire bin/cache directory so no stale files survive.
      await FlutterPrecacher.prepareAndPrecache(
        sdkDir: sdk,
        checkoutRef: '3.47.5',
        processRunner:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
            }) async {
              if (exe == 'git' && args.contains('checkout')) {
                engineVerFile.writeAsStringSync('rev_3_47_5');
              }
              return ProcessResult(2, 0, '', '');
            },
        skipToolingBootstrap: true,
        skipStandardPrecache: true,
        skipMatrixExpansion: true,
      );
      expect(obsoleteArtifact.existsSync(), isFalse);
      expect(Directory(p.join(sdk.path, 'bin', 'cache')).existsSync(), isFalse);
    });

    test('Security: canonicalPlatformName, constructArtifactUrl, and git validators reject traversal and flag injection ([HIGH-1], [HIGH-3], [MEDIUM-4])', () async {
      for (final invalidPlatform in [
        '../../outside',
        '../linux-x64',
        'linux/x64',
        r'windows\x64',
        'darwin:arm64',
        '.',
        '..',
      ]) {
        expect(
          () => FlutterPrecacher.canonicalPlatformName(invalidPlatform),
          throwsArgumentError,
          reason: 'Expected $invalidPlatform to be rejected',
        );
      }

      for (final invalidRev in [
        '../../pwn',
        'rev/slash',
        r'rev\backslash',
        '.',
        '..',
      ]) {
        expect(
          () => FlutterPrecacher.constructArtifactUrl(
            engineRevision: invalidRev,
            platform: 'linux-x64',
          ),
          throwsArgumentError,
        );
        expect(
          () => FlutterPrecacher.constructDartSdkUrl(
            engineRevision: invalidRev,
            platform: 'linux-x64',
          ),
          throwsArgumentError,
        );
      }

      await expectLater(
        FlutterPrecacher.didEngineChangeInCommit(
          gitDir: gitDir,
          commitSha: '--upload-pack=evil',
        ),
        throwsArgumentError,
      );
      await expectLater(
        FlutterPrecacher.prepareAndPrecache(
          sdkDir: gitDir,
          checkoutRef: '--orphan=evil',
          skipMatrixExpansion: true,
        ),
        throwsArgumentError,
      );
      await expectLater(
        FlutterPrecacher.prepareAndPrecache(
          sdkDir: gitDir,
          checkoutRef: 'main..evil',
          skipMatrixExpansion: true,
        ),
        throwsArgumentError,
      );
    });

    test('Security: readEngineRevision defaults allowScriptExecution to false ([HIGH-2])', () {
      if (Platform.isWindows) return;
      final scriptDir = Directory(p.join(tempDir.path, 'untrusted_sdk'))
        ..createSync(recursive: true);
      final markerFile = File(p.join(tempDir.path, 'pwned_marker.txt'));
      final scriptFile = File(
        p.join(scriptDir.path, 'bin', 'internal', 'content_aware_hash.sh'),
      )..parent.createSync(recursive: true);
      scriptFile.writeAsStringSync(
        '#!/bin/sh\necho pwned > "${markerFile.path}"\necho "evil_rev"\n',
      );
      Process.runSync('chmod', ['+x', scriptFile.path]);

      // Default client-safe call must NOT execute content_aware_hash.sh
      expect(FlutterPrecacher.readEngineRevision(scriptDir), isNull);
      expect(markerFile.existsSync(), isFalse);

      // Explicit CI opt-in executes the script when inside sdkDir
      expect(
        FlutterPrecacher.readEngineRevision(
          scriptDir,
          allowScriptExecution: true,
        ),
        equals('evil_rev'),
      );
    });

    test('Security: extractEngineArtifacts restores valid symlinks and rejects escaping symlinks ([HIGH-4])', () async {
      if (Platform.isWindows) return;
      final targetDir = Directory(p.join(tempDir.path, 'symlink_extract_dir'))
        ..createSync(recursive: true);

      final validArchive = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(
          name: 'FlutterMacOS.framework/Versions/A/FlutterMacOS',
          data: Uint8List.fromList([0xCF, 0xFA, 0xED, 0xFE]),
          mode: 0x1ED,
        ),
        ArchiveEntry(
          name: 'FlutterMacOS.framework/FlutterMacOS',
          data: Uint8List.fromList(utf8.encode('Versions/A/FlutterMacOS')),
          mode: 0xA1FF,
        ),
      ]);

      final count = await FlutterPrecacher.extractEngineArtifacts(
        archiveBytes: validArchive,
        targetDir: targetDir,
      );
      expect(count, equals(2));
      final linkPath = p.join(
        targetDir.path,
        'FlutterMacOS.framework',
        'FlutterMacOS',
      );
      expect(FileSystemEntity.isLinkSync(linkPath), isTrue);
      expect(Link(linkPath).targetSync(), equals('Versions/A/FlutterMacOS'));

      final escapingSymlinkArchive = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(
          name: 'FlutterMacOS.framework/evil_link',
          data: Uint8List.fromList(utf8.encode('../../../outside_secret')),
          mode: 0xA1FF,
        ),
      ]);
      await expectLater(
        FlutterPrecacher.extractEngineArtifacts(
          archiveBytes: escapingSymlinkArchive,
          targetDir: targetDir,
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test(
      'Security: downloadArtifact enforces maxBytes size cap ([MEDIUM-4])',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) {
          req.response.statusCode = HttpStatus.ok;
          req.response.add(Uint8List(2048));
          req.response.close();
        });
        final url = Uri.parse(
          'http://${server.address.address}:${server.port}/oversized.zip',
        );
        await expectLater(
          FlutterPrecacher.downloadArtifact(url, maxBytes: 1024),
          throwsA(isA<HttpException>()),
        );
      },
    );
  });
}
