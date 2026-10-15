import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/component_state.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('Component Lifecycle: Add, Uninstall & State Management', () {
    late Directory tempDir;
    late Directory releaseSrcDir;
    late Directory serverDir;
    late Directory clientDir;
    late PackServer server;
    late PackDownloader downloader;
    late Uri serverUrl;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('comp_lifecycle_test_');
      releaseSrcDir = Directory(p.join(tempDir.path, 'release_3.44.8'))
        ..createSync();
      serverDir = Directory(p.join(tempDir.path, 'server'))..createSync();
      clientDir = Directory(p.join(tempDir.path, 'client_sdk'))..createSync();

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

      // Universal
      createFile('bin/flutter', '#!/bin/bash\necho flutter');
      createFile('packages/flutter/lib/flutter.dart', '// core framework');

      // Web
      createFile(
        'bin/cache/flutter_web_sdk/kernel/dart2js_platform.dill',
        'web-kernel',
      );
      createFile(
        'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
        'canvaskit-wasm',
      );

      // Android
      createZipFile(
        'bin/cache/artifacts/engine/android-arm64/flutter.jar',
        'classes.dex',
        'android-dex',
      );

      // Linux desktop
      createFile(
        'bin/cache/artifacts/engine/linux-x64/libflutter_linux_glfw.so',
        'linux-so',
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

    test('Full Add and Uninstall Lifecycle', () async {
      // 1. Initial install: Web preset only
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
      var result = await engine.upgrade(
        targetDir: clientDir,
        targetManifest: manifest,
        filter: webFilter,
        serverUrl: serverUrl,
        packDownloader: downloader,
      );
      expect(result.isSuccess, isTrue);

      var state = ComponentStateManager.load(clientDir);
      expect(state!.installedComponents, containsAll(['universal', 'web']));
      expect(state.installedComponents.contains('android'), isFalse);
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
          ),
        ).existsSync(),
        isTrue,
      );
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/artifacts/engine/android-arm64/flutter.jar',
          ),
        ).existsSync(),
        isFalse,
      );

      // 2. Add 'android' component
      final addFilter = state.toFilter().copyWith(
        components: {...state.installedComponents, 'android'},
      );

      result = await engine.upgrade(
        targetDir: clientDir,
        targetManifest: manifest,
        filter: addFilter,
        serverUrl: serverUrl,
        packDownloader: downloader,
      );
      expect(result.errors, isEmpty);
      expect(result.isSuccess, isTrue);

      state = ComponentStateManager.load(clientDir);
      expect(
        state!.installedComponents,
        containsAll(['universal', 'web', 'android']),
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
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
          ),
        ).existsSync(),
        isTrue,
      );

      // 3. Uninstall 'web' component
      final deletedCount = ComponentStateManager.uninstallComponent(
        sdkDir: clientDir,
        component: 'web',
        manifest: manifest,
      );
      expect(deletedCount, equals(2));

      // Verify web files and their empty directory are removed
      expect(
        File(
          p.join(
            clientDir.path,
            'bin/cache/flutter_web_sdk/kernel/dart2js_platform.dill',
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
        Directory(p.join(clientDir.path, 'bin/cache/flutter_web_sdk'))
            .existsSync(),
        isFalse,
      );

      // Verify android and universal files are still intact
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

      state = ComponentStateManager.load(clientDir);
      expect(state!.installedComponents.contains('web'), isFalse);
      expect(state.installedComponents, containsAll(['universal', 'android']));

      // 4. Disallow uninstalling 'universal'
      expect(
        () => ComponentStateManager.uninstallComponent(
          sdkDir: clientDir,
          component: 'universal',
          manifest: manifest,
        ),
        throwsArgumentError,
      );

      // 5. Verify .flutter_components.json adheres to Section 7.1 schema
      final stateFile = File(
        p.join(clientDir.path, '.flutter_components.json'),
      );
      expect(stateFile.existsSync(), isTrue);
      final rawJson =
          jsonDecode(stateFile.readAsStringSync()) as Map<String, dynamic>;
      expect(rawJson['manifest_version'], equals('3.0'));
      expect(rawJson['sdk_version'], equals('3.44.8'));
      expect(rawJson['host_platform'], isNotEmpty);
      expect(rawJson['installed_components'], isA<List<dynamic>>());
      expect(rawJson['android_abis'], isA<List<dynamic>>());
      expect(rawJson['options'], isA<Map<dynamic, dynamic>>());
      expect(
        (rawJson['options'] as Map<dynamic, dynamic>)['include_ios_dsym'],
        isNotNull,
      );
      expect(rawJson['installed_at'], isNotEmpty);
    });

    test('ComponentState and ComponentStateManager respect package:clock timestamps', () {
      final fixedTime = DateTime.utc(2026, 4, 12, 8, 30, 0);
      withClock(Clock.fixed(fixedTime), () {
        final state = ComponentState.fromFilter(
          version: '3.44.8',
          filter: const ComponentFilter(),
        );
        expect(state.installedAt, equals(fixedTime.toIso8601String()));
        expect(
          state.toJson()['installed_at'],
          equals(fixedTime.toIso8601String()),
        );

        ComponentStateManager.save(clientDir, state);
        final loaded = ComponentStateManager.load(clientDir);
        expect(loaded?.installedAt, equals(fixedTime.toIso8601String()));
      });
    });

    test('uninstallComponent blocks path traversal, skips archive members, and preserves remaining component empty directories', () {
      final outsideFile = File(p.join(tempDir.path, 'outside_secret.txt'))
        ..writeAsStringSync('do-not-delete');
      final preservedEmptyDir = Directory(
        p.join(clientDir.path, 'bin/cache/flutter_web_sdk/shared_empty'),
      )..createSync(recursive: true);
      final webFile =
          File(
              p.join(
                clientDir.path,
                'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
              ),
            )
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('wasm');

      ComponentStateManager.save(
        clientDir,
        ComponentState.fromFilter(
          version: '3.44.8',
          filter: const ComponentFilter(components: {'universal', 'web'}),
        ),
      );

      final syntheticManifest = ReleaseManifest(
        releaseId: '3.44.8',
        totalUncompressedSize: 27,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
            component: 'web',
            routingType: 'blob',
            finalHash: '00000000000000000000000000000001',
            finalSize: 4,
          ),
          ManifestArtifact(
            path: 'archive:bin/cache/flutter_web_sdk/web_archive.zip!../outside_secret.txt',
            component: 'web',
            routingType: 'cdc',
            finalHash: '00000000000000000000000000000002',
            finalSize: 10,
          ),
          ManifestArtifact(
            path: '../outside_secret.txt',
            component: 'web',
            routingType: 'blob',
            finalHash: '00000000000000000000000000000003',
            finalSize: 13,
          ),
          ManifestArtifact(
            path: 'bin/cache/flutter_web_sdk/shared_empty',
            component: 'universal',
            routingType: 'dir',
            finalHash: '',
            finalSize: 0,
          ),
        ],
      );

      final deleted = ComponentStateManager.uninstallComponent(
        sdkDir: clientDir,
        component: 'web',
        manifest: syntheticManifest,
      );

      expect(deleted, equals(1));
      expect(webFile.existsSync(), isFalse);
      expect(
        outsideFile.existsSync(),
        isTrue,
        reason:
            'Path traversal and virtual archive members must never be deleted',
      );
      expect(
        preservedEmptyDir.existsSync(),
        isTrue,
        reason: 'Empty RoutingType.dir belonging to remaining components must be preserved',
      );
    });
  });
}
