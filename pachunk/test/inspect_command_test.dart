// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/client/component_state.dart';
import 'package:pachunk/common/artifact_inspector.dart';
import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/sharded_manifest_codec.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/cli/inspect_command.dart';
import 'package:pachunk/src/cli/pack_cli_runner.dart' show BuildCommand;
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';

List<String> _tokenizeCommand(String cmd) {
  final lines = cmd
      .split('\n')
      .where((l) => !l.trimLeft().startsWith('#'))
      .join('\n')
      .replaceAll('\\\n', ' ')
      .replaceAll('\n', ' ')
      .trim()
      .split(RegExp(r'\s+'));
  final tokens = <String>[];
  var start = false;
  for (final t in lines) {
    if (t == 'build') {
      start = true;
      continue;
    }
    if (start && t != '<sdk_dir>') {
      tokens.add(t);
    }
  }
  return tokens;
}

void main() {
  group('Track 2: Provenance info_block Keys & Profile Reverse Mapping', () {
    test(
      'BuildInfoBlock constants and createDefault populate provenance keys',
      () {
        final fixedTime = DateTime.utc(2026, 3, 30, 12, 0, 0);
        withClock(Clock.fixed(fixedTime), () {
          final info = BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.c8k,
            cdcProfile: 'c8k',
            compressionPreset: 'fast',
            projectProfile: 'flutter',
            gitRevision: 'abcdef1234567890',
            createdAtUtc: clock.now(),
          );

          expect(info[BuildInfoBlock.kBuildCdcProfile], equals('c8k'));
          expect(info[BuildInfoBlock.kBuildCompressionPreset], equals('fast'));
          expect(info[BuildInfoBlock.kBuildProjectProfile], equals('flutter'));
          expect(
            info[BuildInfoBlock.kBuildGitRevision],
            equals('abcdef1234567890'),
          );
          expect(
            info[BuildInfoBlock.kBuildCreatedAtUtc],
            equals('2026-03-30T12:00:00.000Z'),
          );

          final defaultInfo = BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.c8k,
          );
          expect(
            defaultInfo.containsKey(BuildInfoBlock.kBuildCreatedAtUtc),
            isFalse,
          );
        });
      },
    );

    test('FastCdcConfig.profileName reverse-maps known presets and custom', () {
      expect(FastCdcConfig.t0.profileName, equals('t0'));
      expect(FastCdcConfig.c8k.profileName, equals('c8k'));
      expect(FastCdcConfig.c16k.profileName, equals('c16k'));

      final custom = FastCdcConfig(minSize: 1024, avgSize: 4096, maxSize: 8192);
      expect(custom.profileName, equals('custom'));
    });

    test('BuildInfoBlock.inferCompressionPreset matches zstd level tiers', () {
      expect(BuildInfoBlock.inferCompressionPreset(3), equals('fast'));
      expect(BuildInfoBlock.inferCompressionPreset(7), equals('fast'));
      expect(BuildInfoBlock.inferCompressionPreset(9), equals('fast'));
      expect(BuildInfoBlock.inferCompressionPreset(10), equals('balanced'));
      expect(BuildInfoBlock.inferCompressionPreset(16), equals('balanced'));
      expect(BuildInfoBlock.inferCompressionPreset(18), equals('balanced'));
      expect(BuildInfoBlock.inferCompressionPreset(19), equals('ultra'));
      expect(BuildInfoBlock.inferCompressionPreset(22), equals('ultra'));
    });

    test(
      'Provenance keys survive ManifestFlatBuffer serialization round-trip',
      () {
        final info = <String, String>{
          BuildInfoBlock.kBuildCdcProfile: 'c8k',
          BuildInfoBlock.kBuildCompressionPreset: 'ultra',
          BuildInfoBlock.kBuildProjectProfile: 'pachunk',
          BuildInfoBlock.kBuildGitRevision: '1234567890abcdef',
          BuildInfoBlock.kBuildCreatedAtUtc: '2026-03-30T15:30:00.000Z',
        };

        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.47.7',
          totalUncompressedSize: 1024,
          artifacts: const <ManifestArtifact>[],
          infoBlock: info,
        );

        final fbBytes = ManifestFlatBuffer.serialize(manifest);
        final deserialized = ManifestFlatBuffer.deserialize(fbBytes);

        expect(
          deserialized.infoBlock[BuildInfoBlock.kBuildCdcProfile],
          equals('c8k'),
        );
        expect(
          deserialized.infoBlock[BuildInfoBlock.kBuildCompressionPreset],
          equals('ultra'),
        );
        expect(
          deserialized.infoBlock[BuildInfoBlock.kBuildProjectProfile],
          equals('pachunk'),
        );
        expect(
          deserialized.infoBlock[BuildInfoBlock.kBuildGitRevision],
          equals('1234567890abcdef'),
        );
        expect(
          deserialized.infoBlock[BuildInfoBlock.kBuildCreatedAtUtc],
          equals('2026-03-30T15:30:00.000Z'),
        );
      },
    );
  });

  group('Track 2: Mode 1 Developer Diagnostics (ArtifactDiagnosticReport)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('inspect_diagnostic_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('Standalone .fb.zst manifest inspection without .pack on disk', () {
      final chunkData1 = Uint8List.fromList(List.generate(128, (i) => i));
      final chunkData2 = Uint8List.fromList(List.generate(128, (i) => 255 - i));
      final h1 = xxh3_128(chunkData1).toHex();
      final h2 = xxh3_128(chunkData2).toHex();

      final chunks = [
        ManifestChunk(hash: h1, size: 128, packOffset: 0, packLength: 40),
        ManifestChunk(hash: h2, size: 128, packOffset: 40, packLength: 40),
      ];

      final artifact = ManifestArtifact(
        path: 'bin/cache/engine.bin',
        routingType: 'cdc',
        finalSize: 256,
        finalHash: 'hash-engine-1',
        chunks: chunks,
      );

      final info = BuildInfoBlock.createDefault(
        fastCdcConfig: FastCdcConfig.c8k,
        cdcProfile: 'c8k',
        compressionPreset: 'ultra',
        projectProfile: 'flutter',
        gitRevision: 'rev-abc-123',
      );

      final manifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.7',
        engineRevision: 'engine-sha-1',
        totalUncompressedSize: 256,
        artifacts: [artifact],
        infoBlock: info,
      );

      final fbBytes = ManifestFlatBuffer.serialize(manifest);
      final zstBytes = TriPathDispatcher.compressZstd(fbBytes, level: 19);
      final manifestFile = File(p.join(tempDir.path, 'manifest.fb.zst'))
        ..writeAsBytesSync(zstBytes);

      final report = ArtifactInspector.inspectDiagnostic(manifestFile);

      expect(report.targetKind, equals('manifest'));
      expect(report.releaseVersion, equals('3.47.7'));
      expect(report.targetEngineSha, equals('engine-sha-1'));
      expect(report.chunking.profileName, equals('c8k'));
      expect(report.compression.compressionPreset, equals('ultra'));
      expect(report.compression.contiguityRatio, equals(1.0));
      expect(report.compression.gapExceptions, equals(0));
      expect(report.routing.rows, isNotEmpty);
      expect(report.routing.totalUniqueChunks, greaterThan(0));
      expect(report.compression.totalChunks, greaterThan(0));
      expect(report.routing.totalPackWireBytes, greaterThan(0));
      expect(
        report.reproduction.pachunkPackCommand,
        contains('--cdc-profile c8k'),
      );
      expect(
        report.reproduction.pachunkPackCommand,
        contains('--compression ultra'),
      );

      final formatted = ArtifactInspector.formatDiagnosticReport(report);
      expect(formatted, contains('CHUNKING & NORMALIZATION PARAMETERS'));
      expect(formatted, contains('COMPRESSION & CONTAINER PARAMETERS'));
      expect(formatted, contains('STREAM & ROUTING BREAKDOWN'));
      expect(formatted, contains('SYNTHESIZED REPRODUCTION COMMAND'));
    });

    test('Track 3: Mode 1 inspect sharded .fb.zst manifest reports FPM2 Sharded Multi-Frame format', () {
      final manifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.9',
        engineRevision: 'engine-sha-9',
        totalUncompressedSize: 512,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/dart-sdk/bin/dart',
            routingType: 'cdc',
            finalSize: 512,
            finalHash: 'hash1',
            chunks: [
              ManifestChunk(hash: 'xxh128:${'1'.padLeft(32, '0')}', size: 512),
            ],
          ),
        ],
      );

      final encoded = ShardedManifestCodec.encode(manifest);
      final manifestFile = File(p.join(tempDir.path, 'sharded_manifest.fb.zst'))
        ..writeAsBytesSync(encoded);

      final report = ArtifactInspector.inspectDiagnostic(manifestFile);
      expect(report.targetKind, equals('manifest'));
      expect(report.releaseVersion, equals('3.47.9'));
      expect(
        report.compression.manifestEncoding,
        contains('FPM2 Sharded Multi-Frame .fb.zst'),
      );
    });

    test('Direct .pack inspection without manifest on disk', () {
      final chunk1 = Uint8List.fromList(List.generate(64, (i) => i));
      final chunk2 = Uint8List.fromList(
        List.generate(64, (i) => (i * 2) & 0xFF),
      );
      final h1 = xxh3_128(chunk1);
      final h2 = xxh3_128(chunk2);

      final packWriter = PackfileWriter(
        version: 1,
        infoBlock: {
          BuildInfoBlock.kBuildCdcProfile: 'c16k',
          BuildInfoBlock.kBuildCompressionPreset: 'fast',
          BuildInfoBlock.kBuildProjectProfile: 'pachunk',
        },
      );
      packWriter.addChunk(h1.toBytes(), chunk1);
      packWriter.addChunk(h2.toBytes(), chunk2);

      final packBytes = packWriter.toBytes();
      final packFile = File(p.join(tempDir.path, 'release.pack'))
        ..writeAsBytesSync(packBytes);

      final report = ArtifactInspector.inspectDiagnostic(packFile);

      expect(report.targetKind, equals('packfile'));
      expect(report.packFileBytes, equals(packBytes.length));
      expect(report.routing.totalUniqueChunks, equals(2));
      expect(report.routing.rows, isNotEmpty);
      expect(report.chunking.profileName, equals('c16k'));
      expect(report.compression.compressionPreset, equals('fast'));
    });

    test('Custom CDC chunking parameters synthesize explicit CLI flags and parse cleanly', () {
      final customConfig = FastCdcConfig(
        minSize: 1024,
        avgSize: 4096,
        maxSize: 16384,
      );

      final rep = ArtifactInspector.synthesizeReproduction(
        version: 'custom-1.0',
        channel: 'beta',
        projectProfile: 'flutter',
        cdcConfig: customConfig,
        cdcProfileName: 'custom',
        compressionPreset: 'default',
      );

      expect(rep.pachunkPackCommand, contains('--cdc-min 1024'));
      expect(rep.pachunkPackCommand, contains('--cdc-avg 4096'));
      expect(rep.pachunkPackCommand, contains('--cdc-max 16384'));
      expect(rep.pachunkPackCommand, contains('--cdc-mask-s 0x7fff'));
      expect(rep.pachunkPackCommand, contains('--cdc-mask-l 0x0fff'));
      expect(rep.pachunkPackCommand, contains('--cdc-shift 16'));
      expect(rep.pachunkPackCommand, isNot(contains('--cdc-seed')));
      expect(rep.pachunkPackCommand, isNot(contains('--pdb-page-size')));

      final tokens = _tokenizeCommand(rep.pachunkPackCommand);
      final parsed = BuildCommand().argParser.parse(tokens);
      expect(parsed['cdc-min'], equals('1024'));
      expect(parsed['cdc-avg'], equals('4096'));
      expect(parsed['cdc-max'], equals('16384'));
      expect(parsed['cdc-mask-s'], equals('0x7fff'));
      expect(parsed['cdc-mask-l'], equals('0x0fff'));
      expect(parsed['cdc-shift'], equals('16'));
      expect(parsed['compression'], equals('balanced'));
      expect(parsed.wasParsed('compression'), isTrue);
    });

    test(
      'Synthesized reproduction for named preset parses with BuildCommand',
      () {
        final rep = ArtifactInspector.synthesizeReproduction(
          version: '3.47.7',
          channel: 'stable',
          projectProfile: 'flutter',
          cdcConfig: FastCdcConfig.t0,
          cdcProfileName: 't0',
          compressionPreset: 'ultra',
        );

        expect(rep.pachunkPackCommand, contains('--cdc-profile t0'));
        expect(rep.pachunkPackCommand, contains('--compression ultra'));

        final tokens = _tokenizeCommand(rep.pachunkPackCommand);
        final parsed = BuildCommand().argParser.parse(tokens);
        expect(parsed['version'], equals('3.47.7'));
        expect(parsed['channel'], equals('stable'));
        expect(parsed['profile'], equals('flutter'));
        expect(parsed['cdc-profile'], equals('t0'));
        expect(parsed['compression'], equals('ultra'));
        expect(parsed.wasParsed('compression'), isTrue);
      },
    );

    test('Synthesized reproduction adds comment note on custom gear seed or pdb page size', () {
      final customWithSeed = FastCdcConfig(
        minSize: 1024,
        avgSize: 4096,
        maxSize: 16384,
        gearSeed: 0x12345678,
      );
      final repWithSeed = ArtifactInspector.synthesizeReproduction(
        version: 'custom-1.0',
        channel: 'beta',
        projectProfile: 'flutter',
        cdcConfig: customWithSeed,
        cdcProfileName: 'custom',
        compressionPreset: 'fast',
      );
      expect(
        repWithSeed.pachunkPackCommand,
        contains('# Note: custom gear_seed='),
      );
      final tokensWithSeed = _tokenizeCommand(repWithSeed.pachunkPackCommand);
      final parsedWithSeed = BuildCommand().argParser.parse(tokensWithSeed);
      expect(parsedWithSeed['compression'], equals('fast'));
    });

    test(
      'Contiguity ratio and gap exceptions with non-zero pack lengths and gaps',
      () {
        final chunks = [
          const ManifestChunk(
            hash: 'h1',
            size: 100,
            packOffset: 0,
            packLength: 100,
          ),
          const ManifestChunk(
            hash: 'h2',
            size: 200,
            packOffset: 100,
            packLength: 200,
          ),
          const ManifestChunk(
            hash: 'h3',
            size: 100,
            packOffset: 400,
            packLength: 100,
          ),
        ];

        final artifact = ManifestArtifact(
          path: 'bin/cache/file.bin',
          routingType: 'cdc',
          finalSize: 400,
          finalHash: 'final-hash',
          chunks: chunks,
        );

        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.47.7',
          totalUncompressedSize: 400,
          artifacts: [artifact],
          infoBlock: BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.c8k,
          ),
        );

        final contiguity = ArtifactInspector.computeContiguity(
          manifest: manifest,
        );
        expect(contiguity.totalChunks, equals(3));
        expect(contiguity.contiguousChunks, equals(2));
        expect(contiguity.gapExceptions, equals(1));
        expect(contiguity.ratio, closeTo(2 / 3, 0.001));
      },
    );

    test(
      'Stream routing breakdown with all 5 rows and global chunk deduplication',
      () {
        const c1 = ManifestChunk(
          hash: 'c1',
          size: 1000,
          packOffset: 0,
          packLength: 300,
        );
        const c2 = ManifestChunk(
          hash: 'c2',
          size: 1000,
          packOffset: 300,
          packLength: 300,
        );
        const c3 = ManifestChunk(
          hash: 'c3',
          size: 1000,
          packOffset: 600,
          packLength: 300,
        );
        const c4 = ManifestChunk(
          hash: 'c4',
          size: 1000,
          packOffset: 900,
          packLength: 300,
        );

        final archiveArt = ManifestArtifact(
          path: 'bin/cache/archive.zip',
          routingType: RoutingType.archive.value,
          finalSize: 2000,
          finalHash: 'h-arch',
          chunks: const [c1, c2],
        );

        final normArt = ManifestArtifact(
          path: 'bin/cache/flutter_tools.snapshot',
          routingType: RoutingType.normalizedCdc.value,
          finalSize: 1000,
          finalHash: 'h-norm',
          normalization: NormalizationMetadata(
            engine: 'zucchini',
            skeletonSize: 500,
            skeletonHash: 'sk-1',
            refsSize: 500,
            refsHash: 'rf-1',
            refsUrl: '',
            refsChunks: const [c3],
          ),
        );

        final inlineRefsbArt = ManifestArtifact(
          path: 'bin/cache/inline.bin',
          routingType: RoutingType.normalizedCdc.value,
          finalSize: 500,
          finalHash: 'h-inline',
          normalization: NormalizationMetadata(
            engine: 'zucchini',
            skeletonSize: 250,
            skeletonHash: 'sk-2',
            refsSize: 250,
            refsHash: 'refsb-1',
            refsUrl: '',
            refsPackOffset: 1200,
            refsPackLength: 200,
          ),
        );

        final blobArt = ManifestArtifact(
          path: 'bin/cache/data.blob',
          routingType: RoutingType.blob.value,
          finalSize: 1000,
          finalHash: 'h-blob',
          blob: const BlobMetadata(
            compressedSize: 400,
            compressionAlgorithm: 'zstd',
            blobHash: 'bh-1',
            blobUrl: '',
            blobPackOffset: 1400,
            blobPackLength: 400,
          ),
        );

        // cdcArt shares c1 with archiveArt, plus net-new chunk c4
        final cdcArt = ManifestArtifact(
          path: 'bin/cache/engine.bin',
          routingType: RoutingType.cdc.value,
          finalSize: 2000,
          finalHash: 'h-cdc',
          chunks: const [c1, c4],
        );

        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.47.7',
          totalUncompressedSize: 6500,
          artifacts: [archiveArt, normArt, inlineRefsbArt, blobArt, cdcArt],
          infoBlock: BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.c8k,
          ),
        );

        final routing = ArtifactInspector.computeRoutingBreakdown(
          manifest,
          FastCdcConfig.c8k,
        );
        expect(routing.rows.length, equals(5));

        final uniqueChunksSum = routing.rows.fold<int>(
          0,
          (sum, r) => sum + r.uniqueChunks,
        );
        expect(uniqueChunksSum, equals(routing.totalUniqueChunks));

        final packWireSum = routing.rows.fold<int>(
          0,
          (sum, r) => sum + r.packWireBytes,
        );
        expect(packWireSum, equals(routing.totalPackWireBytes));

        final shareSum = routing.rows.fold<double>(
          0.0,
          (sum, r) => sum + r.sharePercent,
        );
        expect(shareSum, closeTo(100.0, 0.01));
      },
    );
  });

  group('Track 2: Mode 2 Client Cost Estimator (ClientCostEstimateReport)', () {
    test('Client upgrade with local chunk reuse and what-if deltas', () {
      final sharedChunk = ManifestChunk(
        hash: 'shared-chunk-hash-1',
        size: 5000,
        packOffset: 0,
        packLength: 40,
      );
      final targetOnlyChunk = ManifestChunk(
        hash: 'target-only-chunk-hash-2',
        size: 3000,
        packOffset: 2000,
        packLength: 40,
      );

      final baseArtifact = ManifestArtifact(
        path: 'bin/cache/engine.bin',
        routingType: 'cdc',
        finalSize: 5000,
        finalHash: 'base-art-hash',
        chunks: [sharedChunk],
      );

      final targetArtifact1 = ManifestArtifact(
        path: 'bin/cache/engine.bin',
        routingType: 'cdc',
        finalSize: 8000,
        finalHash: 'target-art-hash',
        chunks: [sharedChunk, targetOnlyChunk],
      );

      final symbolArtifact = ManifestArtifact(
        path: 'bin/cache/symbols.pdb',
        routingType: 'cdc',
        finalSize: 10000,
        finalHash: 'pdb-art-hash',
        isDebugSymbol: true,
        chunks: const [
          ManifestChunk(
            hash: 'pdb-chunk-hash-3',
            size: 10000,
            packOffset: 3200,
            packLength: 4000,
          ),
        ],
      );

      final baseManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.6',
        engineRevision: 'engine-base-sha',
        totalUncompressedSize: 5000,
        artifacts: [baseArtifact],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
          cdcProfile: 'c8k',
          compressionPreset: 'ultra',
        ),
      );

      final targetManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.7',
        engineRevision: 'engine-target-sha',
        totalUncompressedSize: 18000,
        artifacts: [targetArtifact1, symbolArtifact],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
          cdcProfile: 'c8k',
          compressionPreset: 'ultra',
        ),
      );

      final report = ArtifactInspector.estimateClientCost(
        targetManifest: targetManifest,
        fromManifest: baseManifest,
        manifestWireBytes: 500,
      );

      expect(report.transitionType, equals('UPGRADE'));
      expect(report.targetRelease, equals('3.47.7'));
      expect(report.fromRelease, equals('3.47.6'));
      expect(report.hasCdcConfigMismatch, isFalse);
      expect(report.cdcMismatchWarning, isNull);

      // Local reuse
      expect(report.localReuse.reusedChunks, equals(1));
      expect(report.localReuse.reusedLogicalBytes, equals(5000));

      // Network download (default filter excludes symbols.pdb)
      expect(report.networkDownload.totalMissingChunks, equals(1));
      expect(report.networkDownload.totalWireBytes, greaterThan(0));

      // What-if deltas
      expect(report.whatIfDeltas, isNotEmpty);

      final formatted = ArtifactInspector.formatClientCostReport(report);
      expect(
        formatted,
        contains('PACHUNK CLIENT UPGRADE / DOWNGRADE COST ESTIMATE'),
      );
      expect(formatted, contains('1. LOCAL REUSE & WORKLOAD SUMMARY'));
      expect(formatted, contains('2. ESTIMATED NETWORK DOWNLOAD BREAKDOWN'));
      expect(formatted, contains('WHAT-IF DELTAS'));
    });

    test('Cold install cost estimator from zero local chunks', () {
      final chunk = const ManifestChunk(
        hash: 'chunk-1',
        size: 4096,
        packOffset: 0,
        packLength: 40,
      );
      final targetManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.7',
        engineRevision: 'engine-target-sha',
        totalUncompressedSize: 4096,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/engine.bin',
            routingType: 'cdc',
            finalSize: 4096,
            finalHash: 'art-1',
            chunks: [chunk],
          ),
        ],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
        ),
      );

      final report = ArtifactInspector.estimateClientCost(
        targetManifest: targetManifest,
        fromManifest: null,
      );

      expect(report.transitionType, equals('COLD_INSTALL'));
      expect(report.localReuse.reusedChunks, equals(0));
      expect(report.localReuse.reusedLogicalBytes, equals(0));
      expect(report.localReuse.chunkHitRate, equals(0.0));
      expect(report.networkDownload.totalMissingChunks, equals(1));
    });

    test(
      'Cross-config CDC warning emitted when base and target profiles mismatch',
      () {
        final targetManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.47.7',
          engineRevision: 'target-sha',
          totalUncompressedSize: 1000,
          artifacts: const <ManifestArtifact>[],
          infoBlock: BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.t0,
            cdcProfile: 't0',
          ),
        );

        final fromManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.47.6',
          engineRevision: 'from-sha',
          totalUncompressedSize: 1000,
          artifacts: const <ManifestArtifact>[],
          infoBlock: BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.c8k,
            cdcProfile: 'c8k',
          ),
        );

        final report = ArtifactInspector.estimateClientCost(
          targetManifest: targetManifest,
          fromManifest: fromManifest,
        );

        expect(report.hasCdcConfigMismatch, isTrue);
        expect(report.cdcMismatchWarning, isNotNull);
        expect(report.cdcMismatchWarning, contains('c8k'));
        expect(report.cdcMismatchWarning, contains('t0'));

        final formatted = ArtifactInspector.formatClientCostReport(report);
        expect(formatted, contains('⚠️'));
        expect(formatted, contains('c8k'));
        expect(formatted, contains('t0'));
      },
    );

    test(
      'Component filtering restricts cost estimation to specified components',
      () {
        final androidArtifact = ManifestArtifact(
          path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
          routingType: 'cdc',
          finalSize: 5000,
          finalHash: 'android-hash',
          component: 'android',
          targetAbi: 'arm64',
          isRequired: false,
          chunks: const [
            ManifestChunk(
              hash: 'android-chunk',
              size: 5000,
              packOffset: 0,
              packLength: 40,
            ),
          ],
        );

        final webArtifact = ManifestArtifact(
          path: 'bin/cache/flutter_web_sdk/kernel/flutter_ddc.dill',
          routingType: 'cdc',
          finalSize: 8000,
          finalHash: 'web-hash',
          component: 'web',
          isRequired: false,
          chunks: const [
            ManifestChunk(
              hash: 'web-chunk',
              size: 8000,
              packOffset: 2000,
              packLength: 40,
            ),
          ],
        );

        final targetManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.47.7',
          engineRevision: 'target-sha',
          totalUncompressedSize: 13000,
          artifacts: [androidArtifact, webArtifact],
          infoBlock: BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.c8k,
          ),
        );

        final androidOnlyFilter = ComponentFilter(
          components: const {'universal', 'android'},
          targetAbis: const {'arm64'},
        );

        final report = ArtifactInspector.estimateClientCost(
          targetManifest: targetManifest,
          fromManifest: null,
          filter: androidOnlyFilter,
        );

        expect(report.activeTargetFiles, equals(1));
        expect(report.activeTargetLogicalBytes, equals(5000));
        expect(report.networkDownload.totalMissingChunks, equals(1));
      },
    );

    test(
      'Downlevel downgrade detected when donor version > target version',
      () {
        final baseManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.48.0',
          totalUncompressedSize: 1000,
          artifacts: const [],
          infoBlock: BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.c8k,
          ),
        );
        final targetManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.47.7',
          totalUncompressedSize: 1000,
          artifacts: const [],
          infoBlock: BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.c8k,
          ),
        );

        final report = ArtifactInspector.estimateClientCost(
          targetManifest: targetManifest,
          fromManifest: baseManifest,
        );
        expect(report.transitionType, equals('DOWNGRADE'));
      },
    );

    test('Mode 2 wire accounting: non-debug blobs, inline refsb dedup, and debug symbol chunk reuse', () {
      const sharedDebugChunk = ManifestChunk(
        hash: 'dbg-shared',
        size: 4000,
        packOffset: 0,
        packLength: 1200,
      );
      const newDebugChunk = ManifestChunk(
        hash: 'dbg-new',
        size: 6000,
        packOffset: 1200,
        packLength: 1800,
      );

      final baseManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.6',
        totalUncompressedSize: 4000,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/old_symbols.pdb',
            routingType: 'cdc',
            finalSize: 4000,
            finalHash: 'old-pdb',
            isDebugSymbol: true,
            chunks: const [sharedDebugChunk],
          ),
        ],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
        ),
      );

      // Target has:
      // 1. Two artifacts sharing the exact same inline refsb (refsPackLength: 500)
      // 2. A non-debug raw blob (blobPackLength: 800)
      // 3. A debug symbol artifact with sharedDebugChunk + newDebugChunk
      final targetManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.7',
        totalUncompressedSize: 20000,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/file_a.dll',
            routingType: RoutingType.normalizedCdc.value,
            finalSize: 2000,
            finalHash: 'hash-a',
            normalization: NormalizationMetadata(
              engine: 'zucchini',
              skeletonSize: 1000,
              skeletonHash: 'sk-a',
              refsSize: 1000,
              refsHash: 'refsb-common',
              refsUrl: '',
              refsPackOffset: 3000,
              refsPackLength: 500,
            ),
          ),
          ManifestArtifact(
            path: 'bin/cache/file_b.dll',
            routingType: RoutingType.normalizedCdc.value,
            finalSize: 2000,
            finalHash: 'hash-b',
            normalization: NormalizationMetadata(
              engine: 'zucchini',
              skeletonSize: 1000,
              skeletonHash: 'sk-b',
              refsSize: 1000,
              refsHash: 'refsb-common',
              refsUrl: '',
              refsPackOffset: 3000,
              refsPackLength: 500,
            ),
          ),
          ManifestArtifact(
            path: 'bin/cache/raw.blob',
            routingType: 'blob',
            finalSize: 3000,
            finalHash: 'hash-blob',
            blob: const BlobMetadata(
              compressedSize: 800,
              compressionAlgorithm: 'zstd',
              blobHash: 'bh-raw',
              blobUrl: '',
              blobPackOffset: 3500,
              blobPackLength: 800,
            ),
          ),
          ManifestArtifact(
            path: 'bin/cache/flutter_windows.dll.pdb',
            routingType: 'cdc',
            finalSize: 10000,
            finalHash: 'new-pdb',
            isDebugSymbol: true,
            chunks: const [sharedDebugChunk, newDebugChunk],
          ),
        ],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
        ),
      );

      final filter = ComponentFilter.all().copyWith(includeWindowsPdbs: true);
      final report = ArtifactInspector.estimateClientCost(
        targetManifest: targetManifest,
        fromManifest: baseManifest,
        filter: filter,
      );

      // Reused debug chunk: 1 chunk, 4000 logical bytes
      expect(report.localReuse.reusedChunks, equals(1));
      expect(report.localReuse.reusedLogicalBytes, equals(4000));

      // Network download:
      // - 1 inline refsb (500 wire bytes)
      // - 1 non-debug blob (800 wire bytes)
      // - 1 net-new debug chunk (1800 wire bytes)
      // Total missing items = 3, total wire bytes = 500 + 800 + 1800 = 3100
      expect(report.networkDownload.totalMissingChunks, equals(3));
      expect(report.networkDownload.totalWireBytes, equals(3100));

      final formatted = ArtifactInspector.formatClientCostReport(report);
      expect(formatted, contains('COMPONENT BREAKDOWN'));
      expect(formatted, contains('WHAT-IF DELTAS'));
    });

    test('Track 3: Mode 2 client cost estimation with sharded manifest wire accounting', () {
      final manifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.9',
        engineRevision: 'engine-sha-9',
        totalUncompressedSize: 512,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/dart-sdk/bin/dart',
            routingType: 'cdc',
            finalSize: 512,
            finalHash: 'hash1',
            chunks: [
              ManifestChunk(hash: 'xxh128:${'1'.padLeft(32, '0')}', size: 512),
            ],
          ),
        ],
      );

      final report = ArtifactInspector.estimateClientCost(
        targetManifest: manifest,
        filter: ComponentFilter.all(),
        manifestWireBytes: 5200,
        manifestShardCount: 3,
      );

      final manifestItem = report.networkDownload.items.firstWhere(
        (it) => it.category == 'Manifest Shards',
      );
      expect(manifestItem.count, equals(3));
      expect(manifestItem.wireBytes, equals(5200));
      expect(manifestItem.unit, equals('shards'));

      final formatted = ArtifactInspector.formatClientCostReport(report);
      expect(formatted, contains('Manifest Shards'));
      expect(formatted, contains('3 shards'));
    });

    test('Default null filter on multi-host staged dart-sdk keeps only current host', () {
      final targetManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.7',
        totalUncompressedSize: 300,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/artifacts/dart-sdk/linux-x64/dart-sdk/bin/dart',
            routingType: 'cdc',
            finalSize: 100,
            finalHash: 'dart-linux',
            chunks: [
              ManifestChunk(
                hash: 'c-l',
                size: 100,
                packOffset: 0,
                packLength: 50,
              ),
            ],
          ),
          ManifestArtifact(
            path: 'bin/cache/artifacts/dart-sdk/macos-arm64/dart-sdk/bin/dart',
            routingType: 'cdc',
            finalSize: 100,
            finalHash: 'dart-macos',
            chunks: [
              ManifestChunk(
                hash: 'c-m',
                size: 100,
                packOffset: 50,
                packLength: 50,
              ),
            ],
          ),
          ManifestArtifact(
            path: 'bin/cache/artifacts/dart-sdk/windows-x64/dart-sdk/bin/dart',
            routingType: 'cdc',
            finalSize: 100,
            finalHash: 'dart-windows',
            chunks: [
              ManifestChunk(
                hash: 'c-w',
                size: 100,
                packOffset: 100,
                packLength: 50,
              ),
            ],
          ),
        ],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
          projectProfile: 'flutter',
        ),
      );

      final report = ArtifactInspector.estimateClientCost(
        targetManifest: targetManifest,
      );

      expect(report.activeTargetFiles, equals(1));

      // Also verify the path comes back rewritten to bin/cache/dart-sdk/bin/dart
      final normalized = ProjectProfile.flutter.clientHooks
          .normalizeManifestForFilter(
            targetManifest,
            ComponentFilter.all().copyWith(
              hostOs: ComponentFilter.detectHostOs(),
              hostArch: ComponentFilter.detectHostArch(),
              includeDebugSymbols: false,
              includeWindowsPdbs: false,
            ),
          );
      expect(normalized.artifacts.length, equals(1));
      expect(
        normalized.artifacts.first.path,
        equals('bin/cache/dart-sdk/bin/dart'),
      );
    });
  });

  group('Track 2: CLI Integration (InspectCommand)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('inspect_cli_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test(
      'Inspect standalone manifest with --json outputs valid JSON payload',
      () async {
        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.47.7',
          engineRevision: 'engine-1234',
          totalUncompressedSize: 100,
          artifacts: const <ManifestArtifact>[],
          infoBlock: BuildInfoBlock.createDefault(
            fastCdcConfig: FastCdcConfig.c8k,
            cdcProfile: 'c8k',
            compressionPreset: 'ultra',
            projectProfile: 'flutter',
            gitRevision: 'git-rev-test',
          ),
        );

        final manifestPath = p.join(tempDir.path, 'manifest.json');
        ManifestConverter.save(manifest, manifestPath);

        final lines = <String>[];
        final runner = CommandRunner<void>('pachunk', 'Pachunk Test')
          ..addCommand(InspectCommand(lines.add));

        await runner.run(['inspect', manifestPath, '--json']);

        final jsonMap = jsonDecode(lines.join('\n')) as Map<String, dynamic>;
        expect(jsonMap['target_kind'], equals('manifest'));
        expect(jsonMap['release_version'], equals('3.47.7'));
        expect(jsonMap['chunking']['profile_name'], equals('c8k'));
        expect(jsonMap['compression']['compression_preset'], equals('ultra'));
      },
    );

    test('Inspect packfile with companion manifest runs both Mode 1 and Mode 2 with --client', () async {
      final chunkData = Uint8List.fromList(List.generate(64, (i) => i));
      final chunkHash = xxh3_128(chunkData);

      final packWriter = PackfileWriter(
        version: 1,
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
        ),
      );
      packWriter.addChunk(chunkHash.toBytes(), chunkData);
      final packBytes = packWriter.toBytes();

      final packFile = File(p.join(tempDir.path, 'test_release.pack'))
        ..writeAsBytesSync(packBytes);

      final manifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.7',
        engineRevision: 'engine-abc',
        totalUncompressedSize: 64,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/file.bin',
            routingType: 'cdc',
            finalSize: 64,
            finalHash: 'hash1',
            chunks: [
              ManifestChunk(
                hash: chunkHash.toHex(),
                size: 64,
                packOffset: 0,
                packLength: 40,
              ),
            ],
          ),
        ],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
          cdcProfile: 'c8k',
          compressionPreset: 'ultra',
        ),
      );

      final manifestFile = File(p.join(tempDir.path, 'test_release.fb.zst'))
        ..writeAsBytesSync(
          TriPathDispatcher.compressZstd(
            ManifestFlatBuffer.serialize(manifest),
            level: 19,
          ),
        );

      final lines = <String>[];
      final runner = CommandRunner<void>('pachunk', 'Pachunk Test')
        ..addCommand(InspectCommand(lines.add));

      await runner.run([
        'inspect',
        packFile.path,
        '-m',
        manifestFile.path,
        '--client',
        '--json',
      ]);

      final jsonMap = jsonDecode(lines.join('\n')) as Map<String, dynamic>;
      expect(jsonMap.containsKey('diagnostic'), isTrue);
      expect(jsonMap.containsKey('client_cost'), isTrue);
      expect(jsonMap['diagnostic']['target_kind'], equals('packfile'));
      expect(jsonMap['client_cost']['transition_type'], equals('COLD_INSTALL'));

      final diag = ArtifactInspector.inspectDiagnostic(
        packFile,
        companionManifestFile: manifestFile,
      );
      expect(diag.targetKind, equals('packfile'));
      expect(diag.compression.contiguityRatio, equals(1.0));
      expect(diag.routing.totalUniqueChunks, greaterThan(0));
      expect(diag.compression.totalChunks, greaterThan(0));

      final cost = ArtifactInspector.estimateClientCost(
        targetManifest: manifest,
        fromManifest: null,
      );
      expect(cost.transitionType, equals('COLD_INSTALL'));
      expect(cost.networkDownload.totalMissingChunks, equals(1));
    });

    test('Inspect with unresolvable --from throws UsageException', () async {
      final runner = CommandRunner<void>('pachunk', 'Pachunk Test')
        ..addCommand(InspectCommand());
      expect(
        () => runner.run([
          'inspect',
          '3.47.7',
          '--from',
          'non_existent_source_manifest',
        ]),
        throwsA(isA<UsageException>()),
      );
    });

    test('Inspect packfile with missing -m throws UsageException', () async {
      final packFile = File(p.join(tempDir.path, 'dummy.pack'))
        ..writeAsBytesSync([1, 2, 3]);
      final runner = CommandRunner<void>('pachunk', 'Pachunk Test')
        ..addCommand(InspectCommand());
      expect(
        () => runner.run([
          'inspect',
          packFile.path,
          '-m',
          'non_existent_manifest.fb.zst',
        ]),
        throwsA(isA<UsageException>()),
      );
    });

    test('Inspect with --sdk-dir auto-detects .version_manifest.fb.zst and .flutter_components.json', () async {
      final sdkDir = Directory(p.join(tempDir.path, 'simulated_sdk'))
        ..createSync();
      final baseManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.6',
        totalUncompressedSize: 500,
        artifacts: const [],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
        ),
      );
      final fbBytes = ManifestFlatBuffer.serialize(baseManifest);
      final zstBytes = TriPathDispatcher.compressZstd(fbBytes);
      File(p.join(sdkDir.path, '.version_manifest.fb.zst'))
          .writeAsBytesSync(zstBytes);

      final savedState = ComponentState(
        installedVersion: '3.47.6',
        installedComponents: {'universal', 'android'},
        hostOs: 'linux',
        hostArch: 'x64',
      );
      File(p.join(sdkDir.path, '.flutter_components.json'))
          .writeAsStringSync(jsonEncode(savedState.toJson()));

      final targetManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.7',
        totalUncompressedSize: 3000,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/android.jar',
            routingType: 'cdc',
            finalSize: 1000,
            finalHash: 'h-android',
            component: 'android',
            chunks: const [
              ManifestChunk(
                hash: 'c-android',
                size: 1000,
                packOffset: 0,
                packLength: 300,
              ),
            ],
          ),
          ManifestArtifact(
            path: 'bin/cache/web.js',
            routingType: 'cdc',
            finalSize: 2000,
            finalHash: 'h-web',
            component: 'web',
            chunks: const [
              ManifestChunk(
                hash: 'c-web',
                size: 2000,
                packOffset: 300,
                packLength: 500,
              ),
            ],
          ),
        ],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
        ),
      );
      final targetPath = p.join(tempDir.path, 'target_manifest.json');
      ManifestConverter.save(targetManifest, targetPath);

      final lines = <String>[];
      final runner = CommandRunner<void>('pachunk', 'Pachunk Test')
        ..addCommand(InspectCommand(lines.add));

      await runner.run([
        'inspect',
        targetPath,
        '--sdk-dir',
        sdkDir.path,
        '--json',
      ]);

      final jsonMap = jsonDecode(lines.join('\n')) as Map<String, dynamic>;
      expect(jsonMap['transition_type'], equals('UPGRADE'));
      expect(jsonMap['from_release'], equals('3.47.6'));
      expect(jsonMap['target_release'], equals('3.47.7'));
      expect(jsonMap['active_target_files'], equals(1));

      // Also verify positional <sdk_dir> works identically to --sdk-dir.
      lines.clear();
      await runner.run(['inspect', targetPath, sdkDir.path, '--json']);

      final positionalJsonMap =
          jsonDecode(lines.join('\n')) as Map<String, dynamic>;
      expect(positionalJsonMap['transition_type'], equals('UPGRADE'));
      expect(positionalJsonMap['from_release'], equals('3.47.6'));
      expect(positionalJsonMap['target_release'], equals('3.47.7'));
      expect(positionalJsonMap['active_target_files'], equals(1));

      // Also verify positional <sdk_dir> works with a version target.
      final versionManifestPath = p.join(
        tempDir.path,
        'manifests',
        'manifest_3.47.7.fb.zst',
      );
      File(versionManifestPath).parent.createSync(recursive: true);
      ManifestConverter.save(targetManifest, versionManifestPath);

      lines.clear();
      await runner.run([
        'inspect',
        '3.47.7',
        sdkDir.path,
        '--server',
        tempDir.path,
        '--json',
      ]);

      final versionPositionalJsonMap =
          jsonDecode(lines.join('\n')) as Map<String, dynamic>;
      expect(versionPositionalJsonMap['transition_type'], equals('UPGRADE'));
      expect(versionPositionalJsonMap['from_release'], equals('3.47.6'));
      expect(versionPositionalJsonMap['target_release'], equals('3.47.7'));
      expect(versionPositionalJsonMap['active_target_files'], equals(1));

      expect(
        () => runner.run([
          'inspect',
          targetPath,
          sdkDir.path,
          '--sdk-dir',
          sdkDir.path,
        ]),
        throwsA(isA<UsageException>()),
      );
      expect(
        () => runner.run([
          'inspect',
          targetPath,
          sdkDir.path,
          '--from',
          sdkDir.path,
        ]),
        throwsA(isA<UsageException>()),
      );
      expect(
        () => runner.run([
          'inspect',
          targetPath,
          p.join(tempDir.path, 'does_not_exist'),
          '--cold',
        ]),
        throwsA(isA<UsageException>()),
      );
      expect(
        () => runner.run(['inspect', targetPath, sdkDir.path, 'extra_arg']),
        throwsA(isA<UsageException>()),
      );
    });

    test('Default Flutter build (no --cdc-profile flag) uses c8k and inspect shows c8k in both .pack and .fb.zst', () async {
      final sdkDir = Directory(p.join(tempDir.path, 'flutter_sdk'))
        ..createSync(recursive: true);
      File(p.join(sdkDir.path, 'bin', 'flutter'))
        ..createSync(recursive: true)
        ..writeAsStringSync('#!/usr/bin/env bash\necho flutter\n');
      File(p.join(sdkDir.path, 'flutter.version.json'))
          .writeAsStringSync('{"flutterVersion":"3.47.7"}\n');
      File(p.join(sdkDir.path, 'bin', 'cache', 'engine.stamp'))
        ..createSync(recursive: true)
        ..writeAsStringSync('deadbeef1234567890\n');
      File(p.join(sdkDir.path, 'packages', 'flutter', 'lib', 'material.dart'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(
          Uint8List.fromList(List<int>.generate(65536, (i) => (i * 31) & 0xFF)),
        );

      final outDir = Directory(p.join(tempDir.path, 'served'))
        ..createSync(recursive: true);
      final manifestPath = p.join(outDir.path, 'manifest_3.47.7.fb.zst');
      final packPath = p.join(outDir.path, '3.47.7.pack');

      final buildRunner = CommandRunner<void>('pachunk_pack', 'Build Test')
        ..addCommand(BuildCommand());
      await buildRunner.run([
        'build',
        '3.47.7',
        sdkDir.path,
        manifestPath,
        '-p',
        packPath,
        '--profile',
        'flutter',
        '--cas-pool',
        p.join(tempDir.path, 'cas'),
      ]);

      final packDiag = ArtifactInspector.inspectDiagnostic(File(packPath));
      expect(packDiag.targetKind, equals('packfile'));
      expect(packDiag.chunking.profileName, equals('c8k'));
      expect(packDiag.chunking.minSize, equals(2048));
      expect(packDiag.chunking.avgSize, equals(6737));
      expect(packDiag.chunking.maxSize, equals(32768));
      expect(packDiag.chunking.maskS, equals(0x7fff));
      expect(packDiag.chunking.maskL, equals(0x07ff));
      expect(packDiag.chunking.shift, equals(16));
      expect(
        packDiag.reproduction.pachunkPackCommand,
        contains('--cdc-profile c8k'),
      );

      final manifestDiag = ArtifactInspector.inspectDiagnostic(
        File(manifestPath),
      );
      expect(manifestDiag.targetKind, equals('manifest'));
      expect(manifestDiag.chunking.profileName, equals('c8k'));
      expect(manifestDiag.chunking.minSize, equals(2048));
      expect(manifestDiag.chunking.avgSize, equals(6737));
      expect(manifestDiag.chunking.maxSize, equals(32768));
      expect(manifestDiag.chunking.maskS, equals(0x7fff));
      expect(manifestDiag.chunking.maskL, equals(0x07ff));
      expect(manifestDiag.chunking.shift, equals(16));
      expect(
        manifestDiag.reproduction.pachunkPackCommand,
        contains('--cdc-profile c8k'),
      );
    });

    test('Component matrix and what-if deltas are scoped to active host/ABI and report Delta Wire on upgrade', () {
      final fromManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.7',
        engineRevision: 'engine-from',
        totalUncompressedSize: 2000,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/dart-sdk/bin/dart',
            routingType: 'cdc',
            finalSize: 1000,
            finalHash: 'dart-linux-v1',
            component: 'universal',
            hostOs: 'linux',
            hostArch: 'x64',
            chunks: const [
              ManifestChunk(
                hash: 'c-dart-shared',
                size: 600,
                packOffset: 0,
                packLength: 200,
              ),
              ManifestChunk(
                hash: 'c-dart-old',
                size: 400,
                packOffset: 200,
                packLength: 150,
              ),
            ],
          ),
          ManifestArtifact(
            path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
            routingType: 'cdc',
            finalSize: 1000,
            finalHash: 'jar-arm64-same',
            component: 'android',
            hostOs: 'any',
            hostArch: 'any',
            targetAbi: 'arm64',
            isRequired: false,
            chunks: const [
              ManifestChunk(
                hash: 'c-jar-arm64',
                size: 1000,
                packOffset: 350,
                packLength: 400,
              ),
            ],
          ),
        ],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
          projectProfile: 'flutter',
        ),
      );

      final targetManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.47.9',
        engineRevision: 'engine-to',
        totalUncompressedSize: 9000,
        artifacts: [
          // Linux x64 universal (1 shared chunk + 1 changed chunk)
          ManifestArtifact(
            path: 'bin/cache/dart-sdk/bin/dart',
            routingType: 'cdc',
            finalSize: 1000,
            finalHash: 'dart-linux-v2',
            component: 'universal',
            hostOs: 'linux',
            hostArch: 'x64',
            chunks: const [
              ManifestChunk(
                hash: 'c-dart-shared',
                size: 600,
                packOffset: 0,
                packLength: 200,
              ),
              ManifestChunk(
                hash: 'c-dart-new',
                size: 400,
                packOffset: 200,
                packLength: 160,
              ),
            ],
          ),
          // Foreign Windows x64 universal (must be excluded on linux/x64)
          ManifestArtifact(
            path: 'bin/cache/dart-sdk/bin/dart.exe',
            routingType: 'cdc',
            finalSize: 2000,
            finalHash: 'dart-win',
            component: 'universal',
            hostOs: 'windows',
            hostArch: 'x64',
            chunks: const [
              ManifestChunk(
                hash: 'c-dart-win',
                size: 2000,
                packOffset: 360,
                packLength: 800,
              ),
            ],
          ),
          // Included Android arm64 (unchanged -> 0 delta wire)
          ManifestArtifact(
            path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
            routingType: 'cdc',
            finalSize: 1000,
            finalHash: 'jar-arm64-same',
            component: 'android',
            hostOs: 'any',
            hostArch: 'any',
            targetAbi: 'arm64',
            isRequired: false,
            chunks: const [
              ManifestChunk(
                hash: 'c-jar-arm64',
                size: 1000,
                packOffset: 1160,
                packLength: 400,
              ),
            ],
          ),
          // Unselected Android x64 ABI (excluded from Section 3, surfaced in Section 4)
          ManifestArtifact(
            path: 'bin/cache/artifacts/engine/android-x64/flutter.jar',
            routingType: 'cdc',
            finalSize: 1200,
            finalHash: 'jar-x64',
            component: 'android',
            hostOs: 'any',
            hostArch: 'any',
            targetAbi: 'x64',
            isRequired: false,
            chunks: const [
              ManifestChunk(
                hash: 'c-jar-x64',
                size: 1200,
                packOffset: 1560,
                packLength: 450,
              ),
            ],
          ),
          // Excluded host-compatible component (web)
          ManifestArtifact(
            path: 'bin/cache/flutter_web_sdk/kernel/flutter_ddc.dill',
            routingType: 'cdc',
            finalSize: 1500,
            finalHash: 'web-dill',
            component: 'web',
            hostOs: 'any',
            hostArch: 'any',
            isRequired: false,
            chunks: const [
              ManifestChunk(
                hash: 'c-web',
                size: 1500,
                packOffset: 2010,
                packLength: 500,
              ),
            ],
          ),
          // Foreign Windows .pdb (must NOT appear on linux/x64 in Section 3 or Section 4)
          ManifestArtifact(
            path: 'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
            routingType: 'blob',
            finalSize: 3000,
            finalHash: 'win-pdb',
            component: 'windows',
            hostOs: 'windows',
            hostArch: 'x64',
            isRequired: false,
            isDebugSymbol: true,
            blob: const BlobMetadata(
              compressedSize: 900,
              compressionAlgorithm: 'zstd',
              blobHash: 'bh-pdb',
              blobUrl: '',
              blobPackOffset: 2510,
              blobPackLength: 900,
            ),
          ),
        ],
        infoBlock: BuildInfoBlock.createDefault(
          fastCdcConfig: FastCdcConfig.c8k,
          projectProfile: 'flutter',
        ),
      );

      const linuxFilter = ComponentFilter(
        components: {'universal', 'android'},
        targetAbis: {'arm64', 'any'},
        hostOs: 'linux',
        hostArch: 'x64',
      );

      final report = ArtifactInspector.estimateClientCost(
        targetManifest: targetManifest,
        fromManifest: fromManifest,
        filter: linuxFilter,
      );

      // Included rows in componentMatrix sum exact-to-the-byte to Active Target Scope.
      final includedRows = [
        for (final c in report.componentMatrix)
          if (c.included) c,
      ];
      final sumFiles = includedRows.fold<int>(0, (acc, c) => acc + c.files);
      final sumLogical = includedRows.fold<int>(
        0,
        (acc, c) => acc + c.logicalBytes,
      );
      expect(sumFiles, equals(report.activeTargetFiles));
      expect(sumLogical, equals(report.activeTargetLogicalBytes));
      expect(report.activeTargetFiles, equals(2));

      // Foreign Windows component is omitted on linux/x64; excluded web is shown.
      expect([
        for (final c in report.componentMatrix) c.component,
      ], equals(['universal', 'android', 'web']));

      final univRow = report.componentMatrix.firstWhere(
        (c) => c.component == 'universal',
      );
      expect(univRow.wireBytes, equals(360)); // 200 + 160 pack wire
      expect(univRow.deltaWireBytes, equals(160)); // only c-dart-new downloaded

      final androidRow = report.componentMatrix.firstWhere(
        (c) => c.component == 'android',
      );
      expect(androidRow.wireBytes, equals(400));
      expect(androidRow.deltaWireBytes, equals(0)); // unchanged jar

      final webRow = report.componentMatrix.firstWhere(
        (c) => c.component == 'web',
      );
      expect(webRow.included, isFalse);
      expect(webRow.wireBytes, equals(500));
      expect(webRow.deltaWireBytes, equals(500));

      // Section 4: no Windows .pdb what-if on Linux; Android all-ABIs what-if present.
      expect([
        for (final d in report.whatIfDeltas) d.description,
      ], isNot(contains('Add --include-windows-pdbs (.pdb)')));
      expect([
        for (final d in report.whatIfDeltas) d.description,
      ], contains('Add --android-all-abis'));
      final abiDelta = report.whatIfDeltas.firstWhere(
        (d) => d.description == 'Add --android-all-abis',
      );
      expect(abiDelta.deltaWireBytes, equals(450));

      final formatted = ArtifactInspector.formatClientCostReport(report);
      expect(formatted, contains('Pack Wire'));
      expect(formatted, contains('Delta Wire'));
    });
  });
}
