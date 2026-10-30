import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/common/sharded_manifest_codec.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/tri_path_dispatcher.dart';

void main() {
  group('ShardedManifestCodec Format & Invariants', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync(
        'sharded_manifest_codec_test_',
      );
    });

    tearDown(() {
      tempDir.deleteSync(recursive: true);
    });

    ReleaseManifest createTestManifest({
      int artifactCount = 30,
      bool includeArchives = true,
    }) {
      final artifacts = <ManifestArtifact>[];
      for (var i = 0; i < artifactCount; i++) {
        final path = switch (i % 6) {
          0 => 'bin/cache/dart-sdk/bin/dart_$i',
          1 =>
            'bin/cache/dart-sdk/bin/snapshots/analysis_server_$i.dart.snapshot',
          2 => 'bin/cache/artifacts/engine/android-arm-profile/flutter_$i.jar',
          3 => encodeArchivePath(
            'bin/cache/artifacts/engine/android-arm-profile/flutter_$i.jar',
            'classes.dex',
          ),
          4 =>
            'bin/cache/artifacts/engine/windows-x64/flutter_windows_$i.dll.pdb',
          _ => 'packages/flutter_tools/lib/src/runner/flutter_command_$i.dart',
        };
        final chunkHex = crypto.sha256
            .convert(utf8.encode('chunk_$i'))
            .toString()
            .substring(0, 32);
        artifacts.add(
          ManifestArtifact(
            path: path,
            routingType: 'cdc',
            finalHash: 'hash_$i',
            finalSize: 1000 + i * 50,
            chunks: [
              ManifestChunk(hash: 'xxh128:$chunkHex', size: 1000 + i * 50),
            ],
          ),
        );
      }

      if (includeArchives) {
        artifacts.add(
          ManifestArtifact(
            path: 'bin/cache/artifacts/engine/common/flutter_patched_sdk.zip',
            routingType: 'cdc',
            finalHash: 'zip_hash',
            finalSize: 50000,
            chunks: [
              ManifestChunk(
                hash: 'xxh128:11112222333344445555666677778888',
                size: 50000,
              ),
            ],
          ),
        );
        artifacts.add(
          ManifestArtifact(
            path: encodeArchivePath(
              'bin/cache/artifacts/engine/common/flutter_patched_sdk.zip',
              'platform_strong.dill',
            ),
            routingType: 'cdc',
            finalHash: 'dill_hash',
            finalSize: 25000,
            chunks: [
              ManifestChunk(
                hash: 'xxh128:99998888777766665555444433332222',
                size: 25000,
              ),
            ],
          ),
        );
        artifacts.add(
          ManifestArtifact(
            path: 'bin/cache/artifacts/engine/windows-x64/symbols.zip',
            routingType: 'cdc',
            finalHash: 'sym_zip_hash',
            finalSize: 80000,
            chunks: [
              ManifestChunk(
                hash: 'xxh128:12341234123412341234123412341234',
                size: 80000,
              ),
            ],
          ),
        );
        artifacts.add(
          ManifestArtifact(
            path: encodeArchivePath(
              'bin/cache/artifacts/engine/windows-x64/symbols.zip',
              'engine.pdb',
            ),
            routingType: 'cdc',
            finalHash: 'inner_pdb_hash',
            finalSize: 40000,
            chunks: [
              ManifestChunk(
                hash: 'xxh128:56785678567856785678567856785678',
                size: 40000,
              ),
            ],
          ),
        );
      }

      artifacts.sort(ShardedManifestCodec.compareCanonicalArtifactOrder);

      return ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.8',
        engineRevision: 'abc123def456',
        totalUncompressedSize: 1500000,
        artifacts: artifacts,
        infoBlock: {'channel': 'stable', 'framework_version': '3.47.8'},
      );
    }

    test('4 KiB PMSI skippable frame binary layout invariants', () {
      final manifest = createTestManifest();
      final encoded = ShardedManifestCodec.encode(manifest);

      expect(encoded.length, greaterThanOrEqualTo(defaultPmsiIndexBytes));
      expect(ShardedManifestCodec.isSkippablePmsiFrame(encoded), isTrue);

      final bd = ByteData.sublistView(encoded);
      final magic = bd.getUint32(0, Endian.little);
      final framePayloadSize = bd.getUint32(4, Endian.little);
      final tag = bd.getUint32(8, Endian.little);
      final version = bd.getUint16(12, Endian.little);

      expect(magic, equals(zstdSkippableMagic0));
      expect(framePayloadSize, equals(defaultPmsiIndexBytes - 8));
      expect(tag, equals(pmsiMagicTag)); // 'PMSI' in ASCII little-endian
      expect(version, equals(pmsiFormatVersion));

      final directory = ShardedManifestCodec.parseDirectory(
        Uint8List.sublistView(encoded, 0, defaultPmsiIndexBytes),
      );
      expect(directory.shards.isNotEmpty, isTrue);

      // Shard 0 must always be the header shard
      final shard0 = directory.shards.first;
      expect(shard0.index, equals(0));
      expect(shard0.key.component, equals(headerShardKey.component));
      expect(shard0.key.hostOs, equals('any'));
      expect(shard0.key.hostArch, equals('any'));
      expect(shard0.key.targetAbi, equals('any'));
      expect(shard0.isDebugSymbol, isFalse);
      expect(shard0.byteOffset, equals(defaultPmsiIndexBytes));
    });

    test('100% Lossless round-trip encode and decode without filter', () {
      final original = createTestManifest(artifactCount: 50);
      final encoded = ShardedManifestCodec.encode(original);

      final decoded = ShardedManifestCodec.decode(encoded);

      expect(decoded.releaseId, equals(original.releaseId));
      expect(decoded.engineRevision, equals(original.engineRevision));
      expect(
        decoded.totalUncompressedSize,
        equals(original.totalUncompressedSize),
      );
      expect(decoded.artifacts.length, equals(original.artifacts.length));

      for (var i = 0; i < original.artifacts.length; i++) {
        final origArt = original.artifacts[i];
        final decArt = decoded.artifacts[i];
        expect(decArt.path, equals(origArt.path));
        expect(decArt.finalSize, equals(origArt.finalSize));
        expect(decArt.routingType, equals(origArt.routingType));
        expect(decArt.chunks?.length, equals(origArt.chunks?.length));
        if (origArt.chunks != null && origArt.chunks!.isNotEmpty) {
          expect(decArt.chunks![0].hash, equals(origArt.chunks![0].hash));
          expect(decArt.chunks![0].size, equals(origArt.chunks![0].size));
        }
      }

      expect(
        decoded.infoBlock['framework_version'],
        equals(original.infoBlock['framework_version']),
      );
    });

    test('Archive parent and inner member archive!entry are co-located in same 5-tuple shard', () {
      final manifest = createTestManifest();
      final profile = PachunkProjectProfile();
      final encoded = ShardedManifestCodec.encode(manifest, profile: profile);

      // Verify classification
      final archiveParentEntry =
          'bin/cache/artifacts/engine/common/flutter_patched_sdk.zip';
      final archiveInnerEntry = encodeArchivePath(
        'bin/cache/artifacts/engine/common/flutter_patched_sdk.zip',
        'platform_strong.dill',
      );
      final zipPdbParent = 'bin/cache/artifacts/engine/windows-x64/symbols.zip';
      final zipPdbInner = encodeArchivePath(
        'bin/cache/artifacts/engine/windows-x64/symbols.zip',
        'engine.pdb',
      );

      // Both should have identical 5-tuple classification
      final parentClass = profile.classifier.classifyArtifact(
        archiveParentEntry,
      );
      final innerClass = profile.classifier.classifyArtifact(archiveInnerEntry);

      expect(innerClass.component, equals(parentClass.component));
      expect(innerClass.hostOs, equals(parentClass.hostOs));
      expect(innerClass.hostArch, equals(parentClass.hostArch));
      expect(innerClass.targetAbi, equals(parentClass.targetAbi));
      expect(innerClass.isDebugSymbol, equals(parentClass.isDebugSymbol));

      // Inner .pdb inside .zip must have isDebugSymbol == false (treated as archive entry)
      final zipPdbInnerClass = profile.classifier.classifyArtifact(zipPdbInner);
      final zipPdbParentClass = profile.classifier.classifyArtifact(
        zipPdbParent,
      );
      expect(zipPdbInnerClass.isDebugSymbol, isFalse);
      expect(zipPdbInnerClass.component, equals(zipPdbParentClass.component));

      // Decode with a filter that includes this component
      final filter = ComponentFilter.all().copyWith(
        components: {parentClass.component, zipPdbParentClass.component},
        hostOs: parentClass.hostOs,
        hostArch: parentClass.hostArch,
        targetAbis: {parentClass.targetAbi},
      );
      final filteredDecoded = ShardedManifestCodec.decode(
        encoded,
        filter: filter,
        profile: profile,
      );

      final paths = [for (final a in filteredDecoded.artifacts) a.path];
      expect(paths.contains(archiveParentEntry), isTrue);
      expect(paths.contains(archiveInnerEntry), isTrue);
      expect(paths.contains(zipPdbParent), isTrue);
      expect(paths.contains(zipPdbInner), isTrue);
    });

    test('Fail-closed: raw zstd decompression of multi-frame shard fails with FormatException on FPS1', () {
      final manifest = createTestManifest();
      final encoded = ShardedManifestCodec.encode(manifest);
      final dir = ShardedManifestCodec.parseDirectory(encoded);
      final firstShardBytes = Uint8List.sublistView(
        encoded,
        dir.shards.first.byteOffset,
        dir.shards.first.byteOffset + dir.shards.first.byteLength,
      );
      final rawDecompressed = TriPathDispatcher.decompressZstd(firstShardBytes);
      expect(
        () => ManifestFlatBuffer.deserialize(rawDecompressed),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('FPS1'),
          ),
        ),
      );
    });

    test('Filter normalization equivalence across presets', () {
      final manifest = createTestManifest(artifactCount: 60);
      final profile = ProjectProfile.flutter;
      final encoded = ShardedManifestCodec.encode(manifest, profile: profile);

      final presets = <ComponentFilter>[
        ComponentFilter.forCurrentPlatform(),
        const ComponentFilter(components: {'universal'}),
        const ComponentFilter(components: {'android'}),
        const ComponentFilter(components: {'windows'}, hostOs: 'windows'),
      ];

      for (final filter in presets) {
        final decoded = ShardedManifestCodec.decode(
          encoded,
          filter: filter,
          profile: profile,
        );
        final expected = profile.clientHooks.normalizeManifestForFilter(
          manifest,
          filter,
        );
        final decodedPaths = {for (final a in decoded.artifacts) a.path};
        final expectedPaths = {for (final a in expected.artifacts) a.path};
        expect(
          decodedPaths,
          equals(expectedPaths),
          reason:
              'Decoded paths must match normalized paths for filter $filter',
        );
      }
    });

    test('Header tamper detection rejects corrupted index frame', () {
      final manifest = createTestManifest();
      final encoded = ShardedManifestCodec.encode(manifest);
      final corrupted = Uint8List.fromList(encoded);

      // Tamper with byte 100 in the index frame
      corrupted[100] = corrupted[100] ^ 0xFF;

      expect(
        () => ShardedManifestCodec.parseDirectory(
          Uint8List.sublistView(corrupted, 0, defaultPmsiIndexBytes),
        ),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => ShardedManifestCodec.decode(corrupted),
        throwsA(isA<FormatException>()),
      );
    });

    test('Shard frame SHA-256 tamper rejection', () {
      final manifest = createTestManifest();
      final encoded = ShardedManifestCodec.encode(manifest);
      final dir = ShardedManifestCodec.parseDirectory(
        Uint8List.sublistView(encoded, 0, defaultPmsiIndexBytes),
      );

      final corrupted = Uint8List.fromList(encoded);
      // Tamper inside shard 0 frame payload
      final offset = dir.shards.first.byteOffset + 10;
      corrupted[offset] = corrupted[offset] ^ 0xAA;

      expect(
        () => ShardedManifestCodec.decode(corrupted),
        throwsA(isA<FormatException>()),
      );
    });

    test('Fallback to monolithic legacy .fb.zst', () {
      final manifest = createTestManifest();
      final file = File(p.join(tempDir.path, 'legacy.fb.zst'));
      ManifestConverter.save(manifest, file.path, sharded: false);

      final rawBytes = file.readAsBytesSync();
      // Legacy single-frame starts with 0xFD2FB528
      expect(ShardedManifestCodec.isSkippablePmsiFrame(rawBytes), isFalse);
      expect(rawBytes[0], equals(0x28));
      expect(rawBytes[1], equals(0xB5));
      expect(rawBytes[2], equals(0x2F));
      expect(rawBytes[3], equals(0xFD));

      final loaded = ManifestConverter.load(file.path);
      expect(loaded.releaseId, equals(manifest.releaseId));
      expect(loaded.artifacts.length, equals(manifest.artifacts.length));

      final decompressFlat = TriPathDispatcher.decompressZstd(rawBytes);
      final fromFlat = ManifestFlatBuffer.deserialize(decompressFlat);
      expect(fromFlat.releaseId, equals(manifest.releaseId));
    });

    test('PmsiDirectory.coalesceRanges merges adjacent shards within gap threshold', () {
      final dummyHash = Uint8List(32);
      final dir = PmsiDirectory(
        version: 1,
        flags: 0,
        indexFrameBytes: 4096,
        totalFileBytes: 9596,
        totalUncompressedBytes: 20000,
        headerSelfSha256: dummyHash,
        merkleRootSha256: dummyHash,
        shards: [
          PmsiShardEntry(
            index: 0,
            key: headerShardKey,
            entryFlags: 0x02, // isHeaderShard
            artifactCount: 5,
            byteOffset: 4096,
            byteLength: 1000,
            uncompressedLength: 2500,
            frameSha256: dummyHash,
          ),
          PmsiShardEntry(
            index: 1,
            key: (
              component: 'core',
              hostOs: 'linux',
              hostArch: 'x64',
              targetAbi: 'any',
              isDebugSymbol: false,
            ),
            entryFlags: 0,
            artifactCount: 10,
            byteOffset: 5096, // directly adjacent: 4096 + 1000 = 5096 (gap = 0)
            byteLength: 2000,
            uncompressedLength: 5000,
            frameSha256: dummyHash,
          ),
          PmsiShardEntry(
            index: 2,
            key: (
              component: 'android',
              hostOs: 'linux',
              hostArch: 'x64',
              targetAbi: 'arm64',
              isDebugSymbol: false,
            ),
            entryFlags: 0,
            artifactCount: 8,
            byteOffset: 8096, // gap = 8096 - (5096 + 2000) = 1000
            byteLength: 1500,
            uncompressedLength: 4000,
            frameSha256: dummyHash,
          ),
        ],
      );

      // With gap threshold 500, shards 0 and 1 merge, shard 2 stays separate
      final coalescedNarrow = dir.coalesceRanges([
        dir.shards[0],
        dir.shards[1],
        dir.shards[2],
      ], maxGapBytes: 500);
      expect(coalescedNarrow.length, equals(2));
      expect(coalescedNarrow[0].start, equals(4096));
      expect(
        coalescedNarrow[0].endInclusive,
        equals(7095),
      ); // [4096, 7096) -> 7095
      expect(coalescedNarrow[0].shards.length, equals(2));
      expect(coalescedNarrow[1].start, equals(8096));
      expect(
        coalescedNarrow[1].endInclusive,
        equals(9595),
      ); // [8096, 9596) -> 9595

      // With gap threshold 2000, all three coalesce into 1 range
      final coalescedWide = dir.coalesceRanges([
        dir.shards[0],
        dir.shards[1],
        dir.shards[2],
      ], maxGapBytes: 2000);
      expect(coalescedWide.length, equals(1));
      expect(coalescedWide[0].start, equals(4096));
      expect(coalescedWide[0].endInclusive, equals(9595));
      expect(coalescedWide[0].shards.length, equals(3));
    });

    test('reconstructSubsetFile creates valid self-contained .fb.zst with zero recompression', () {
      final manifest = createTestManifest(artifactCount: 30);
      final profile = PachunkProjectProfile();
      final fullBytes = ShardedManifestCodec.encode(manifest, profile: profile);
      final dir = ShardedManifestCodec.parseDirectory(
        Uint8List.sublistView(fullBytes, 0, defaultPmsiIndexBytes),
      );

      // Select shard 0 (header) and shard 1
      final selectedShards = [dir.shards[0], dir.shards[1]];
      final shardFrames = <int, Uint8List>{};
      for (final shard in selectedShards) {
        shardFrames[shard.index] = Uint8List.sublistView(
          fullBytes,
          shard.byteOffset,
          shard.byteOffset + shard.byteLength,
        );
      }

      final subsetBytes = ShardedManifestCodec.reconstructSubsetFile(
        originalDirectory: dir,
        selectedShards: selectedShards,
        compressedFramesByShardIndex: shardFrames,
      );

      expect(ShardedManifestCodec.isSkippablePmsiFrame(subsetBytes), isTrue);
      final subsetDir = ShardedManifestCodec.parseDirectory(
        Uint8List.sublistView(subsetBytes, 0, defaultPmsiIndexBytes),
      );
      expect(subsetDir.shards.length, equals(2));

      // Each shard frame in the subset must match bit-identically (zero recompression)
      for (var i = 0; i < subsetDir.shards.length; i++) {
        final subsetShard = subsetDir.shards[i];
        final origShard = selectedShards[i];
        final frameData = Uint8List.sublistView(
          subsetBytes,
          subsetShard.byteOffset,
          subsetShard.byteOffset + subsetShard.byteLength,
        );
        expect(
          crypto.sha256.convert(frameData).bytes,
          equals(origShard.frameSha256),
        );
      }

      // Decompressing subset with standard zstd -d / TriPathDispatcher works cleanly
      final decompressedFlatBuffer = TriPathDispatcher.decompressZstd(
        subsetBytes,
      );
      final deserialized = ManifestFlatBuffer.deserialize(
        decompressedFlatBuffer,
      );
      expect(deserialized.releaseId, equals(manifest.releaseId));
    });

    test('multi-host artifacts sharing identical path are partitioned into distinct host shards', () {
      const archivePath = 'bin/cache/dart-sdk/lib/internal/libraries.zip';
      final innerPath = encodeArchivePath(archivePath, 'libraries.json');
      final manifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.9',
        totalUncompressedSize: 700,
        artifacts: [
          ManifestArtifact(
            path: 'bin/flutter',
            routingType: RoutingType.cdc.value,
            finalSize: 100,
            finalHash: '1111111111111111111111111111111111111111111111111111111111111111',
            component: 'universal',
            hostOs: 'any',
            hostArch: 'any',
            chunks: const [
              ManifestChunk(
                hash: '00000000000000000000000000000001',
                size: 100,
                packOffset: 0,
                packLength: 50,
              ),
            ],
          ),
          ManifestArtifact(
            path: 'bin/cache/dart-sdk/LICENSE',
            routingType: RoutingType.cdc.value,
            finalSize: 100,
            finalHash: '2222222222222222222222222222222222222222222222222222222222222222',
            component: 'universal',
            hostOs: 'linux',
            hostArch: 'x64',
            chunks: const [
              ManifestChunk(
                hash: '00000000000000000000000000000002',
                size: 100,
                packOffset: 50,
                packLength: 50,
              ),
            ],
          ),
          ManifestArtifact(
            path: 'bin/cache/dart-sdk/LICENSE',
            routingType: RoutingType.cdc.value,
            finalSize: 100,
            finalHash: '3333333333333333333333333333333333333333333333333333333333333333',
            component: 'universal',
            hostOs: 'windows',
            hostArch: 'x64',
            chunks: const [
              ManifestChunk(
                hash: '00000000000000000000000000000003',
                size: 100,
                packOffset: 100,
                packLength: 50,
              ),
            ],
          ),
          ManifestArtifact(
            path: archivePath,
            routingType: RoutingType.archive.value,
            finalSize: 100,
            finalHash: '4444444444444444444444444444444444444444444444444444444444444444',
            component: 'universal',
            hostOs: 'linux',
            hostArch: 'x64',
            chunks: const [],
          ),
          ManifestArtifact(
            path: innerPath,
            routingType: RoutingType.cdc.value,
            finalSize: 100,
            finalHash: '5555555555555555555555555555555555555555555555555555555555555555',
            component: 'universal',
            hostOs: 'linux',
            hostArch: 'x64',
            chunks: const [
              ManifestChunk(
                hash: '00000000000000000000000000000005',
                size: 100,
                packOffset: 150,
                packLength: 50,
              ),
            ],
          ),
          ManifestArtifact(
            path: archivePath,
            routingType: RoutingType.archive.value,
            finalSize: 100,
            finalHash: '6666666666666666666666666666666666666666666666666666666666666666',
            component: 'universal',
            hostOs: 'windows',
            hostArch: 'x64',
            chunks: const [],
          ),
          ManifestArtifact(
            path: innerPath,
            routingType: RoutingType.cdc.value,
            finalSize: 100,
            finalHash: '7777777777777777777777777777777777777777777777777777777777777777',
            component: 'universal',
            hostOs: 'windows',
            hostArch: 'x64',
            chunks: const [
              ManifestChunk(
                hash: '00000000000000000000000000000007',
                size: 100,
                packOffset: 200,
                packLength: 50,
              ),
            ],
          ),
        ],
      );

      final encoded = ShardedManifestCodec.encode(manifest);
      final dir = ShardedManifestCodec.parseDirectory(encoded);
      const linuxFilter = ComponentFilter(
        components: {'universal'},
        hostOs: 'linux',
        hostArch: 'x64',
      );
      final selected = dir.selectShards(linuxFilter);
      expect([
        for (final s in selected) (s.key.hostOs, s.key.hostArch),
      ], contains(('linux', 'x64')));
      expect([
        for (final s in selected) s.key.hostOs,
      ], isNot(contains('windows')));

      final decodedLinux = ShardedManifestCodec.decode(
        encoded,
        filter: linuxFilter,
      );
      final lic = [
        for (final a in decodedLinux.artifacts)
          if (a.path == 'bin/cache/dart-sdk/LICENSE') a,
      ];
      expect(lic, hasLength(1));
      expect(
        lic.single.finalHash,
        equals(
          'sha256:2222222222222222222222222222222222222222222222222222222222222222',
        ),
      );
      expect(lic.single.hostOs, equals('linux'));

      final inner = [
        for (final a in decodedLinux.artifacts)
          if (a.path == innerPath) a,
      ];
      expect(inner, hasLength(1));
      expect(
        inner.single.finalHash,
        equals(
          'sha256:5555555555555555555555555555555555555555555555555555555555555555',
        ),
      );
      expect(inner.single.hostOs, equals('linux'));
    });
  });
}
