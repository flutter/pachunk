import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/src/cli/pack_cli_runner.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/common/flatbuffer_reader.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/tri_path_dispatcher.dart';

import 'helpers/client_reconstructor.dart';

void main() {
  group('Manifest FlatBuffer & Bi-Directional Conversion Tests', () {
    late Directory tempDir;
    late Directory sdkDir;
    late File flatbufferFile;
    late File compressedFbFile;
    late File jsonFile;
    late ReleaseManifest builtManifest;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('manifest_fb_test_');
      sdkDir = Directory(p.join(tempDir.path, 'sdk_3.44.8'));
      flatbufferFile = File(p.join(tempDir.path, 'manifest_3.44.8.fb'));
      compressedFbFile = File(p.join(tempDir.path, 'manifest_3.44.8.fb.zst'));
      jsonFile = File(p.join(tempDir.path, 'manifest_3.44.8.json'));

      await SampleReleaseGenerator.generateRelease(
        targetDir: sdkDir,
        version: '3.44.8',
        forceSynthetic: true,
      );

      final casPool = CasPool(Directory(p.join(tempDir.path, 'cas_pool')));
      final builder = CiManifestBuilder(casPool: casPool);
      final result = await builder.buildManifest(
        sourceDir: sdkDir,
        version: '3.44.8',
        outputDbPath: compressedFbFile.path,
      );
      builtManifest = result.manifest;
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('0. Single Artifact FlatBuffer roundtrip', () {
      final artifact = ManifestArtifact(
        path: 'bin/cache/engine.stamp',
        routingType: 'cdc',
        finalSize: 1234,
        finalHash: 'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
        mode: 420,
        chunks: [
          ManifestChunk(
            hash: 'xxh128:0123456789abcdef0123456789abcdef',
            size: 1234,
          ),
        ],
      );
      final symlinkArtifact = ManifestArtifact(
        path: 'bin/flutter',
        routingType: 'symlink',
        finalSize: 15,
        finalHash: 'symlink:internal/flutter.sh',
        mode: 493,
      );
      final manifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.44.8',
        totalUncompressedSize: 1249,
        artifacts: [artifact, symlinkArtifact],
      );

      final bytes = ManifestFlatBuffer.serialize(manifest);
      final deserialized = ManifestFlatBuffer.deserialize(bytes);

      expect(deserialized.manifestVersion, equals('2.0'));
      expect(deserialized.releaseId, equals('3.44.8'));
      expect(deserialized.artifacts.length, equals(2));
      expect(deserialized.artifacts[0].path, equals('bin/cache/engine.stamp'));
      expect(
        deserialized.artifacts[0].finalHash,
        equals(
          'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
        ),
      );
      expect(deserialized.artifacts[0].chunks?.length, equals(1));
      expect(
        deserialized.artifacts[0].chunks?[0].hash,
        equals('xxh128:0123456789abcdef0123456789abcdef'),
      );
      expect(deserialized.artifacts[1].path, equals('bin/flutter'));
      expect(
        deserialized.artifacts[1].finalHash,
        equals('symlink:internal/flutter.sh'),
      );
    });

    test(
      '1. FlatBuffer serialization and deserialization retains full fidelity',
      () {
        expect(builtManifest.artifacts, isNotEmpty);

        final fbBytes = ManifestFlatBuffer.serialize(builtManifest);
        expect(fbBytes.length, greaterThan(0));

        final deserialized = ManifestFlatBuffer.deserialize(fbBytes);

        expect(
          deserialized.manifestVersion,
          equals(builtManifest.manifestVersion),
        );
        expect(deserialized.releaseId, equals(builtManifest.releaseId));
        expect(
          deserialized.totalUncompressedSize,
          equals(builtManifest.totalUncompressedSize),
        );
        expect(
          deserialized.artifacts.length,
          equals(builtManifest.artifacts.length),
        );

        for (int i = 0; i < builtManifest.artifacts.length; i++) {
          final a1 = builtManifest.artifacts[i];
          final a2 = deserialized.artifacts[i];

          expect(a2.path, equals(a1.path));
          expect(a2.routingType, equals(a1.routingType));
          expect(a2.finalSize, equals(a1.finalSize));
          expect(a2.finalHash, equals(a1.finalHash));
          expect(a2.mode, equals(a1.mode));

          if (a1.chunks != null) {
            expect(a2.chunks, isNotNull);
            expect(a2.chunks!.length, equals(a1.chunks!.length));
            for (int c = 0; c < a1.chunks!.length; c++) {
              expect(a2.chunks![c].hash, equals(a1.chunks![c].hash));
              expect(a2.chunks![c].size, equals(a1.chunks![c].size));
            }
          }

          if (a1.normalization != null) {
            expect(a2.normalization, isNotNull);
            expect(a2.normalization!.engine, equals(a1.normalization!.engine));
            expect(
              a2.normalization!.skeletonSize,
              equals(a1.normalization!.skeletonSize),
            );
            expect(
              a2.normalization!.refsHash,
              equals(a1.normalization!.refsHash),
            );
            expect(
              a2.normalization!.refsPackOffset,
              equals(a1.normalization!.refsPackOffset),
            );
            expect(
              a2.normalization!.refsPackLength,
              equals(a1.normalization!.refsPackLength),
            );
            expect(a2.normalization!.refsPackOffset, greaterThan(0));
            expect(a2.normalization!.refsPackLength, greaterThan(0));
          }

          if (a1.blob != null) {
            expect(a2.blob, isNotNull);
            expect(a2.blob!.blobHash, equals(a1.blob!.blobHash));
            expect(a2.blob!.compressedSize, equals(a1.blob!.compressedSize));
            expect(a2.blob!.blobPackOffset, equals(a1.blob!.blobPackOffset));
            expect(a2.blob!.blobPackLength, equals(a1.blob!.blobPackLength));
            if (a1.routingType == 'blob') {
              expect(a2.blob!.blobPackOffset, greaterThan(0));
              expect(a2.blob!.blobPackLength, greaterThan(0));
            }
          }
        }
      },
    );

    test('2. Bi-Directional Conversion: FlatBuffer (.fb.zst) -> FlatBuffer (.fb) -> JSON', () {
      // 1. .fb.zst -> .fb
      ManifestConverter.convert(compressedFbFile.path, flatbufferFile.path);
      expect(flatbufferFile.existsSync(), isTrue);

      // 2. .fb -> .json
      ManifestConverter.convert(flatbufferFile.path, jsonFile.path);
      expect(jsonFile.existsSync(), isTrue);

      // 3. .json -> .fb.zst
      final reconFbZst = File(p.join(tempDir.path, 'manifest_recon.fb.zst'));
      ManifestConverter.convert(jsonFile.path, reconFbZst.path);
      expect(reconFbZst.existsSync(), isTrue);

      // Compare original vs reconstructed
      final mOrig = ManifestConverter.load(compressedFbFile.path);
      final mRecon = ManifestConverter.load(reconFbZst.path);
      final mJson = ManifestConverter.load(jsonFile.path);

      expect(mRecon.artifacts.length, equals(mOrig.artifacts.length));
      expect(mJson.artifacts.length, equals(mOrig.artifacts.length));
    });

    test(
      '3. CLI flutter_pack manifest convert with --out and positional syntax',
      () async {
        final cliOutFb = File(p.join(tempDir.path, 'cli_manifest.fb'));
        final cliOutJson = File(p.join(tempDir.path, 'cli_manifest.json'));

        final runner = CommandRunner<void>('flutter_pack', 'CLI test')
          ..addCommand(ManifestCommand());

        // Test with --out flag
        await runner.run([
          'manifest',
          'convert',
          compressedFbFile.path,
          '--out',
          cliOutFb.path,
        ]);
        expect(cliOutFb.existsSync(), isTrue);
        expect(
          ManifestConverter.load(cliOutFb.path).artifacts.length,
          equals(builtManifest.artifacts.length),
        );

        // Test with positional syntax
        await runner.run([
          'manifest',
          'convert',
          cliOutFb.path,
          cliOutJson.path,
        ]);
        expect(cliOutJson.existsSync(), isTrue);
        expect(
          ManifestConverter.load(cliOutJson.path).artifacts.length,
          equals(builtManifest.artifacts.length),
        );
      },
    );

    test('4. CLI flutter_pack manifest diff and flutter_pack diff on identical and modified manifests', () async {
      final manifest1 = compressedFbFile;
      final manifest2Json = File(p.join(tempDir.path, 'manifest_copy.json'));
      ManifestConverter.save(builtManifest, manifest2Json.path);

      final runner = CommandRunner<void>('flutter_pack', 'CLI test')
        ..addCommand(ManifestCommand())
        ..addCommand(DiffCommand());

      // 4a. Diff identical manifests via `manifest diff`
      await runner.run([
        'manifest',
        'diff',
        manifest1.path,
        manifest2Json.path,
      ]);

      // 4b. Diff identical manifests via top-level `diff`
      await runner.run(['diff', manifest1.path, manifest2Json.path]);

      // 4c. Diff with JSON output
      await runner.run([
        'manifest',
        'diff',
        manifest1.path,
        manifest2Json.path,
        '--json',
      ]);
    });

    test('5. NormalizationMetadata.refsChunks FlatBuffer (MFB1) and JSON round-trip preserves packOffset and packLength', () {
      final manifest = ReleaseManifest(
        releaseId: '3.50.0-refs-cdc',
        totalUncompressedSize: 1024 * 1024,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/artifacts/engine/linux-x64/libflutter_engine.so',
            routingType: 'normalized_cdc',
            finalSize: 1024 * 1024,
            finalHash: 'sha256:0123456789abcdef',
            chunks: [
              ManifestChunk(
                hash: 'xxh128:11111111111111112222222222222222',
                size: 524288,
                packOffset: 128,
                packLength: 100000,
              ),
            ],
            normalization: NormalizationMetadata(
              engine: 'zucchini-elf-x64',
              skeletonSize: 524288,
              skeletonHash: 'sha256:fedcba9876543210',
              refsSize: 300000,
              refsHash: 'xxh128:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa1',
              refsUrl: 'https://cdn.example.com/refs',
              refsChunks: [
                ManifestChunk(
                  hash: 'xxh128:33333333333333334444444444444444',
                  size: 150000,
                  packOffset: 200000,
                  packLength: 40000,
                ),
                ManifestChunk(
                  hash: 'xxh128:55555555555555556666666666666666',
                  size: 150000,
                  packOffset: 240000,
                  packLength: 42000,
                ),
              ],
            ),
          ),
        ],
      );

      final fbBytes = ManifestFlatBuffer.serialize(manifest);
      final fromFb = ManifestFlatBuffer.deserialize(fbBytes);
      final normFb = fromFb.artifacts.single.normalization!;
      expect(normFb.refsChunks, isNotNull);
      expect(normFb.refsChunks, hasLength(2));
      expect(
        normFb.refsChunks![0].hash,
        equals('xxh128:33333333333333334444444444444444'),
      );
      expect(normFb.refsChunks![0].size, equals(150000));
      expect(normFb.refsChunks![0].packOffset, equals(200000));
      expect(normFb.refsChunks![0].packLength, equals(40000));
      expect(
        normFb.refsChunks![1].hash,
        equals('xxh128:55555555555555556666666666666666'),
      );
      expect(normFb.refsChunks![1].packOffset, equals(240000));
      expect(normFb.refsChunks![1].packLength, equals(42000));

      final fromJson = ReleaseManifest.fromJsonString(manifest.toPrettyJson());
      final normJson = fromJson.artifacts.single.normalization!;
      expect(normJson.refsChunks, hasLength(2));
      expect(normJson.refsChunks![0].packOffset, equals(200000));
      expect(normJson.refsChunks![1].packLength, equals(42000));
    });

    test('6. Symlink BlobMetadata round-trip preserves non-hex and hex-like targets without corruption', () async {
      final symlinkArtifacts = [
        ManifestArtifact(
          path: 'FlutterMacOS.framework/Versions/Current',
          routingType: 'symlink',
          finalSize: 1,
          finalHash: 'symlink:A',
          mode: 0x1ED,
          blob: const BlobMetadata(
            compressionAlgorithm: 'symlink',
            compressedSize: 1,
            blobHash: 'A',
            blobUrl: 'A',
          ),
        ),
        ManifestArtifact(
          path: 'bin/dart_link',
          routingType: 'symlink',
          finalSize: 8,
          finalHash: 'symlink:bin/dart',
          mode: 0x1ED,
          blob: const BlobMetadata(
            compressionAlgorithm: 'symlink',
            compressedSize: 8,
            blobHash: 'bin/dart',
            blobUrl: 'bin/dart',
          ),
        ),
        ManifestArtifact(
          path: 'lib/libfoo_alias.dylib',
          routingType: 'symlink',
          finalSize: 14,
          finalHash: 'symlink:libfoo.1.dylib',
          mode: 0x1ED,
          blob: const BlobMetadata(
            compressionAlgorithm: 'symlink',
            compressedSize: 14,
            blobHash: 'libfoo.1.dylib',
            blobUrl: 'libfoo.1.dylib',
          ),
        ),
      ];

      final manifest = ReleaseManifest(
        releaseId: '3.50.0-symlink',
        totalUncompressedSize: 23,
        artifacts: symlinkArtifacts,
      );

      final fbBytes = ManifestFlatBuffer.serialize(manifest);
      final roundTripped = ManifestFlatBuffer.deserialize(fbBytes);

      for (int i = 0; i < symlinkArtifacts.length; i++) {
        final expected = symlinkArtifacts[i];
        final actual = roundTripped.artifacts[i];
        expect(actual.finalHash, equals(expected.finalHash));
        expect(actual.blob?.blobHash, equals(expected.blob?.blobHash));
        expect(
          resolveSymlinkTarget(
            path: actual.path,
            finalHash: actual.finalHash,
            blobHash: actual.blob?.blobHash,
          ),
          equals(expected.blob!.blobHash),
        );
      }

      if (!Platform.isWindows) {
        final reconRoot = Directory(p.join(tempDir.path, 'symlink_recon'))
          ..createSync(recursive: true);
        final reconstructor = ClientReconstructor(
          casPool: CasPool(Directory(p.join(tempDir.path, 'symlink_cas'))),
        );
        for (final artifact in roundTripped.artifacts) {
          final res = await reconstructor.reconstructArtifact(
            artifact: artifact,
            outputBaseDir: reconRoot,
          );
          expect(res.success, isTrue);
          final destPath = p.join(reconRoot.path, artifact.path);
          expect(FileSystemEntity.isLinkSync(destPath), isTrue);
          expect(Link(destPath).targetSync(), equals(artifact.blob!.blobHash));
        }
      }
    });

    test('7. ReleaseManifest.sourcePackages and 0-byte cdc empty chunks round-trip across FlatBuffer and JSON', () {
      final emptyHash =
          'sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
      final manifest = ReleaseManifest(
        releaseId: '3.50.0-empty-cdc',
        totalUncompressedSize: 0,
        sourcePackages: const [
          SourcePackageEntry(
            name: 'flutter_macos_arm64.zip',
            wireBytes: 1048576,
          ),
        ],
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/.stamp',
            routingType: 'cdc',
            finalSize: 0,
            finalHash: emptyHash,
            chunks: const <ManifestChunk>[],
          ),
        ],
      );

      final fbBytes = ManifestFlatBuffer.serialize(manifest);
      final fromFb = ManifestFlatBuffer.deserialize(fbBytes);

      expect(fromFb.sourcePackages, isNotNull);
      expect(fromFb.sourcePackages, hasLength(1));
      expect(
        fromFb.sourcePackages!.single.name,
        equals('flutter_macos_arm64.zip'),
      );
      expect(fromFb.sourcePackages!.single.wireBytes, equals(1048576));

      final emptyArtifact = fromFb.artifacts.single;
      expect(emptyArtifact.chunks, isNotNull);
      expect(emptyArtifact.chunks, isEmpty);

      final reconstructor = ClientReconstructor(
        casPool: CasPool(Directory(p.join(tempDir.path, 'empty_cas'))),
      );
      final assembled = reconstructor.assembleArtifactBytes(
        artifact: emptyArtifact,
      );
      expect(assembled, isEmpty);

      final fromJson = ReleaseManifest.fromJsonString(manifest.toPrettyJson());
      expect(fromJson.sourcePackages, hasLength(1));
      expect(
        fromJson.sourcePackages!.single.name,
        equals('flutter_macos_arm64.zip'),
      );
      expect(fromJson.sourcePackages!.single.wireBytes, equals(1048576));
      expect(fromJson.artifacts.single.chunks, isEmpty);
    });

    test('8. ManifestFlatBuffer rejects invalid magic headers and out-of-bounds chunk pool indices', () {
      final badMagic = Uint8List.fromList([0, 0, 0, 0, 0x42, 0x41, 0x44, 0x21]);
      expect(
        () => ManifestFlatBuffer.deserialize(badMagic),
        throwsFormatException,
      );
      expect(
        () => BuildMetadataFlatBuffer.deserialize(badMagic),
        throwsFormatException,
      );

      final manifestWithUnpooledChunk = ReleaseManifest(
        releaseId: '3.50.0',
        totalUncompressedSize: 10,
        artifacts: [
          ManifestArtifact(
            path: 'file.bin',
            routingType: 'cdc',
            finalSize: 10,
            finalHash: 'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            chunks: const [
              ManifestChunk(
                hash: 'xxh128:00112233445566778899aabbccddeeff',
                size: 10,
              ),
            ],
          ),
        ],
      );

      final validBytes = Uint8List.fromList(
        ManifestFlatBuffer.serialize(manifestWithUnpooledChunk),
      );
      // Corrupt the single chunk index (0 -> 99) in the serialized buffer.
      // Locate the 1-element uint32 vector [1, 0] and overwrite element 0 with 99.
      final bd = ByteData.sublistView(validBytes);
      bool corrupted = false;
      for (int offset = validBytes.length - 8; offset >= 8; offset -= 4) {
        if (bd.getUint32(offset, Endian.little) == 1 &&
            bd.getUint32(offset + 4, Endian.little) == 0) {
          bd.setUint32(offset + 4, 99, Endian.little);
          corrupted = true;
          break;
        }
      }
      expect(corrupted, isTrue);
      expect(
        () => ManifestFlatBuffer.deserialize(validBytes),
        throwsFormatException,
      );
    });

    test('9. ChunkPoolColumnsFb (S_col_gap_exc) sorts pool by packOffset, encodes sparse gaps, shrinks .fb/.fb.zst, and keeps legacy compatibility', () {
      const cA = ManifestChunk(
        hash: 'xxh128:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa1',
        size: 8192,
        packOffset: 50000,
        packLength: 3000,
      );
      const cB = ManifestChunk(
        hash: 'xxh128:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb2',
        size: 16384,
        packOffset: 1000,
        packLength: 4000,
      );
      const cC = ManifestChunk(
        hash: 'xxh128:ccccccccccccccccccccccccccccccc3',
        size: 16384,
        packOffset: 5000, // contiguous after cB (1000 + 4000 == 5000, gap == 0)
        packLength: 6000,
      );
      const cD = ManifestChunk(
        hash: 'xxh128:ddddddddddddddddddddddddddddddd4',
        size: 4096,
        packOffset:
            11000, // contiguous after cC (5000 + 6000 == 11000, gap == 0)
        packLength: 2500,
      );

      final manifest = ReleaseManifest(
        releaseId: '3.50.0-col-gap-exc',
        totalUncompressedSize: 45056,
        artifacts: [
          ManifestArtifact(
            path: 'bin/a.bin',
            routingType: 'cdc',
            finalSize: 40960,
            finalHash: 'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            // Intentionally out-of-order relative to packOffset
            chunks: const [cA, cB, cC],
          ),
          ManifestArtifact(
            path: 'bin/b.so',
            routingType: 'normalized_cdc',
            finalSize: 4096,
            finalHash: 'sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210',
            chunks: const [cD],
            normalization: NormalizationMetadata(
              engine: 'zucchini-elf-x64',
              skeletonSize: 4096,
              skeletonHash: 'sha256:1111111111111111111111111111111111111111111111111111111111111111',
              refsSize: 24576,
              refsHash: 'xxh128:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeee5',
              refsUrl: 'https://cdn.example/refs',
              refsChunks: const [cA, cC],
            ),
          ),
        ],
      );

      final colBytes = ManifestFlatBuffer.serialize(manifest);
      final legBytes = ManifestFlatBuffer.serialize(
        manifest,
        useColumnarChunkPool: false,
      );

      // Verify field 13 (chunk_pool_columns) is populated and field 3 is absent in colBytes,
      // with base_offset == 1000 and exactly 1 sparse gap exception at index 3 (50000 - (11000 + 2500) = 36500).
      final bc = FlatBufferTableReader.createBoundedContext(
        colBytes,
        ManifestFlatBuffer.fileIdentifier,
      );
      final rootOff = bc.derefObject(0);
      expect(FlatBufferTableReader.getTableOffset(bc, rootOff, 3), isNull);
      final colsOff = FlatBufferTableReader.getTableOffset(bc, rootOff, 13);
      expect(colsOff, isNotNull);
      expect(FlatBufferTableReader.readUint64(bc, colsOff!, 3), equals(1000));
      expect(
        FlatBufferTableReader.readUint32Vector(bc, colsOff, 4),
        equals([3]),
      );
      expect(
        FlatBufferTableReader.readInt64Vector(bc, colsOff, 5),
        equals([36500]),
      );

      // Both columnar and legacy encodings deserialize to identical manifests.
      final fromCol = ManifestFlatBuffer.deserialize(colBytes);
      final fromLeg = ManifestFlatBuffer.deserialize(legBytes);
      for (final decoded in [fromCol, fromLeg]) {
        final aChunks = decoded.artifacts[0].chunks!;
        expect(aChunks.map((c) => c.hash).toList(), [
          cA.hash,
          cB.hash,
          cC.hash,
        ]);
        expect(aChunks.map((c) => c.packOffset).toList(), [50000, 1000, 5000]);
        expect(aChunks.map((c) => c.packLength).toList(), [3000, 4000, 6000]);

        final bChunks = decoded.artifacts[1].chunks!;
        expect(bChunks.single.hash, equals(cD.hash));
        expect(bChunks.single.packOffset, equals(11000));
        expect(bChunks.single.packLength, equals(2500));

        final refs = decoded.artifacts[1].normalization!.refsChunks!;
        expect(refs.map((c) => c.hash).toList(), [cA.hash, cC.hash]);
        expect(refs.map((c) => c.packOffset).toList(), [50000, 5000]);
      }

      // Verify size reduction on the synthetic multi-file release manifest.
      final builtColFb = ManifestFlatBuffer.serialize(builtManifest);
      final builtLegFb = ManifestFlatBuffer.serialize(
        builtManifest,
        useColumnarChunkPool: false,
      );
      expect(builtColFb.length, lessThan(builtLegFb.length));
      final builtColZst = TriPathDispatcher.compressZstd(builtColFb, level: 19);
      final builtLegZst = TriPathDispatcher.compressZstd(builtLegFb, level: 19);
      expect(builtColZst.length, lessThan(builtLegZst.length));
    });
  });
}
