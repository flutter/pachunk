import 'dart:io';
import 'dart:typed_data';

import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/profiles/flutter/flutter_profile.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('Artifact Taxonomy Classification', () {
    test('Host tools and SDK binaries', () {
      final dartSdk = TriPathDispatcher.classifyArtifact(
        'bin/cache/dart-sdk/bin/dart',
      );
      expect(dartSdk.component, equals('universal'));
      expect(dartSdk.isRequired, isTrue);

      final flutterTool = TriPathDispatcher.classifyArtifact('bin/flutter');
      expect(flutterTool.component, equals('universal'));
      expect(flutterTool.isRequired, isTrue);

      final genSnapshotLinux = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/linux-x64/gen_snapshot',
      );
      expect(genSnapshotLinux.component, equals('linux'));
      expect(genSnapshotLinux.hostOs, equals('linux'));
      expect(genSnapshotLinux.hostArch, equals('x64'));
      expect(genSnapshotLinux.targetAbi, equals('any'));

      final genSnapshotMacArm = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/darwin-x64/gen_snapshot',
      );
      expect(genSnapshotMacArm.component, equals('macos'));
      expect(genSnapshotMacArm.hostOs, equals('macos'));
    });

    test('Android engine and Gradle artifacts', () {
      final androidArm64 = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/android-arm64/flutter.jar',
      );
      expect(androidArm64.component, equals('android'));
      expect(androidArm64.targetAbi, equals('arm64'));

      final androidX64 = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/android-x64-release/libflutter.so',
      );
      expect(androidX64.component, equals('android'));
      expect(androidX64.targetAbi, equals('x64'));
      expect(androidX64.buildMode, equals('release'));

      final androidArmProfile = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/android-arm-profile/flutter.jar',
      );
      expect(androidArmProfile.component, equals('android'));
      expect(androidArmProfile.targetAbi, equals('arm'));
      expect(androidArmProfile.buildMode, equals('profile'));

      final gradleWrapper = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/gradle_wrapper/gradlew',
      );
      expect(gradleWrapper.component, equals('android'));
      expect(gradleWrapper.subComponent, equals('gradle'));
    });

    test('iOS engine and framework artifacts', () {
      final iosEngine = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/ios/Flutter.xcframework/ios-arm64/Flutter.framework/Flutter',
      );
      expect(iosEngine.component, equals('ios'));
      expect(iosEngine.targetAbi, equals('any'));

      final iosSim = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/ios-profile/Flutter.xcframework/ios-arm64_x86_64-simulator/Flutter.framework/Flutter',
      );
      expect(iosSim.component, equals('ios'));
      expect(iosSim.buildMode, equals('profile'));
    });

    test(
      'iOS USB deployment libraries and stamps classify as ios on macos',
      () {
        const usbArtifactPaths = [
          'bin/cache/artifacts/libplist/COPYING',
          'bin/cache/artifacts/libplist/libplist-2.0.4.dylib',
          'bin/cache/artifacts/libusbmuxd/COPYING',
          'bin/cache/artifacts/libusbmuxd/libusbmuxd-2.0.7.dylib',
          'bin/cache/artifacts/openssl/LICENSE.txt',
          'bin/cache/artifacts/openssl/libssl.3.dylib',
          'bin/cache/artifacts/openssl/libcrypto.3.dylib',
          'bin/cache/artifacts/libimobiledeviceglue/libimobiledevice-glue-1.0.0.dylib',
          'bin/cache/libplist.stamp',
          'bin/cache/libusbmuxd.stamp',
          'bin/cache/openssl.stamp',
          'bin/cache/libimobiledeviceglue.stamp',
        ];

        for (final path in usbArtifactPaths) {
          final tag = TriPathDispatcher.classifyArtifact(path);
          expect(
            tag.component,
            equals('ios'),
            reason: '$path should classify as component: ios',
          );
          expect(
            tag.subComponent,
            equals('usb_tools'),
            reason: '$path should classify as subComponent: usb_tools',
          );
          expect(
            tag.hostOs,
            equals('macos'),
            reason: '$path should classify as hostOs: macos',
          );
          expect(
            tag.isRequired,
            isFalse,
            reason: '$path should not be required on non-macOS hosts',
          );
        }
      },
    );

    test('Legacy engine LICENSE.dart_sdk_archive.md is matched by canonical_dedup_rules and filters.ingest_trim', () {
      const legacyLicensePaths = [
        'bin/cache/artifacts/engine/linux-x64/LICENSE.dart_sdk_archive.md',
        'bin/cache/artifacts/engine/darwin-x64/LICENSE.dart_sdk_archive.md',
        'bin/cache/artifacts/engine/windows-x64/LICENSE.dart_sdk_archive.md',
      ];

      for (final path in legacyLicensePaths) {
        expect(
          FlutterIngestHooks.isTrimmedPathAllowed(path, stripCache: false),
          isFalse,
          reason: '$path should be excluded by filters.ingest_trim',
        );
      }

      // Canonical top-level Dart SDK license in bin/cache/ remains allowed
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/LICENSE.dart_sdk_archive.md',
          stripCache: false,
        ),
        isTrue,
      );

      final spec = FlutterProjectProfile.yamlProfile.spec;
      final shouldDrop = spec.buildSupersededPathDropper([
        'bin/cache/dart-sdk/bin/dart',
        ...legacyLicensePaths,
        'bin/cache/LICENSE.dart_sdk_archive.md',
      ]);

      for (final path in legacyLicensePaths) {
        expect(
          shouldDrop(path),
          isTrue,
          reason: '$path should be dropped by canonical_dedup_rules',
        );
      }
      expect(shouldDrop('bin/cache/LICENSE.dart_sdk_archive.md'), isFalse);
    });

    test('Web SDK artifacts', () {
      final webSdk = TriPathDispatcher.classifyArtifact(
        'bin/cache/flutter_web_sdk/kernel/dart2js_platform.dill',
      );
      expect(webSdk.component, equals('web'));
      expect(webSdk.subComponent, equals('web_sdk'));

      final canvaskit = TriPathDispatcher.classifyArtifact(
        'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
      );
      expect(canvaskit.component, equals('web'));
      expect(canvaskit.subComponent, equals('canvaskit'));

      final canvaskitEngine = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/canvaskit/canvaskit.js',
      );
      expect(canvaskitEngine.component, equals('web'));
    });

    test('Desktop host engine artifacts', () {
      final linuxEngine = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/linux-x64/libflutter_linux_glfw.so',
      );
      expect(linuxEngine.component, equals('linux'));
      expect(linuxEngine.hostOs, equals('linux'));
      expect(linuxEngine.hostArch, equals('x64'));

      final windowsEngine = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll',
      );
      expect(windowsEngine.component, equals('windows'));
      expect(windowsEngine.hostOs, equals('windows'));
      expect(windowsEngine.hostArch, equals('x64'));

      final macosEngine = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.framework/FlutterMacOS',
      );
      expect(macosEngine.component, equals('macos'));
      expect(macosEngine.hostOs, equals('macos'));
    });

    test('Debug symbols (.pdb, .dSYM)', () {
      final winPdb = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
      );
      expect(winPdb.component, equals('windows'));
      expect(winPdb.isDebugSymbol, isTrue);

      final macDsym = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.dSYM/Contents/Resources/DWARF/FlutterMacOS',
      );
      expect(macDsym.component, equals('macos'));
      expect(macDsym.isDebugSymbol, isTrue);
    });

    test('Universal Framework, Packages, and Material Fonts', () {
      final materialIcons = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
      );
      expect(materialIcons.component, equals('universal'));
      expect(materialIcons.isRequired, isTrue);

      final frameworkDart = TriPathDispatcher.classifyArtifact(
        'packages/flutter/lib/src/widgets/framework.dart',
      );
      expect(frameworkDart.component, equals('universal'));
      expect(frameworkDart.isRequired, isTrue);

      final license = TriPathDispatcher.classifyArtifact('LICENSE');
      expect(license.component, equals('universal'));
      expect(license.isRequired, isTrue);
    });

    test('Component Stamp Files Classification', () {
      final webStamp = TriPathDispatcher.classifyArtifact(
        'bin/cache/flutter_web_sdk.stamp',
      );
      expect(webStamp.component, equals('web'));
      expect(webStamp.isRequired, isFalse);

      final iosStamp = TriPathDispatcher.classifyArtifact(
        'bin/cache/ios-sdk.stamp',
      );
      expect(iosStamp.component, equals('ios'));
      expect(iosStamp.isRequired, isFalse);

      final androidStamp = TriPathDispatcher.classifyArtifact(
        'bin/cache/android-sdk.stamp',
      );
      expect(androidStamp.component, equals('android'));
      expect(androidStamp.isRequired, isFalse);

      final windowsStamp = TriPathDispatcher.classifyArtifact(
        'bin/cache/windows-sdk.stamp',
      );
      expect(windowsStamp.component, equals('windows'));
      expect(windowsStamp.isRequired, isFalse);

      final linuxStamp = TriPathDispatcher.classifyArtifact(
        'bin/cache/linux-sdk.stamp',
      );
      expect(linuxStamp.component, equals('linux'));
      expect(linuxStamp.isRequired, isFalse);

      final macosStamp = TriPathDispatcher.classifyArtifact(
        'bin/cache/macos-sdk.stamp',
      );
      expect(macosStamp.component, equals('macos'));
      expect(macosStamp.isRequired, isFalse);
    });

    test('Host engine canvaskit paths do not leak into web component with hostOs: any', () {
      final darwinCanvaskit = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/resources/devtools/canvaskit/canvaskit.wasm',
      );
      expect(darwinCanvaskit.component, equals('macos'));
      expect(darwinCanvaskit.hostOs, equals('macos'));

      final windowsCanvaskit = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/windows-x64/dart-sdk/bin/resources/devtools/canvaskit/canvaskit.js',
      );
      expect(windowsCanvaskit.component, equals('windows'));
      expect(windowsCanvaskit.hostOs, equals('windows'));

      final linuxCanvaskit = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/linux-x64/dart-sdk/bin/resources/devtools/canvaskit/canvaskit.wasm',
      );
      expect(linuxCanvaskit.component, equals('linux'));
      expect(linuxCanvaskit.hostOs, equals('linux'));

      // Canonical web sdk canvaskit and standalone engine/canvaskit remain web
      final webSdkCanvaskit = TriPathDispatcher.classifyArtifact(
        'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
      );
      expect(webSdkCanvaskit.component, equals('web'));
      expect(webSdkCanvaskit.subComponent, equals('canvaskit'));
      expect(webSdkCanvaskit.hostOs, equals('any'));

      final standaloneCanvaskit = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/canvaskit/canvaskit.js',
      );
      expect(standaloneCanvaskit.component, equals('web'));
      expect(standaloneCanvaskit.subComponent, equals('canvaskit'));
      expect(standaloneCanvaskit.hostOs, equals('any'));
    });

    test(
      'bin/internal version metadata files are classified as universal core',
      () {
        final imobiledevice = TriPathDispatcher.classifyArtifact(
          'bin/internal/libimobiledevice.version',
        );
        expect(imobiledevice.component, equals('universal'));
        expect(imobiledevice.subComponent, equals('core'));
        expect(imobiledevice.isRequired, isTrue);

        final iosDeploy = TriPathDispatcher.classifyArtifact(
          'bin/internal/ios-deploy.version',
        );
        expect(iosDeploy.component, equals('universal'));
        expect(iosDeploy.subComponent, equals('core'));
        expect(iosDeploy.isRequired, isTrue);

        final gradleWrapper = TriPathDispatcher.classifyArtifact(
          'bin/internal/gradle_wrapper.version',
        );
        expect(gradleWrapper.component, equals('universal'));
        expect(gradleWrapper.subComponent, equals('core'));
        expect(gradleWrapper.isRequired, isTrue);
      },
    );

    test('flutter_tools sources and templates under packages/ are classified as universal and required [HIGH-1]', () {
      const frameworkPaths = [
        'packages/flutter_tools/lib/src/android/gradle.dart',
        'packages/flutter_tools/lib/src/ios/iproxy.dart',
        'packages/flutter_tools/templates/app/android-java.tmpl/gradlew',
        'packages/flutter_tools/templates/plugin/ios.tmpl/Classes/Plugin.m',
        'packages/flutter_tools/lib/src/macos/xcode.dart',
        'packages/flutter_tools/lib/src/linux/linux_doctor.dart',
        'packages/flutter_tools/lib/src/windows/visual_studio.dart',
      ];

      for (final path in frameworkPaths) {
        final tag = TriPathDispatcher.classifyArtifact(path);
        expect(
          tag.component,
          equals('universal'),
          reason: '$path under packages/ must classify as universal',
        );
        expect(
          tag.subComponent,
          equals('framework'),
          reason: '$path under packages/ must classify as framework',
        );
        expect(
          tag.isRequired,
          isTrue,
          reason: '$path under packages/ must be isRequired: true',
        );
      }
    });

    test('darwin-x64 engine artifacts and android host tuple use hostArch: any while darwin-arm64 and linux/windows-x64 preserve arch [HIGH-2]', () {
      final macosEngine = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.framework/FlutterMacOS',
      );
      expect(macosEngine.component, equals('macos'));
      expect(macosEngine.hostOs, equals('macos'));
      expect(macosEngine.hostArch, equals('any'));

      final macosXcframework = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/darwin-x64-release/FlutterMacOS.xcframework/macos-arm64_x86_64/FlutterMacOS.framework/FlutterMacOS',
      );
      expect(macosXcframework.component, equals('macos'));
      expect(macosXcframework.hostOs, equals('macos'));
      expect(macosXcframework.hostArch, equals('any'));

      final androidDarwinX64GenSnapshot = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/android-arm64-release/darwin-x64/gen_snapshot',
      );
      expect(androidDarwinX64GenSnapshot.component, equals('android'));
      expect(androidDarwinX64GenSnapshot.hostOs, equals('macos'));
      expect(androidDarwinX64GenSnapshot.hostArch, equals('any'));

      final androidDarwinArm64GenSnapshot = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/android-arm64-release/darwin-arm64/gen_snapshot',
      );
      expect(androidDarwinArm64GenSnapshot.component, equals('android'));
      expect(androidDarwinArm64GenSnapshot.hostOs, equals('macos'));
      expect(androidDarwinArm64GenSnapshot.hostArch, equals('arm64'));

      final androidLinuxX64GenSnapshot = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/android-arm64-release/linux-x64/gen_snapshot',
      );
      expect(androidLinuxX64GenSnapshot.component, equals('android'));
      expect(androidLinuxX64GenSnapshot.hostOs, equals('linux'));
      expect(androidLinuxX64GenSnapshot.hostArch, equals('x64'));
    });

    test('normalizeManifestForFilter preserves multi-host staging paths when filter.hostOs == any and resolves single host when filter == null [MEDIUM-3]', () {
      final manifest = ReleaseManifest(
        releaseId: '3.29.0',
        totalUncompressedSize: 300,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/artifacts/dart-sdk/linux-x64/dart-sdk/bin/dart',
            routingType: 'cdc',
            finalSize: 100,
            finalHash: 'h_linux',
            component: 'universal',
            subComponent: 'dart_sdk',
            hostOs: 'linux',
            hostArch: 'x64',
            isRequired: true,
          ),
          ManifestArtifact(
            path: 'bin/cache/artifacts/dart-sdk/darwin-arm64/dart-sdk/bin/dart',
            routingType: 'cdc',
            finalSize: 100,
            finalHash: 'h_mac_arm64',
            component: 'universal',
            subComponent: 'dart_sdk',
            hostOs: 'macos',
            hostArch: 'arm64',
            isRequired: true,
          ),
          ManifestArtifact(
            path: 'bin/cache/artifacts/dart-sdk/windows-x64/dart-sdk/bin/dart.exe',
            routingType: 'cdc',
            finalSize: 100,
            finalHash: 'h_win',
            component: 'universal',
            subComponent: 'dart_sdk',
            hostOs: 'windows',
            hostArch: 'x64',
            isRequired: true,
          ),
        ],
      );

      final hooks = ProjectProfile.flutter.clientHooks;

      // 1. Specific host filter (linux-x64): rewrites linux-x64 to bin/cache/dart-sdk/bin/dart and drops foreign hosts
      final linuxNormalized = hooks.normalizeManifestForFilter(
        manifest,
        ComponentFilter(hostOs: 'linux', hostArch: 'x64'),
      );
      expect(
        linuxNormalized.artifacts.map((a) => (a.path, a.finalHash)).toList(),
        equals([('bin/cache/dart-sdk/bin/dart', 'h_linux')]),
      );

      // 2. filter.hostOs == 'any': does not collapse multiple foreign hosts onto the same target path
      final anyHostFilter = ComponentFilter(hostOs: 'any', hostArch: 'any');
      final anyNormalized = hooks.normalizeManifestForFilter(
        manifest,
        anyHostFilter,
      );
      expect(anyNormalized.artifacts.length, equals(3));
      final canonicalDartEntries = anyNormalized.artifacts
          .where((a) => a.path == 'bin/cache/dart-sdk/bin/dart')
          .toList();
      expect(canonicalDartEntries.length, lessThanOrEqualTo(1));

      // 3. filter == null: skips non-matching host staging artifacts instead of collapsing all 3 onto bin/cache/dart-sdk/...
      final nullNormalized = hooks.normalizeManifestForFilter(manifest, null);
      expect(nullNormalized.artifacts.length, lessThanOrEqualTo(1));
    });

    test('Flutter root_markers exclude generic directories and ConventionArtifactClassifier handles android-x86_64 and deep web/ios segments [MEDIUM-5]', () {
      final tempDir = Directory.systemTemp.createTempSync('root_markers_test_');
      try {
        // A generic directory with only bin/cache or staging must NOT be detected as Flutter
        Directory(p.join(tempDir.path, 'bin/cache'))
            .createSync(recursive: true);
        Directory(p.join(tempDir.path, 'staging')).createSync(recursive: true);
        Directory(p.join(tempDir.path, 'bin/internal'))
            .createSync(recursive: true);
        expect(FlutterProjectProfile.looksLikeFlutterRoot(tempDir), isFalse);
      } finally {
        tempDir.deleteSync(recursive: true);
      }

      const classifier = ConventionArtifactClassifier();
      final androidX8664 = classifier.classifyArtifact(
        'android-x86_64/libflutter.so',
      );
      expect(androidX8664.component, equals('android'));
      expect(androidX8664.targetAbi, equals('x64'));

      final deepWebSource = classifier.classifyArtifact(
        'lib/src/web/router.dart',
      );
      expect(deepWebSource.component, equals('universal'));
      expect(deepWebSource.isRequired, isTrue);

      final deepIosSource = classifier.classifyArtifact(
        'lib/src/ios/plist_parser.dart',
      );
      expect(deepIosSource.component, equals('universal'));
      expect(deepIosSource.isRequired, isTrue);
    });

    test('inferBinaryEngineName prioritizes ELF e_machine over pathHint and _evalBuildMode matches token boundaries [MEDIUM-6 / LOW-1]', () {
      // ELF 64-bit x86_64 header (e_machine = 62) inside android-arm64-release/linux-x64/gen_snapshot
      final elfX64Header = Uint8List(64);
      elfX64Header[0] = 0x7F;
      elfX64Header[1] = 0x45;
      elfX64Header[2] = 0x4C;
      elfX64Header[3] = 0x46;
      ByteData.sublistView(elfX64Header).setUint16(18, 62, Endian.little);

      expect(
        inferBinaryEngineName(
          'bin/cache/artifacts/engine/android-arm64-release/linux-x64/gen_snapshot',
          elfX64Header,
        ),
        equals('zucchini-elf-x64'),
      );

      // Build mode token boundaries: debug_banner.png and profiler.dart remain buildMode: 'any'
      final debugBanner = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/darwin-x64/debug_banner.png',
      );
      expect(debugBanner.buildMode, equals('any'));

      final profilerAsset = TriPathDispatcher.classifyArtifact(
        'bin/cache/artifacts/engine/ios/profiler.dart',
      );
      expect(profilerAsset.buildMode, equals('any'));
    });
  });
}
