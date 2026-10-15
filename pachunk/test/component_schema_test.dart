import 'dart:io';

import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:test/test.dart';

void main() {
  group('Component Schema Roundtripping', () {
    final testArtifact = ManifestArtifact(
      path: 'bin/cache/artifacts/engine/android-arm64-release/libflutter.so',
      routingType: 'cdc',
      finalSize: 1234567,
      finalHash: 'deadbeef1234',
      mode: 493,
      component: 'android',
      subComponent: 'engine',
      hostOs: 'linux',
      hostArch: 'x64',
      targetAbi: 'arm64',
      buildMode: 'release',
      isRequired: false,
      isDebugSymbol: false,
    );

    final debugPdbArtifact = ManifestArtifact(
      path: 'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
      routingType: 'blob',
      finalSize: 54321,
      finalHash: 'cafebebe9999',
      mode: 420,
      component: 'windows',
      subComponent: null,
      hostOs: 'windows',
      hostArch: 'x64',
      targetAbi: 'x64',
      buildMode: 'debug',
      isRequired: false,
      isDebugSymbol: true,
    );

    final requiredArtifact = ManifestArtifact(
      path: 'bin/flutter',
      routingType: 'blob',
      finalSize: 1024,
      finalHash: '112233445566',
      mode: 493,
      component: 'universal',
      subComponent: 'tool',
      hostOs: 'any',
      hostArch: 'any',
      targetAbi: 'any',
      buildMode: 'any',
      isRequired: true,
      isDebugSymbol: false,
    );

    final sampleManifest = ReleaseManifest(
      manifestVersion: '1',
      releaseId: '3.44.8',
      totalUncompressedSize: 1234567 + 54321 + 1024,
      artifacts: [testArtifact, debugPdbArtifact, requiredArtifact],
    );

    test('JSON Roundtrip preserving all component taxonomy fields', () {
      final jsonMap = sampleManifest.toJson();
      final restored = ReleaseManifest.fromJson(jsonMap);

      expect(restored.artifacts.length, equals(3));
      final a0 = restored.artifacts[0];
      expect(a0.component, equals('android'));
      expect(a0.subComponent, equals('engine'));
      expect(a0.hostOs, equals('linux'));
      expect(a0.hostArch, equals('x64'));
      expect(a0.targetAbi, equals('arm64'));
      expect(a0.buildMode, equals('release'));
      expect(a0.isRequired, isFalse);
      expect(a0.isDebugSymbol, isFalse);

      final a1 = restored.artifacts[1];
      expect(a1.component, equals('windows'));
      expect(a1.subComponent, isNull);
      expect(a1.isDebugSymbol, isTrue);

      final a2 = restored.artifacts[2];
      expect(a2.component, equals('universal'));
      expect(a2.isRequired, isTrue);
    });

    test('FlatBuffer Serialization & Deserialization with taxonomy fields', () {
      final fbBytes = ManifestFlatBuffer.serialize(sampleManifest);
      final restored = ManifestFlatBuffer.deserialize(fbBytes);

      expect(restored.releaseId, equals('3.44.8'));
      expect(restored.artifacts.length, equals(3));

      final a0 = restored.artifacts[0];
      expect(a0.component, equals('android'));
      expect(a0.subComponent, equals('engine'));
      expect(a0.hostOs, equals('linux'));
      expect(a0.hostArch, equals('x64'));
      expect(a0.targetAbi, equals('arm64'));
      expect(a0.buildMode, equals('release'));
      expect(a0.isRequired, isFalse);
      expect(a0.isDebugSymbol, isFalse);

      final a1 = restored.artifacts[1];
      expect(a1.component, equals('windows'));
      expect(a1.subComponent, isNull);
      expect(a1.isDebugSymbol, isTrue);

      final a2 = restored.artifacts[2];
      expect(a2.component, equals('universal'));
      expect(a2.isRequired, isTrue);
    });

    test('FlatBuffer ManifestConverter Roundtrip with taxonomy fields', () {
      final tempDir = Directory.systemTemp.createTempSync('schema_test_');
      try {
        final fbFile = File('${tempDir.path}/test_manifest.fb.zst');
        ManifestConverter.save(sampleManifest, fbFile.path);

        final restored = ManifestConverter.load(fbFile.path);
        expect(restored.releaseId, equals('3.44.8'));
        expect(restored.artifacts.length, equals(3));

        final a0 = restored.artifacts[0];
        expect(a0.component, equals('android'));
        expect(a0.subComponent, equals('engine'));
        expect(a0.hostOs, equals('linux'));
        expect(a0.hostArch, equals('x64'));
        expect(a0.targetAbi, equals('arm64'));
        expect(a0.buildMode, equals('release'));
        expect(a0.isRequired, isFalse);
        expect(a0.isDebugSymbol, isFalse);

        final a1 = restored.artifacts[1];
        expect(a1.component, equals('windows'));
        expect(a1.isDebugSymbol, isTrue);

        final a2 = restored.artifacts[2];
        expect(a2.component, equals('universal'));
        expect(a2.isRequired, isTrue);
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });
  });
}
