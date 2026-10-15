import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/component_state.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('Component-Filtered Download & Upgrade', () {
    late Directory tempDir;
    late Directory releaseSrcDir;
    late Directory serverDir;
    late Directory clientDir;
    late PackServer server;
    late PackDownloader downloader;
    late Uri serverUrl;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('comp_dl_test_');
      releaseSrcDir = Directory(p.join(tempDir.path, 'release_3.44.8'))
        ..createSync();
      serverDir = Directory(p.join(tempDir.path, 'server'))..createSync();
      clientDir = Directory(p.join(tempDir.path, 'client_sdk'))..createSync();

      // Create multi-component directory tree
      void createFile(String relPath, String content) {
        final f = File(p.join(releaseSrcDir.path, relPath));
        if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
        f.writeAsStringSync(content);
      }

      void createZipFile(String relPath, String entryName, String content) {
        final f = File(p.join(releaseSrcDir.path, relPath));
        if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
        final zipBytes = ArchiveUtil.createDeterministicZip([
          ArchiveEntry(
            name: entryName,
            data: Uint8List.fromList(utf8.encode(content)),
          ),
        ], level: 9);
        f.writeAsBytesSync(zipBytes);
      }

      // Universal core
      createFile('bin/flutter', '#!/bin/bash\necho flutter');
      createFile(
        'packages/flutter/lib/flutter.dart',
        '// Flutter framework core',
      );

      // Web SDK
      createFile(
        'bin/cache/flutter_web_sdk/kernel/dart2js_platform.dill',
        'web-kernel-dill',
      );
      createFile(
        'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
        'wasm-canvaskit-binary',
      );

      // Android ABIs
      createZipFile(
        'bin/cache/artifacts/engine/android-arm64/flutter.jar',
        'classes.dex',
        'android-arm64-dex',
      );
      createZipFile(
        'bin/cache/artifacts/engine/android-x64/flutter.jar',
        'classes.dex',
        'android-x64-dex',
      );

      // Windows & Symbols
      createFile(
        'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll',
        'win-dll-binary',
      );
      createFile(
        'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
        'win-pdb-debug-symbols',
      );

      // Build manifest and packfile
      final casPool = CasPool(
        Directory(p.join(tempDir.path, 'ci_cas'))..createSync(),
      );
      final builder = CiManifestBuilder(casPool: casPool);
      final manifestDbPath = p.join(
        serverDir.path,
        'manifests',
        'manifest_3.44.8.db',
      );
      final packfilePath = p.join(serverDir.path, 'packs', '3.44.8.pack');

      await builder.buildManifest(
        sourceDir: releaseSrcDir,
        version: '3.44.8',
        outputDbPath: manifestDbPath,
        outputPackPath: packfilePath,
      );

      server = PackServer(rootDir: serverDir);
      await server.start();
      serverUrl = Uri.parse('http://127.0.0.1:${server.port}');
      downloader = PackDownloader();
    });

    tearDown(() async {
      downloader.close();
      await server.stop();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Zero-CAS downloads only Web + Universal preset artifacts', () async {
      final webFilter = ComponentFilter.fromPreset(
        'web',
        hostOs: 'linux',
        hostArch: 'x64',
      );
      final manifestFile = File(p.join(tempDir.path, 'manifest_3.44.8.db'));
      await downloader.fetchManifest(
        serverUrl: serverUrl,
        version: '3.44.8',
        destinationFile: manifestFile,
      );
      final manifest = ManifestConverter.load(manifestFile.path);

      final engine = ZeroCasEngine();
      final result = await engine.upgrade(
        targetDir: clientDir,
        targetManifest: manifest,
        filter: webFilter,
        serverUrl: serverUrl,
        packDownloader: downloader,
      );

      expect(result.isSuccess, isTrue);

      // Verify universal and web are present
      expect(File(p.join(clientDir.path, 'bin/flutter')).existsSync(), isTrue);
      expect(
        File(p.join(clientDir.path, 'packages/flutter/lib/flutter.dart'))
            .existsSync(),
        isTrue,
      );
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/flutter_web_sdk/kernel/dart2js_platform.dill',
          ),
        ).existsSync(),
        isTrue,
      );
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
          ),
        ).existsSync(),
        isTrue,
      );

      // Verify Android and Windows artifacts were NOT downloaded
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/artifacts/engine/android-arm64/flutter.jar',
          ),
        ).existsSync(),
        isFalse,
      );
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/artifacts/engine/android-x64/flutter.jar',
          ),
        ).existsSync(),
        isFalse,
      );
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll',
          ),
        ).existsSync(),
        isFalse,
      );
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
          ),
        ).existsSync(),
        isFalse,
      );

      // Verify state file
      final state = ComponentStateManager.load(clientDir);
      expect(state, isNotNull);
      expect(state!.installedVersion, equals('3.44.8'));
      expect(state.installedComponents, containsAll(['universal', 'web']));
      expect(state.installedComponents.contains('android'), isFalse);
    });

    test(
      'CAS Mode downloads only Android ARM64 artifacts with ABI filter',
      () async {
        final androidArm64Filter = ComponentFilter(
          components: {'universal', 'android'},
          targetAbis: {'arm64', 'any'},
          hostOs: 'linux',
          hostArch: 'x64',
          includeDebugSymbols: false,
        );

        final clientDbPath = p.join(tempDir.path, 'client.db');
        final clientDb = ClientCasDb.open(clientDbPath);

        final report = await downloader.downloadRelease(
          serverUrl: serverUrl,
          version: '3.44.8',
          clientDb: clientDb,
          outputDir: clientDir,
          filter: androidArm64Filter,
        );

        expect(report.isSuccess, isTrue);

        // Verify universal and Android ARM64 are present
        expect(
          File(p.join(clientDir.path, 'bin/flutter')).existsSync(),
          isTrue,
        );
        expect(
          File(p.join(clientDir.path, 'packages/flutter/lib/flutter.dart'))
              .existsSync(),
          isTrue,
        );
        expect(
          File(
            p.join(
              clientDir.path,
              'bin/cache/artifacts/engine/android-arm64/flutter.jar',
            ),
          ).existsSync(),
          isTrue,
        );

        // Verify Android x64, Web, and Windows are NOT present
        expect(
          File(
            p.join(
              clientDir.path,
              'bin/cache/artifacts/engine/android-x64/flutter.jar',
            ),
          ).existsSync(),
          isFalse,
        );
        expect(
          File(
            p.join(
              clientDir.path,
              'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
            ),
          ).existsSync(),
          isFalse,
        );
        expect(
          File(
            p.join(
              clientDir.path,
              'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll',
            ),
          ).existsSync(),
          isFalse,
        );

        clientDb.dispose();
      },
    );

    test('Zero-CAS upgrade with Android ARM64 filter downloads only ARM64 archive and excludes Android x64 archive and members', () async {
      final androidArm64Filter = ComponentFilter(
        components: {'universal', 'android'},
        targetAbis: {'arm64', 'any'},
        hostOs: 'linux',
        hostArch: 'x64',
        includeDebugSymbols: false,
      );
      final manifestFile = File(
        p.join(tempDir.path, 'manifest_3.44.8_arm64.db'),
      );
      await downloader.fetchManifest(
        serverUrl: serverUrl,
        version: '3.44.8',
        destinationFile: manifestFile,
      );
      final manifest = ManifestConverter.load(manifestFile.path);

      final engine = ZeroCasEngine();
      final result = await engine.upgrade(
        targetDir: clientDir,
        targetManifest: manifest,
        filter: androidArm64Filter,
        serverUrl: serverUrl,
        packDownloader: downloader,
      );

      expect(result.isSuccess, isTrue);

      // Verify universal and Android ARM64 are present
      expect(File(p.join(clientDir.path, 'bin/flutter')).existsSync(), isTrue);
      expect(
        File(p.join(clientDir.path, 'packages/flutter/lib/flutter.dart'))
            .existsSync(),
        isTrue,
      );
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/artifacts/engine/android-arm64/flutter.jar',
          ),
        ).existsSync(),
        isTrue,
      );

      // Verify Android x64, Web, and Windows are NOT present
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/artifacts/engine/android-x64/flutter.jar',
          ),
        ).existsSync(),
        isFalse,
      );
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
          ),
        ).existsSync(),
        isFalse,
      );
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll',
          ),
        ).existsSync(),
        isFalse,
      );
    });

    test('Zero-CAS with cacheOnly downloads bin/cache and preserves framework code untouched', () async {
      // Pre-seed client directory with Git-tracked framework code and a local modification
      final localFrameworkFile = File(
        p.join(clientDir.path, 'packages/flutter/lib/flutter.dart'),
      );
      localFrameworkFile.parent.createSync(recursive: true);
      localFrameworkFile.writeAsStringSync(
        '// Local developer custom modification',
      );

      final localCustomFile = File(
        p.join(clientDir.path, 'dev/my_test_script.sh'),
      );
      localCustomFile.parent.createSync(recursive: true);
      localCustomFile.writeAsStringSync('#!/bin/bash\necho custom');

      final manifestFile = File(p.join(tempDir.path, 'manifest_3.44.8.db'));
      await downloader.fetchManifest(
        serverUrl: serverUrl,
        version: '3.44.8',
        destinationFile: manifestFile,
      );
      final manifest = ManifestConverter.load(manifestFile.path);

      final cacheOnlyFilter = ComponentFilter.fromPreset(
        'web',
        hostOs: 'linux',
        hostArch: 'x64',
        cacheOnly: true,
      );

      final engine = ZeroCasEngine();
      final result = await engine.upgrade(
        targetDir: clientDir,
        targetManifest: manifest,
        filter: cacheOnlyFilter,
        serverUrl: serverUrl,
        packDownloader: downloader,
      );

      expect(result.isSuccess, isTrue);

      // Verify bin/cache web artifacts are present
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
          ),
        ).existsSync(),
        isTrue,
      );

      // Verify framework files and dev scripts outside bin/cache were preserved untouched
      expect(localFrameworkFile.existsSync(), isTrue);
      expect(
        localFrameworkFile.readAsStringSync(),
        equals('// Local developer custom modification'),
      );
      expect(localCustomFile.existsSync(), isTrue);
      expect(
        localCustomFile.readAsStringSync(),
        equals('#!/bin/bash\necho custom'),
      );

      // Verify bin/flutter was not downloaded from release since cacheOnly was active
      expect(File(p.join(clientDir.path, 'bin/flutter')).existsSync(), isFalse);
    });

    test(
      'ComponentStateManager.uninstallComponent preserves cacheOnly flag',
      () {
        final initialFilter = ComponentFilter(
          components: {'universal', 'web', 'android'},
          cacheOnly: true,
        );
        final initialState = ComponentState.fromFilter(
          version: '3.44.8',
          filter: initialFilter,
        );
        ComponentStateManager.save(clientDir, initialState);

        final manifest = ReleaseManifest(
          manifestVersion: '3.0',
          releaseId: '3.44.8',
          totalUncompressedSize: 1000,
          artifacts: [
            ManifestArtifact(
              path: 'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
              routingType: 'cdc',
              finalSize: 100,
              finalHash: 'webhash',
              component: 'web',
            ),
            ManifestArtifact(
              path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
              routingType: 'cdc',
              finalSize: 200,
              finalHash: 'androidhash',
              component: 'android',
            ),
          ],
        );

        // Create files so uninstall can delete android
        final webFile = File(
          p.join(
            clientDir.path,
            'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
          ),
        );
        webFile.parent.createSync(recursive: true);
        webFile.writeAsStringSync('wasm');

        final androidFile = File(
          p.join(
            clientDir.path,
            'bin/cache/artifacts/engine/android-arm64/flutter.jar',
          ),
        );
        androidFile.parent.createSync(recursive: true);
        androidFile.writeAsStringSync('jar');

        final deleted = ComponentStateManager.uninstallComponent(
          sdkDir: clientDir,
          component: 'android',
          manifest: manifest,
        );

        expect(deleted, greaterThanOrEqualTo(1));
        expect(androidFile.existsSync(), isFalse);
        expect(webFile.existsSync(), isTrue);

        final loadedState = ComponentStateManager.load(clientDir);
        expect(loadedState, isNotNull);
        expect(loadedState!.cacheOnly, isTrue);
        expect(loadedState.installedComponents.contains('android'), isFalse);
        expect(loadedState.installedComponents.contains('web'), isTrue);
      },
    );

    test('Zero-CAS upgrade with cacheOnly handles dirty worktrees with untracked scripts and tools outside bin/cache', () async {
      // Create arbitrary untracked contributor files in bin/, dev/, packages/, .git/
      final customBinScript = File(
        p.join(clientDir.path, 'bin/my_custom_tool.sh'),
      );
      customBinScript.parent.createSync(recursive: true);
      customBinScript.writeAsStringSync('#!/usr/bin/env bash\necho my_tool');

      final dirtyDevFile = File(
        p.join(clientDir.path, 'dev/bots/dirty_patch.diff'),
      );
      dirtyDevFile.parent.createSync(recursive: true);
      dirtyDevFile.writeAsStringSync('diff --git a/file b/file');

      final gitMetadata = File(p.join(clientDir.path, '.git/HEAD'));
      gitMetadata.parent.createSync(recursive: true);
      gitMetadata.writeAsStringSync('ref: refs/heads/my-feature-branch\n');

      final manifestFile = File(
        p.join(tempDir.path, 'manifest_3.44.8_dirty.db'),
      );
      await downloader.fetchManifest(
        serverUrl: serverUrl,
        version: '3.44.8',
        destinationFile: manifestFile,
      );
      final manifest = ManifestConverter.load(manifestFile.path);

      final cacheOnlyFilter = ComponentFilter(
        components: {'universal', 'web'},
        cacheOnly: true,
      );

      final engine = ZeroCasEngine();
      final result = await engine.upgrade(
        targetDir: clientDir,
        targetManifest: manifest,
        filter: cacheOnlyFilter,
        serverUrl: serverUrl,
        packDownloader: downloader,
      );

      expect(result.isSuccess, isTrue);

      // Verify all non-cache files are 100% intact
      expect(customBinScript.existsSync(), isTrue);
      expect(
        customBinScript.readAsStringSync(),
        equals('#!/usr/bin/env bash\necho my_tool'),
      );

      expect(dirtyDevFile.existsSync(), isTrue);
      expect(
        dirtyDevFile.readAsStringSync(),
        equals('diff --git a/file b/file'),
      );

      expect(gitMetadata.existsSync(), isTrue);
      expect(
        gitMetadata.readAsStringSync(),
        equals('ref: refs/heads/my-feature-branch\n'),
      );

      // Verify bin/cache artifacts were updated
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
          ),
        ).existsSync(),
        isTrue,
      );
    });
  });
}
