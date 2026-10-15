import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/profiles/flutter/flutter_profile.dart';
import 'package:test/test.dart';

void main() {
  group('ComponentFilter Matching Logic', () {
    test('Required artifacts match any filter', () {
      final filter = ComponentFilter(
        components: {'web'},
        targetAbis: {'x64'},
        hostOs: 'linux',
        hostArch: 'x64',
        includeDebugSymbols: false,
      );

      final reqArtifact = ManifestArtifact(
        path: 'bin/cache/dart-sdk/bin/dart',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash1',
        component: 'universal',
        isRequired: true,
      );

      expect(filter.matches(reqArtifact), isTrue);
    });

    test('Component filtering matches selected components', () {
      final filter = ComponentFilter(
        components: {'web', 'universal'},
        targetAbis: {'any'},
        hostOs: 'linux',
        hostArch: 'x64',
        includeDebugSymbols: false,
      );

      final webArtifact = ManifestArtifact(
        path: 'bin/cache/flutter_web_sdk/kernel/dart2js_platform.dill',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash1',
        component: 'web',
        isRequired: false,
      );

      final androidArtifact = ManifestArtifact(
        path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash2',
        component: 'android',
        targetAbi: 'arm64',
        isRequired: false,
      );

      expect(filter.matches(webArtifact), isTrue);
      expect(filter.matches(androidArtifact), isFalse);
    });

    test('ABI filtering matches specific target ABIs', () {
      final filter = ComponentFilter(
        components: {'android', 'universal'},
        targetAbis: {'arm64', 'any'},
        hostOs: 'linux',
        hostArch: 'x64',
        includeDebugSymbols: false,
      );

      final arm64Artifact = ManifestArtifact(
        path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash1',
        component: 'android',
        targetAbi: 'arm64',
      );

      final x86Artifact = ManifestArtifact(
        path: 'bin/cache/artifacts/engine/android-x86/flutter.jar',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash2',
        component: 'android',
        targetAbi: 'x86',
      );

      expect(filter.matches(arm64Artifact), isTrue);
      expect(filter.matches(x86Artifact), isFalse);
    });

    test('Debug symbols granular filtering (PDB opt-in, macOS dSYM opt-in, iOS dSYM default true)', () {
      final defaultFilter = ComponentFilter(
        components: {'windows', 'macos', 'ios', 'universal'},
        targetAbis: {'any', 'x64', 'arm64'},
        hostOs: 'any',
        hostArch: 'any',
        includeWindowsPdbs: false,
        includeMacosDsym: false,
        includeIosDsym: true,
      );

      final pdbArtifact = ManifestArtifact(
        path: 'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
        routingType: 'blob',
        finalSize: 1000,
        finalHash: 'hashpdb',
        component: 'windows',
        hostOs: 'windows',
        hostArch: 'x64',
        isDebugSymbol: true,
      );

      final macDsymArtifact = ManifestArtifact(
        path: 'bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.dSYM/Contents/Resources/DWARF/FlutterMacOS',
        routingType: 'blob',
        finalSize: 2000,
        finalHash: 'hashmacdsym',
        component: 'macos',
        hostOs: 'macos',
        hostArch: 'x64',
        isDebugSymbol: true,
      );

      final iosDsymArtifact = ManifestArtifact(
        path: 'bin/cache/artifacts/engine/ios/Flutter.xcframework/ios-arm64/dSYMs/Flutter.framework.dSYM',
        routingType: 'blob',
        finalSize: 3000,
        finalHash: 'hashiosdsym',
        component: 'ios',
        hostOs: 'macos',
        hostArch: 'arm64',
        isDebugSymbol: true,
      );

      // Default: Windows PDB excluded, macOS dSYM excluded, iOS dSYM included!
      expect(defaultFilter.matches(pdbArtifact), isFalse);
      expect(defaultFilter.matches(macDsymArtifact), isFalse);
      expect(defaultFilter.matches(iosDsymArtifact), isTrue);

      // Opt-in Windows PDBs
      final winPdbFilter = defaultFilter.copyWith(includeWindowsPdbs: true);
      expect(winPdbFilter.matches(pdbArtifact), isTrue);

      // Opt-in macOS dSYM
      final macDsymFilter = defaultFilter.copyWith(includeMacosDsym: true);
      expect(macDsymFilter.matches(macDsymArtifact), isTrue);

      // Master includeDebugSymbols enables all
      final masterFilter = defaultFilter.copyWith(includeDebugSymbols: true);
      expect(masterFilter.matches(pdbArtifact), isTrue);
      expect(masterFilter.matches(macDsymArtifact), isTrue);
      expect(masterFilter.matches(iosDsymArtifact), isTrue);
    });

    test('Workstation-aware smart defaults for Android ABIs', () {
      // On macOS Apple Silicon, only arm64 is selected
      final macPreset = ComponentFilter.fromPreset(
        'mobile',
        hostOs: 'macos',
        hostArch: 'arm64',
      );
      expect(macPreset.targetAbis, containsAll(['arm64', 'any']));
      expect(macPreset.targetAbis.contains('arm'), isFalse);
      expect(macPreset.targetAbis.contains('x86'), isFalse);

      // On Linux x64, arm64 + x64 are selected
      final linuxPreset = ComponentFilter.fromPreset(
        'mobile',
        hostOs: 'linux',
        hostArch: 'x64',
      );
      expect(linuxPreset.targetAbis, containsAll(['arm64', 'x64', 'any']));
      expect(linuxPreset.targetAbis.contains('arm'), isFalse);
      expect(linuxPreset.targetAbis.contains('x86'), isFalse);
    });

    test('Presets produce expected configurations', () {
      final mobile = ComponentFilter.fromPreset('mobile', hostOs: 'macos');
      expect(mobile.components, containsAll(['universal', 'android', 'ios']));
      expect(mobile.components, isNot(contains('windows')));
      expect(mobile.components, isNot(contains('linux')));
      expect(mobile.includeIosDsym, isTrue);
      expect(mobile.includeWindowsPdbs, isFalse);

      final web = ComponentFilter.fromPreset('web');
      expect(web.components, containsAll(['universal', 'web']));
      expect(web.components, isNot(contains('android')));

      final desktop = ComponentFilter.fromPreset('desktop', hostOs: 'linux');
      expect(desktop.components, containsAll(['universal', 'linux']));
      expect(desktop.components, isNot(contains('windows')));

      final ci = ComponentFilter.fromPreset('ci');
      expect(ci.includeDebugSymbols, isTrue);
      expect(ci.includeWindowsPdbs, isTrue);
      expect(ci.includeMacosDsym, isTrue);
      expect(ci.includeIosDsym, isTrue);
    });

    test('cacheOnly filter matches only bin/cache artifacts', () {
      final cacheOnlyFilter = ComponentFilter(
        components: {'universal', 'android', 'web'},
        cacheOnly: true,
      );

      final cacheArtifact = ManifestArtifact(
        path: 'bin/cache/dart-sdk/bin/dart',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash1',
        component: 'universal',
        isRequired: true,
      );

      final frameworkArtifact = ManifestArtifact(
        path: 'packages/flutter/lib/flutter.dart',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash2',
        component: 'universal',
        isRequired: true,
      );

      final binFlutter = ManifestArtifact(
        path: 'bin/flutter',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash3',
        component: 'universal',
        isRequired: true,
      );

      final engineJar = ManifestArtifact(
        path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
        routingType: 'archive',
        finalSize: 1000,
        finalHash: 'hash4',
        component: 'android',
        targetAbi: 'arm64',
      );

      expect(cacheOnlyFilter.matches(cacheArtifact), isTrue);
      expect(cacheOnlyFilter.matches(engineJar), isTrue);
      expect(cacheOnlyFilter.matches(frameworkArtifact), isFalse);
      expect(cacheOnlyFilter.matches(binFlutter), isFalse);
    });

    test('resolveStagingDartSdkPath accurately remaps staging paths to canonical target paths', () {
      final linuxResolved = FlutterArtifactClassifier.resolveStagingDartSdkPath(
        'bin/cache/artifacts/dart-sdk/linux-x64/dart-sdk/bin/dart',
      );
      expect(linuxResolved, isNotNull);
      expect(linuxResolved!.targetPath, equals('bin/cache/dart-sdk/bin/dart'));
      expect(linuxResolved.hostOs, equals('linux'));
      expect(linuxResolved.hostArch, equals('x64'));

      final macResolved = FlutterArtifactClassifier.resolveStagingDartSdkPath(
        'bin/cache/artifacts/dart-sdk/darwin-arm64/dart-sdk/bin/dart',
      );
      expect(macResolved, isNotNull);
      expect(macResolved!.targetPath, equals('bin/cache/dart-sdk/bin/dart'));
      expect(macResolved.hostOs, equals('macos'));
      expect(macResolved.hostArch, equals('arm64'));

      final winResolved = FlutterArtifactClassifier.resolveStagingDartSdkPath(
        'bin/cache/artifacts/dart-sdk/windows-x64/dart-sdk/bin/dart.exe',
      );
      expect(winResolved, isNotNull);
      expect(
        winResolved!.targetPath,
        equals('bin/cache/dart-sdk/bin/dart.exe'),
      );
      expect(winResolved.hostOs, equals('windows'));
      expect(winResolved.hostArch, equals('x64'));

      final licenseResolved =
          FlutterArtifactClassifier.resolveStagingDartSdkPath(
            'bin/cache/artifacts/dart-sdk/linux-x64/LICENSE.dart_sdk_archive.md',
          );
      expect(licenseResolved, isNotNull);
      expect(
        licenseResolved!.targetPath,
        equals('bin/cache/LICENSE.dart_sdk_archive.md'),
      );
      expect(licenseResolved.hostOs, equals('linux'));
    });

    test('matches rejects foreign host staging Dart SDK artifacts', () {
      final linuxFilter = ComponentFilter(
        components: {'universal', 'linux'},
        hostOs: 'linux',
        hostArch: 'x64',
      );

      final linuxStaging = ManifestArtifact(
        path: 'bin/cache/artifacts/dart-sdk/linux-x64/dart-sdk/bin/dart',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash1',
        component: 'universal',
        subComponent: 'dart_sdk',
        hostOs: 'linux',
        hostArch: 'x64',
        isRequired: true,
      );

      final macStaging = ManifestArtifact(
        path: 'bin/cache/artifacts/dart-sdk/darwin-arm64/dart-sdk/bin/dart',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash2',
        component: 'universal',
        subComponent: 'dart_sdk',
        hostOs: 'macos',
        hostArch: 'arm64',
        isRequired: true,
      );

      final winStaging = ManifestArtifact(
        path: 'bin/cache/artifacts/dart-sdk/windows-x64/dart-sdk/bin/dart.exe',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'hash3',
        component: 'universal',
        subComponent: 'dart_sdk',
        hostOs: 'windows',
        hostArch: 'x64',
        isRequired: true,
      );

      expect(linuxFilter.matches(linuxStaging), isTrue);
      expect(linuxFilter.matches(macStaging), isFalse);
      expect(linuxFilter.matches(winStaging), isFalse);
    });

    test('matches rejects legacy foreign-host canvaskit artifacts inside bin/cache/artifacts/engine/<platform>/', () {
      final linuxWebFilter = ComponentFilter(
        components: {'universal', 'web', 'linux'},
        hostOs: 'linux',
        hostArch: 'x64',
      );

      final legacyDarwinCanvaskit = ManifestArtifact(
        path: 'bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/resources/devtools/canvaskit/canvaskit.wasm',
        routingType: 'cdc',
        finalSize: 1000,
        finalHash: 'hash_darwin_ck',
        component: 'web',
        subComponent: 'canvaskit',
        hostOs: 'any',
        hostArch: 'any',
        isRequired: false,
      );

      final legacyWindowsCanvaskit = ManifestArtifact(
        path: 'bin/cache/artifacts/engine/windows-x64/dart-sdk/bin/resources/devtools/canvaskit/canvaskit.js',
        routingType: 'cdc',
        finalSize: 1000,
        finalHash: 'hash_win_ck',
        component: 'web',
        subComponent: 'canvaskit',
        hostOs: 'any',
        hostArch: 'any',
        isRequired: false,
      );

      final canonicalWebCanvaskit = ManifestArtifact(
        path: 'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
        routingType: 'cdc',
        finalSize: 1000,
        finalHash: 'hash_web_ck',
        component: 'web',
        subComponent: 'canvaskit',
        hostOs: 'any',
        hostArch: 'any',
        isRequired: false,
      );

      expect(linuxWebFilter.matches(legacyDarwinCanvaskit), isFalse);
      expect(linuxWebFilter.matches(legacyWindowsCanvaskit), isFalse);
      expect(linuxWebFilter.matches(canonicalWebCanvaskit), isTrue);
    });

    test('bin/internal version metadata files always match regardless of host filter', () {
      final linuxFilter = ComponentFilter(
        hostOs: 'linux',
        hostArch: 'x64',
        components: {'linux', 'web'},
      );

      final imobiledeviceVersion = ManifestArtifact(
        path: 'bin/internal/libimobiledevice.version',
        routingType: 'cdc',
        finalSize: 40,
        finalHash: 'hash_ver',
        component: 'universal',
        subComponent: 'core',
        hostOs: 'any',
        hostArch: 'any',
        isRequired: true,
      );

      final legacyIosTaggedVersion = ManifestArtifact(
        path: 'bin/internal/libimobiledevice.version',
        routingType: 'cdc',
        finalSize: 40,
        finalHash: 'hash_ver',
        component: 'ios',
        subComponent: 'usb_tools',
        hostOs: 'macos',
        hostArch: 'any',
        isRequired: false,
      );

      expect(linuxFilter.matches(imobiledeviceVersion), isTrue);
      // Even if an older manifest tagged it as ios/macos, bin/internal/ is unconditionally matched
      expect(linuxFilter.matches(legacyIosTaggedVersion), isTrue);
    });
  });
}
