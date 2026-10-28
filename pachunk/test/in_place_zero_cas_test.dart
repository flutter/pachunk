import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/fast_path_cache.dart';
import 'package:pachunk/common/index_worker_pool.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/progress_view_model.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/sharded_manifest_codec.dart';
import 'package:pachunk/common/tracing.dart';
import 'package:pachunk/common/worker_pool.dart';
import 'package:pachunk/common/yaml_profile.dart';
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:pachunk/src/ffi/posix_ffi.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';
import 'package:pachunk/zucchini_process.dart';

void main() {
  group('Zero-CAS In-Place Engine Core Invariants', () {
    late Directory tempDir;
    late Directory sdkV1Dir;
    late Directory sdkV2Dir;
    late Directory upgradeTargetDir;
    late File manifestDbV1;
    late File packFileV2;
    late File manifestDbV2;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('zero_cas_test_');
      sdkV1Dir = Directory(p.join(tempDir.path, 'sdk_v1'));
      sdkV2Dir = Directory(p.join(tempDir.path, 'sdk_v2'));
      upgradeTargetDir = Directory(p.join(tempDir.path, 'installed_sdk'));

      // Generate 3.44.7 and 3.44.8 sample releases
      await SampleReleaseGenerator.generateRelease(
        targetDir: sdkV1Dir,
        version: '3.44.7',
        forceSynthetic: true,
      );
      await SampleReleaseGenerator.generateRelease(
        targetDir: sdkV2Dir,
        version: '3.44.8',
        forceSynthetic: true,
      );

      // Copy v1 into installed_sdk
      for (final entity in sdkV1Dir.listSync(recursive: true)) {
        if (entity is File) {
          final rel = p.relative(entity.path, from: sdkV1Dir.path);
          final dest = File(p.join(upgradeTargetDir.path, rel));
          dest.parent.createSync(recursive: true);
          dest.writeAsBytesSync(entity.readAsBytesSync());
        }
      }

      // Build manifests & packfiles
      final casPool = CasPool(Directory(p.join(tempDir.path, 'cas_pool')));
      final builder = CiManifestBuilder(casPool: casPool);
      manifestDbV1 = File(p.join(tempDir.path, 'manifest_3.44.7.db'));
      manifestDbV2 = File(p.join(tempDir.path, 'manifest_3.44.8.db'));
      packFileV2 = File(p.join(tempDir.path, '3.44.8.pack'));

      await builder.buildManifest(
        sourceDir: sdkV1Dir,
        version: '3.44.7',
        outputDbPath: manifestDbV1.path,
      );

      await builder.buildManifest(
        sourceDir: sdkV2Dir,
        version: '3.44.8',
        outputDbPath: manifestDbV2.path,
        outputPackPath: packFileV2.path,
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('1. In-place upgrade preserves identical files without I/O and updates modified files bit-exactly', () async {
      final sourceManifest = ManifestConverter.load(manifestDbV1.path);
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      final result = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );

      expect(
        result.isSuccess,
        isTrue,
        reason: 'Upgrade failed: ${result.errors}',
      );
      expect(
        result.warnings,
        isEmpty,
        reason:
            'No tamper warnings should occur on clean upgrade: ${result.warnings}',
      );
      expect(
        result.preservedFiles,
        greaterThan(0),
        reason: 'Identical files should be preserved in-place',
      );
      expect(
        result.updatedFiles,
        greaterThan(0),
        reason: 'Modified files should be updated',
      );
      expect(
        result.localSlicesUsed,
        greaterThan(0),
        reason: 'Should reuse local chunks',
      );

      // Verify bit-exact match against sdkV2Dir
      for (final entity in sdkV2Dir.listSync(recursive: true)) {
        if (entity is File) {
          final rel = p.relative(entity.path, from: sdkV2Dir.path);
          if (p.basename(rel).startsWith('.')) continue;
          final installedFile = File(p.join(upgradeTargetDir.path, rel));
          expect(
            installedFile.existsSync(),
            isTrue,
            reason: 'Missing installed file: $rel',
          );

          if (!rel.endsWith('.jar') && !rel.endsWith('.zip')) {
            expect(
              installedFile.lengthSync(),
              equals(entity.lengthSync()),
              reason: 'File size mismatch on $rel',
            );
            expect(
              TriPathDispatcher.computeSha256File(installedFile.path),
              equals(TriPathDispatcher.computeSha256File(entity.path)),
              reason: 'File content mismatch on $rel',
            );
          }

          if (!Platform.isWindows) {
            final expectedMode = entity.statSync().mode & 0x1FF;
            final actualMode = installedFile.statSync().mode & 0x1FF;
            expect(
              actualMode,
              equals(expectedMode),
              reason:
                  'Mode bits mismatch on $rel: expected 0${expectedMode.toRadixString(8)}, got 0${actualMode.toRadixString(8)}',
            );
          }
        }
      }
    });

    test('2. Zero-CAS footprint: No cas.db or .flutter_cas database created on disk', () async {
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      final result = await engine.upgrade(
        targetDir: upgradeTargetDir,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );

      expect(result.isSuccess, isTrue);

      // Verify no cas.db was created inside targetDir or tempDir
      final dbFiles = tempDir
          .listSync(recursive: true)
          .where((e) => p.basename(e.path) == 'cas.db')
          .toList();
      expect(
        dbFiles,
        isEmpty,
        reason: 'Zero-CAS mode must NOT create any cas.db file',
      );
    });

    test('3. Direct byte-offset slicing reuses existing host file slices with O(1) seek', () async {
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      final result = await engine.upgrade(
        targetDir: upgradeTargetDir,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );

      expect(result.isSuccess, isTrue);
      expect(
        result.localSlicesUsed,
        greaterThan(0),
        reason: 'Engine should reuse local byte slices from host files',
      );
    });

    test('4. Tamper detection and automatic delta fallback download (--on-tamper=download)', () async {
      // Intentionally tamper with a local file in installed_sdk
      final targetFile = upgradeTargetDir
          .listSync(recursive: true)
          .whereType<File>()
          .firstWhere(
            (f) =>
                !f.path.endsWith('.json') &&
                !f.path.endsWith('.fast_cache.json'),
          );

      final originalBytes = targetFile.readAsBytesSync();
      final tamperedBytes = Uint8List.fromList(originalBytes);
      if (tamperedBytes.isNotEmpty) {
        tamperedBytes[0] = (tamperedBytes[0] + 1) % 256;
        targetFile.writeAsBytesSync(tamperedBytes);
      }

      final sourceManifest = ManifestConverter.load(manifestDbV1.path);
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      final result = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        tamperPolicy: TamperPolicy.download,
        allowArchiveSizeMismatch: true,
      );

      expect(
        result.isSuccess,
        isTrue,
        reason: 'Tamper fallback should successfully recover: ${result.errors}',
      );
      expect(
        result.warnings.any(
          (w) => w.contains('Local file') && w.contains('modified'),
        ),
        isTrue,
        reason:
            'Engine should emit warning when tampered local file is detected',
      );
    });

    test('5. Fast-Path cache (path, size, xxh3_128) accelerates repeated stat checks', () async {
      final cacheFile = File(p.join(upgradeTargetDir.path, '.fast_cache.json'));
      final cache = FastPathCache.loadFromFile(cacheFile);

      final sampleFile = upgradeTargetDir
          .listSync(recursive: true)
          .whereType<File>()
          .first;
      final relPath = p.relative(sampleFile.path, from: upgradeTargetDir.path);
      final sampleBytes = sampleFile.readAsBytesSync();
      final xxh3Hex = xxh3_128(sampleBytes).toHex();
      final sha256Hex = TriPathDispatcher.computeSha256(sampleBytes);

      cache.updateEntry(
        path: relPath,
        size: sampleBytes.length,
        xxh3Hex: xxh3Hex,
        sha256: sha256Hex,
      );
      cache.saveToFile(cacheFile);

      final loadedCache = FastPathCache.loadFromFile(cacheFile);
      final isUnchanged = loadedCache.isFileUnchanged(
        relativePath: relPath,
        expectedSize: sampleBytes.length,
        expectedHash: sha256Hex,
        file: sampleFile,
      );
      expect(isUnchanged, isTrue);
    });

    test('6. Obsolete file pruning removes files absent from target release manifest', () async {
      // Add an obsolete file
      final obsoleteFile = File(
        p.join(upgradeTargetDir.path, 'bin', 'cache', 'old_obsolete_tool.bin'),
      );
      obsoleteFile.parent.createSync(recursive: true);
      obsoleteFile.writeAsStringSync('obsolete data');

      expect(obsoleteFile.existsSync(), isTrue);

      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      final result = await engine.upgrade(
        targetDir: upgradeTargetDir,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );

      expect(result.isSuccess, isTrue);
      expect(result.deletedFiles, greaterThanOrEqualTo(1));
      expect(
        obsoleteFile.existsSync(),
        isFalse,
        reason: 'Obsolete file should be cleanly unlinked',
      );
    });

    test(
      '7. Source manifest auto-discovery from .version_manifest.fb on disk',
      () async {
        final v1Manifest = ManifestConverter.load(manifestDbV1.path);
        final v1FbFile = File(
          p.join(upgradeTargetDir.path, '.version_manifest.fb'),
        );
        v1FbFile.writeAsBytesSync(
          ManifestFlatBuffer.serialize(v1Manifest),
          flush: true,
        );

        final targetManifest = ManifestConverter.load(manifestDbV2.path);
        final engine = ZeroCasEngine();

        final result = await engine.upgrade(
          targetDir: upgradeTargetDir,
          targetManifest: targetManifest,
          localPackFile: packFileV2,
          allowArchiveSizeMismatch: true,
        );

        expect(result.isSuccess, isTrue);
        expect(result.warnings, isEmpty);
        expect(result.localSlicesUsed, greaterThan(0));
        expect(
          File(p.join(upgradeTargetDir.path, '.version')).existsSync(),
          isTrue,
        );
        expect(
          File(p.join(upgradeTargetDir.path, '.version')).readAsStringSync(),
          equals('3.44.8'),
        );
        final savedFbZst = File(
          p.join(upgradeTargetDir.path, '.version_manifest.fb.zst'),
        );
        expect(savedFbZst.existsSync(), isTrue);
        expect(v1FbFile.existsSync(), isFalse);
        final loadedFbManifest = ManifestFlatBuffer.deserialize(
          TriPathDispatcher.decompressZstd(savedFbZst.readAsBytesSync()),
        );
        expect(loadedFbManifest.releaseId, equals('3.44.8'));
        expect(
          loadedFbManifest.artifacts.length,
          equals(targetManifest.artifacts.length),
        );
      },
    );

    test(
      '8. Parallel WorkerPool local indexing and skeleton/refs caching',
      () async {
        final pool = WorkerPool(concurrency: 4);
        final sampleFile = File(
          p.join(
            upgradeTargetDir.path,
            'bin',
            'cache',
            'flutter_tools.snapshot',
          ),
        );
        expect(sampleFile.existsSync(), isTrue);

        final job = LocalIndexingJob(
          fileIndex: 0,
          filePath: sampleFile.path,
          relativePath: 'bin/cache/flutter_tools.snapshot',
          routingType: 'cdc',
        );

        final results = await pool.indexFilesParallel([job]);
        expect(results.length, equals(1));
        expect(results.first.success, isTrue);
        expect(results.first.slices.isNotEmpty, isTrue);

        final dummyChunks = <String, Uint8List>{
          'test_chunk_hash_1': Uint8List.fromList([1, 2, 3, 4]),
          'test_chunk_hash_2': Uint8List.fromList([5, 6, 7, 8]),
        };

        final cache = FastPathCache();
        cache.updateEntry(
          path: results.first.relativePath,
          size: sampleFile.lengthSync(),
          xxh3Hex: 'dummy_hash',
          cachedChunks: dummyChunks.map((k, v) => MapEntry(k, base64Encode(v))),
          refsHash: 'test_refs_hash',
          compressedRefs: base64Encode(Uint8List.fromList([10, 20, 30])),
        );

        final cacheFile = File(
          p.join(upgradeTargetDir.path, '.test_fast_cache.json'),
        );
        cache.saveToFile(cacheFile);

        final loadedCache = FastPathCache.loadFromFile(cacheFile);
        final entry = loadedCache.getEntry('bin/cache/flutter_tools.snapshot');
        expect(entry, isNotNull);
        expect(entry!.cachedChunks, isNotNull);
        final decoded = entry.getDecodedChunks();
        expect(decoded.length, equals(dummyChunks.length));
        expect(
          decoded['test_chunk_hash_1'],
          equals(Uint8List.fromList([1, 2, 3, 4])),
        );
        final decodedRefs = entry.getDecodedRefs();
        expect(decodedRefs, equals(Uint8List.fromList([10, 20, 30])));
      },
    );

    test(
      '9. ZeroCasEngine sweeps stale .tmp_* and .old_* files on startup',
      () async {
        final staleTmp =
            File(
                p.join(
                  upgradeTargetDir.path,
                  'bin',
                  'cache',
                  'dart-sdk',
                  'bin',
                  'dart.tmp_12345',
                ),
              )
              ..parent.createSync(recursive: true)
              ..writeAsStringSync('stale tmp');
        final staleOld =
            File(
                p.join(
                  upgradeTargetDir.path,
                  'bin',
                  'cache',
                  'dart-sdk',
                  'bin',
                  'dart.old_12345_67890',
                ),
              )
              ..parent.createSync(recursive: true)
              ..writeAsStringSync('stale old');

        expect(staleTmp.existsSync(), isTrue);
        expect(staleOld.existsSync(), isTrue);

        final engine = ZeroCasEngine();
        final manifestV1 = ManifestConverter.load(manifestDbV1.path);
        final manifestV2 = ManifestConverter.load(manifestDbV2.path);

        await engine.upgrade(
          targetDir: upgradeTargetDir,
          sourceManifest: manifestV1,
          targetManifest: manifestV2,
          localPackFile: packFileV2,
          allowArchiveSizeMismatch: true,
        );

        expect(staleTmp.existsSync(), isFalse);
        expect(staleOld.existsSync(), isFalse);
      },
    );

    test('10. Atomic Transaction Sentinel: engine.stamp & engine_stamp.json are committed atomically via .tmp rename', () async {
      final stampFile =
          File(p.join(upgradeTargetDir.path, 'bin', 'cache', 'engine.stamp'))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('old_engine_revision_v1');

      File(p.join(upgradeTargetDir.path, 'bin', 'cache', 'engine_stamp.json'))
        ..writeAsStringSync(
          jsonEncode({'git_revision': 'old_engine_revision_v1'}),
        );

      expect(stampFile.readAsStringSync(), equals('old_engine_revision_v1'));

      final engine = ZeroCasEngine();
      final manifestV1 = ManifestConverter.load(manifestDbV1.path);
      final manifestV2 = ManifestConverter.load(manifestDbV2.path);

      final res = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: manifestV1,
        targetManifest: manifestV2,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );

      expect(res.errors.isEmpty, isTrue);
      // Verify .tmp files are cleaned up
      for (final entity in upgradeTargetDir.listSync(recursive: true)) {
        if (entity is File) {
          final bName = p.basename(entity.path);
          expect(bName.contains('.tmp_'), isFalse);
          expect(bName.contains('.old_'), isFalse);
        }
      }
    });

    test('11. atomicRenameWithTombstone replaces existing destination file atomically', () {
      final destFile = File(p.join(tempDir.path, 'atomic_target.bin'))
        ..writeAsStringSync('initial destination content');
      final tmpFile = File(p.join(tempDir.path, 'atomic_target.bin.tmp_123'))
        ..writeAsStringSync('new updated content');

      atomicRenameWithTombstone(tmpFile, destFile);

      expect(destFile.existsSync(), isTrue);
      expect(destFile.readAsStringSync(), equals('new updated content'));
      expect(tmpFile.existsSync(), isFalse);
    });

    test(
      '12. ZeroCasEngine discovers and resolves packs by engineContentSha',
      () async {
        const contentSha = 'engine_content_sha_1122334455';
        final packDir = Directory(p.join(upgradeTargetDir.path, 'packs'))
          ..createSync(recursive: true);
        packFileV2.copySync(p.join(packDir.path, '$contentSha.pack'));

        final sourceManifest = ManifestConverter.load(manifestDbV1.path);
        final targetManifest = ManifestConverter.load(manifestDbV2.path);
        final engine = ZeroCasEngine();

        final result = await engine.upgrade(
          targetDir: upgradeTargetDir,
          sourceManifest: sourceManifest,
          targetManifest: targetManifest,
          engineContentSha: contentSha,
          allowArchiveSizeMismatch: true,
        );

        expect(
          result.isSuccess,
          isTrue,
          reason: 'Upgrade failed: ${result.errors}',
        );
        expect(result.updatedFiles, greaterThan(0));
      },
    );

    test('13. ZeroCasEngine drops duplicate bin/cache/artifacts/engine/<platform>/dart-sdk/ when canonical dart-sdk is present', () async {
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final canonicalDart = targetManifest.artifacts.firstWhere(
        (a) => a.path.startsWith('bin/cache/dart-sdk/'),
      );
      final pollutedManifest = ReleaseManifest(
        manifestVersion: targetManifest.manifestVersion,
        releaseId: targetManifest.releaseId,
        totalUncompressedSize:
            targetManifest.totalUncompressedSize + canonicalDart.finalSize,
        artifacts: [
          ...targetManifest.artifacts,
          ManifestArtifact(
            path: 'bin/cache/artifacts/engine/linux-x64/dart-sdk/bin/dart_dup',
            routingType: canonicalDart.routingType,
            finalSize: canonicalDart.finalSize,
            finalHash: canonicalDart.finalHash,
            mode: canonicalDart.mode,
            component: 'linux',
            subComponent: 'engine',
            hostOs: 'linux',
            hostArch: 'x64',
            chunks: canonicalDart.chunks,
            normalization: canonicalDart.normalization,
            blob: canonicalDart.blob,
          ),
        ],
        dictHash: targetManifest.dictHash,
        dictSize: targetManifest.dictSize,
        dictOffset: targetManifest.dictOffset,
        dictLength: targetManifest.dictLength,
        packUrl: targetManifest.packUrl,
        engineRevision: targetManifest.engineRevision,
        upstreamArtifacts: targetManifest.upstreamArtifacts,
      );

      final engine = ZeroCasEngine();
      final result = await engine.upgrade(
        targetDir: upgradeTargetDir,
        targetManifest: pollutedManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );

      expect(result.isSuccess, isTrue);
      expect(
        File(
          p.join(
            upgradeTargetDir.path,
            'bin',
            'cache',
            'artifacts',
            'engine',
            'linux-x64',
            'dart-sdk',
            'bin',
            'dart_dup',
          ),
        ).existsSync(),
        isFalse,
        reason: 'Duplicate nested engine/<platform>/dart-sdk/ file must not be installed when canonical dart-sdk exists',
      );
    });

    test('14. Building Chunk Slicing Index is demand-driven and never overflows progress completedItems > totalItems', () async {
      final sourceManifest = ManifestConverter.load(manifestDbV1.path);
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final progress = ProgressViewModel.noop();
      int maxCompletedInIndexing = 0;
      int indexingTotalItems = 0;

      final sub = progress.stateStream.listen((state) {
        if (state.phase == 'Building Chunk Slicing Index') {
          indexingTotalItems = state.total;
          if (state.completed > maxCompletedInIndexing) {
            maxCompletedInIndexing = state.completed;
          }
          expect(
            state.completed,
            lessThanOrEqualTo(state.total),
            reason:
                'Progress counter overflowed: ${state.completed}/${state.total}',
          );
        }
      });

      try {
        final engine = ZeroCasEngine(progress: progress);
        final result = await engine.upgrade(
          targetDir: upgradeTargetDir,
          sourceManifest: sourceManifest,
          targetManifest: targetManifest,
          localPackFile: packFileV2,
          allowArchiveSizeMismatch: true,
          progress: progress,
        );

        expect(result.isSuccess, isTrue);
        expect(indexingTotalItems, greaterThan(0));
        expect(maxCompletedInIndexing, equals(indexingTotalItems));
      } finally {
        await sub.cancel();
      }
    });

    test('15. FastPathCache.preloadFromManifest preserves cachedChunks, refsHash, compressedRefs, and archiveMembers', () {
      final cache = FastPathCache();
      cache.updateEntry(
        path: 'bin/cache/dart-sdk/bin/dart',
        size: 1024,
        xxh3Hex: '00112233445566778899aabbccddeeff',
        sha256: 'sha256:deadbeef',
        cachedChunks: {'chunk1': 'Y2h1bmsx'},
        refsHash: 'refs1',
        compressedRefs: 'cmVmczE=',
      );
      cache.updateEntry(
        path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
        size: 2048,
        xxh3Hex: 'ffeeddccbbaa99887766554433221100',
        archiveMembers: {
          'io/flutter/FlutterInjector.class': FastPathEntry(
            path: 'io/flutter/FlutterInjector.class',
            size: 512,
            xxh3Hex: '11223344556677889900aabbccddeeff',
            cachedChunks: {'mchunk1': 'bWNodW5rMQ=='},
          ),
        },
      );

      final manifest = ReleaseManifest(
        manifestVersion: '1.0',
        releaseId: '3.47.4',
        totalUncompressedSize: 3072,
        artifacts: [
          ManifestArtifact(
            path: 'bin/cache/dart-sdk/bin/dart',
            routingType: 'normalized_cdc',
            finalSize: 1024,
            finalHash: 'sha256:deadbeef',
          ),
          ManifestArtifact(
            path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
            routingType: 'archive',
            finalSize: 2048,
            finalHash: 'sha256:cafebabe',
          ),
        ],
      );

      cache.preloadFromManifest(manifest);

      final dartEntry = cache.getEntry('bin/cache/dart-sdk/bin/dart')!;
      expect(dartEntry.cachedChunks, equals({'chunk1': 'Y2h1bmsx'}));
      expect(dartEntry.refsHash, equals('refs1'));
      expect(dartEntry.compressedRefs, equals('cmVmczE='));

      final jarEntry = cache.getEntry(
        'bin/cache/artifacts/engine/android-arm64/flutter.jar',
      )!;
      expect(jarEntry.archiveMembers, isNotNull);
      expect(
        jarEntry
            .archiveMembers!['io/flutter/FlutterInjector.class']
            ?.cachedChunks,
        equals({'mchunk1': 'bWNodW5rMQ=='}),
      );
    });

    test('16. FastPathCache binary FlatBuffer (FPC1) serialization and lightweight chunkCoords round-trip', () {
      final cache = FastPathCache();
      cache.updateEntry(
        path: 'bin/cache/dart-sdk/bin/dart',
        size: 4096,
        xxh3Hex: '00112233445566778899aabbccddeeff',
        sha256: 'sha256:0123456789abcdef',
        mode: 0x1ED,
        chunkCoords: const [
          FastPathChunkCoord(
            hash: 'aabbccddeeff00112233445566778899',
            offset: 0,
            length: 2048,
          ),
          FastPathChunkCoord(
            hash: '11223344556677889900aabbccddeeff',
            offset: 2048,
            length: 2048,
          ),
        ],
        refsHash: 'ffeeddccbbaa99887766554433221100',
      );

      final fbFile = File(p.join(tempDir.path, '.fast_cache.fb'));
      cache.saveToFile(fbFile);
      final rawBytes = fbFile.readAsBytesSync();
      expect(rawBytes.length, greaterThanOrEqualTo(12));
      expect(
        String.fromCharCodes(rawBytes.sublist(4, 8)),
        equals('FPC1'),
        reason: 'Must write binary FPC1 magic header instead of JSON',
      );

      final loaded = FastPathCache.loadFromFile(fbFile);
      final entry = loaded.getEntry('bin/cache/dart-sdk/bin/dart');
      expect(entry, isNotNull);
      expect(entry!.size, equals(4096));
      expect(entry.xxh3Hex, equals('00112233445566778899aabbccddeeff'));
      expect(entry.sha256, equals('sha256:0123456789abcdef'));
      expect(entry.mode, equals(0x1ED));
      expect(entry.refsHash, equals('ffeeddccbbaa99887766554433221100'));
      expect(entry.cachedChunks, isNull);
      expect(entry.compressedRefs, isNull);
      expect(entry.chunkCoords, isNotNull);
      expect(entry.chunkCoords!.length, equals(2));
      expect(
        entry.chunkCoords![0].hash,
        equals('aabbccddeeff00112233445566778899'),
      );
      expect(entry.chunkCoords![0].offset, equals(0));
      expect(entry.chunkCoords![0].length, equals(2048));
      expect(entry.chunkCoords![1].offset, equals(2048));
      expect(entry.chunkCoords![1].length, equals(2048));
    });

    test('17. ZeroCasEngine.upgrade persists mtimeUs in .fast_cache.fb and detects same-size local tampering on subsequent upgrade', () async {
      final sourceManifest = ManifestConverter.load(manifestDbV1.path);
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      final res1 = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );
      expect(res1.isSuccess, isTrue);

      final fbCacheFile = File(p.join(upgradeTargetDir.path, '.fast_cache.fb'));
      expect(fbCacheFile.existsSync(), isTrue);
      final persistedCache = FastPathCache.loadFromFile(fbCacheFile);

      final snapshotEntry = persistedCache.getEntry(
        'bin/cache/flutter_tools.snapshot',
      );
      expect(snapshotEntry, isNotNull);
      expect(
        snapshotEntry!.mtimeUs,
        isNotNull,
        reason: 'ZeroCasEngine.upgrade must persist mtimeUs in .fast_cache.fb',
      );

      // Tamper in-place with exact same file size and bump mtime
      final snapshotFile = File(
        p.join(upgradeTargetDir.path, 'bin', 'cache', 'flutter_tools.snapshot'),
      );
      final origBytes = snapshotFile.readAsBytesSync();
      final tamperedBytes = Uint8List.fromList(origBytes);
      tamperedBytes[0] ^= 0xFF;
      tamperedBytes[tamperedBytes.length - 1] ^= 0xFF;
      snapshotFile.writeAsBytesSync(tamperedBytes, flush: true);
      snapshotFile.setLastModifiedSync(
        DateTime.now().add(const Duration(seconds: 10)),
      );

      // Re-running upgrade to targetManifest must detect the same-size tamper via mtimeUs mismatch + XXH3 check and repair it
      final res2 = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: targetManifest,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );
      expect(res2.isSuccess, isTrue);
      expect(snapshotFile.readAsBytesSync(), equals(origBytes));
    });

    test('18. ZeroCasEngine._buildLocalChunkIndex satisfies normalized_cdc and archive in O(1) without cachedChunks when chunks are already present', () async {
      final sourceManifest = ManifestConverter.load(manifestDbV1.path);
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      // Populate preloadedChunks with all target chunks so no local file chunks are needed
      final preloaded = <String, Uint8List>{};
      final casV2 = CasPool(Directory(p.join(tempDir.path, 'ci_cas_v2')));
      for (final art in targetManifest.artifacts) {
        for (final c in art.chunks ?? const <ManifestChunk>[]) {
          final bytes = casV2.getByHash(c.hash);
          if (bytes != null) {
            preloaded[c.hash] = bytes;
            preloaded[c.hash.replaceFirst('xxh128:', '')] = bytes;
          }
        }
        final norm = art.normalization;
        if (norm != null) {
          if (norm.refsChunks != null) {
            for (final rc in norm.refsChunks!) {
              final bytes = casV2.getByHash(rc.hash);
              if (bytes != null) {
                preloaded[rc.hash] = bytes;
                preloaded[rc.hash.replaceFirst('xxh128:', '')] = bytes;
              }
            }
          }
          if (norm.refsHash.isNotEmpty) {
            final bytes = casV2.getByHash(norm.refsHash);
            if (bytes != null) {
              preloaded[norm.refsHash] = bytes;
              preloaded[norm.refsHash.replaceFirst('xxh128:', '')] = bytes;
            }
          }
        }
      }

      // Upgrade once to populate lightweight .fast_cache.fb (which has cachedChunks == null)
      final res1 = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );
      expect(res1.isSuccess, isTrue);

      final fbCacheFile = File(p.join(upgradeTargetDir.path, '.fast_cache.fb'));
      final cache = FastPathCache.loadFromFile(fbCacheFile);
      for (final art in targetManifest.artifacts) {
        if (art.route == RoutingType.normalizedCdc) {
          final entry = cache.getEntry(art.path);
          if (entry != null) {
            expect(entry.cachedChunks, isNull);
          }
        }
      }

      // Now run upgrade with preloadedChunks already satisfying all neededHashes
      final res2 = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        preloadedChunks: preloaded,
        allowArchiveSizeMismatch: true,
      );
      expect(res2.isSuccess, isTrue);
      expect(res2.downloadedChunks, equals(0));
    });

    test('19. ZeroCasEngine._buildLocalChunkIndex reuses B_refs FastCDC chunks across the 256 KB threshold (v1 monolithic <= 256 KB -> v2 chunked > 256 KB)', () async {
      Uint8List buildElfWithRelaCount(int relaEntries) {
        final textOff = 0x200;
        final textSize = 0x100;
        final relaOff = textOff + textSize;
        final relaSize = relaEntries * 24;
        final shstr = '\x00.text\x00.rela.dyn\x00.shstrtab\x00'.codeUnits;
        final shstrOff = relaOff + relaSize;
        final shoff = (shstrOff + shstr.length + 7) & ~7;
        final totalSize = shoff + 4 * 64;

        final buf = Uint8List(totalSize);
        final bd = ByteData.sublistView(buf);
        buf[0] = 0x7F;
        buf[1] = 0x45;
        buf[2] = 0x4C;
        buf[3] = 0x46;
        buf[4] = 2; // ELFCLASS64
        buf[5] = 1; // ELFDATA2LSB
        buf[6] = 1; // EV_CURRENT
        bd.setUint16(16, 3, Endian.little); // ET_DYN
        bd.setUint16(18, 62, Endian.little); // EM_X86_64
        bd.setUint32(20, 1, Endian.little);
        bd.setUint64(40, shoff, Endian.little);
        bd.setUint16(52, 64, Endian.little);
        bd.setUint16(58, 64, Endian.little);
        bd.setUint16(60, 4, Endian.little);
        bd.setUint16(62, 3, Endian.little);

        // Valid CALL rel32 instruction in .text
        buf[textOff] = 0xE8;
        bd.setInt32(textOff + 1, 0x1B, Endian.little);

        // Populate deterministic .rela.dyn entries with full 64-bit entropy so FastCDC Gear hash cuts every ~32-64 KB
        int rng = 0x2;
        int nextWord() {
          rng ^= (rng << 13) & 0xFFFFFFFF;
          rng ^= (rng >> 17) & 0xFFFFFFFF;
          rng ^= (rng << 5) & 0xFFFFFFFF;
          return rng;
        }

        for (int i = 0; i < relaEntries; i++) {
          final off = relaOff + i * 24;
          bd.setUint32(off + 0, nextWord() | 1, Endian.little);
          bd.setUint32(off + 4, nextWord() | 1, Endian.little);
          bd.setUint64(off + 8, 8, Endian.little);
          if ((nextWord() & 3) != 0) {
            bd.setUint32(off + 16, nextWord() | 1, Endian.little);
            bd.setUint32(off + 20, nextWord() | 1, Endian.little);
          }
        }

        buf.setRange(shstrOff, shstrOff + shstr.length, shstr);

        // [1] .text
        bd.setUint32(shoff + 64 + 0, 1, Endian.little);
        bd.setUint32(shoff + 64 + 4, 1, Endian.little);
        bd.setUint64(shoff + 64 + 8, 6, Endian.little);
        bd.setUint64(shoff + 64 + 16, textOff, Endian.little);
        bd.setUint64(shoff + 64 + 24, textOff, Endian.little);
        bd.setUint64(shoff + 64 + 32, textSize, Endian.little);
        // [2] .rela.dyn
        bd.setUint32(shoff + 128 + 0, 7, Endian.little);
        bd.setUint32(shoff + 128 + 4, 4, Endian.little);
        bd.setUint64(shoff + 128 + 8, 2, Endian.little);
        bd.setUint64(shoff + 128 + 16, relaOff, Endian.little);
        bd.setUint64(shoff + 128 + 24, relaOff, Endian.little);
        bd.setUint64(shoff + 128 + 32, relaSize, Endian.little);
        bd.setUint64(shoff + 128 + 56, 24, Endian.little);
        // [3] .shstrtab
        bd.setUint32(shoff + 192 + 0, 17, Endian.little);
        bd.setUint32(shoff + 192 + 4, 3, Endian.little);
        bd.setUint64(shoff + 192 + 24, shstrOff, Endian.little);
        bd.setUint64(shoff + 192 + 32, shstr.length, Endian.little);
        return buf;
      }

      // v1 has 14,000 .rela.dyn entries (~24,500 extracted refs) -> B_refs is ~245 KB (<= 256 KB, monolithic refsHash)
      // v2 has 20,000 .rela.dyn entries (first 14,000 identical to v1!) -> B_refs is ~350 KB (> 256 KB, chunked refsChunks)
      final elfV1 = buildElfWithRelaCount(14000);
      final elfV2 = buildElfWithRelaCount(20000);

      final dirV1 = Directory(p.join(tempDir.path, 'cross_v1'))
        ..createSync(recursive: true);
      final dirV2 = Directory(p.join(tempDir.path, 'cross_v2'))
        ..createSync(recursive: true);
      final targetDir = Directory(p.join(tempDir.path, 'cross_target'))
        ..createSync(recursive: true);

      const relPath = 'bin/cache/artifacts/engine/linux-x64/libflutter.so';
      File(p.join(dirV1.path, relPath))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(elfV1);
      File(p.join(dirV2.path, relPath))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(elfV2);
      File(p.join(targetDir.path, relPath))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(elfV1);

      final casV1 = CasPool(Directory(p.join(tempDir.path, 'cross_cas_v1')));
      final casV2 = CasPool(Directory(p.join(tempDir.path, 'cross_cas_v2')));
      final dbV1 = p.join(tempDir.path, 'cross_v1.db');
      final dbV2 = p.join(tempDir.path, 'cross_v2.db');

      await CiManifestBuilder(
        casPool: casV1,
      ).buildManifest(sourceDir: dirV1, version: '1.0.0', outputDbPath: dbV1);
      await CiManifestBuilder(
        casPool: casV2,
      ).buildManifest(sourceDir: dirV2, version: '2.0.0', outputDbPath: dbV2);

      final manifestV1 = ManifestConverter.load(dbV1);
      final manifestV2 = ManifestConverter.load(dbV2);
      final artV1 = manifestV1.artifacts.singleWhere((a) => a.path == relPath);
      final artV2 = manifestV2.artifacts.singleWhere((a) => a.path == relPath);
      expect(artV1.normalization!.refsChunks, isNull);
      expect(artV2.normalization!.refsChunks, isNotNull);
      expect(artV2.normalization!.refsChunks!.length, greaterThanOrEqualTo(3));

      // Compute FastCDC chunks of v1's B_refs to identify which of v2's refsChunks are shared with v1
      final splitV1 = ZucchiniRunner.splitInPlace(Uint8List.fromList(elfV1));
      final v1RefsChunkHashes = <String>{};
      for (final b in FastCDC.computeBoundaries(splitV1.refsBytes!)) {
        final slice = Uint8List.sublistView(splitV1.refsBytes!, b.$1, b.$2 + 1);
        final hex = xxh3_128(slice).toHex();
        v1RefsChunkHashes.add(hex);
        v1RefsChunkHashes.add('xxh128:$hex');
      }

      final sharedRefsChunks = artV2.normalization!.refsChunks!
          .where((rc) => v1RefsChunkHashes.contains(rc.hash))
          .toList();
      expect(
        sharedRefsChunks,
        isNotEmpty,
        reason: 'v1 (<=256 KB) and v2 (>256 KB) B_refs must share at least one FastCDC chunk in raw_bytes',
      );

      // Preload ONLY chunks of v2 that are NOT in v1's B_refs so ZeroCasEngine MUST recover sharedRefsChunks from local v1
      final preloaded = <String, Uint8List>{};
      for (final c in artV2.chunks!) {
        final bytes = casV2.getByHash(c.hash)!;
        preloaded[c.hash] = bytes;
      }
      for (final rc in artV2.normalization!.refsChunks!) {
        if (!v1RefsChunkHashes.contains(rc.hash)) {
          final bytes = casV2.getByHash(rc.hash)!;
          preloaded[rc.hash] = bytes;
        }
      }

      // Write FastPathCache for v1 so isClean passes in _buildLocalChunkIndex
      final fastCache = FastPathCache();
      fastCache.updateEntry(
        path: relPath,
        size: elfV1.length,
        xxh3Hex: artV1.finalHash.replaceFirst('xxh128:', ''),
        sha256: artV1.finalHash,
        mode: artV1.mode,
        refsHash: artV1.normalization!.refsHash,
      );
      fastCache.saveToFile(File(p.join(targetDir.path, '.fast_cache.fb')));

      final upgradeRes = await ZeroCasEngine().upgrade(
        targetDir: targetDir,
        sourceManifest: manifestV1,
        targetManifest: manifestV2,
        preloadedChunks: preloaded,
      );
      expect(upgradeRes.isSuccess, isTrue);
      expect(upgradeRes.downloadedChunks, equals(0));
      expect(
        File(p.join(targetDir.path, relPath)).readAsBytesSync(),
        equals(elfV2),
      );
    });

    test('20. ArchiveUtil.atomicRenameWithTombstone retries on transient FileSystemException with exponential backoff and falls back to .old_<pid>_<ts> tombstone when destination remains locked', () {
      // Case A: Transient Windows Defender lock on .tmp clears after 3 retries (5ms, 15ms, 45ms)
      final destA = File(p.join(tempDir.path, 'dart_a.exe'))
        ..writeAsStringSync('old dart_a');
      final tmpA = File(p.join(tempDir.path, '.dart_a.exe.tmp_100_200'))
        ..writeAsStringSync('new dart_a');

      final recordedSleepsA = <int>[];
      int attemptsA = 0;

      ArchiveUtil.atomicRenameWithTombstone(
        tmpA,
        destA,
        isWindowsOverride: true,
        sleepFn: (d) => recordedSleepsA.add(d.inMilliseconds),
        renameFn: (file, newPath) {
          attemptsA++;
          if (attemptsA <= 3) {
            throw PathAccessException(
              file.path,
              const OSError(
                'The process cannot access the file because it is being used by another process.',
                32, // ERROR_SHARING_VIOLATION
              ),
              'Cannot rename file',
            );
          }
          file.renameSync(newPath);
        },
      );

      expect(attemptsA, equals(4));
      expect(recordedSleepsA, equals([5, 15, 45]));
      expect(destA.existsSync(), isTrue);
      expect(destA.readAsStringSync(), equals('new dart_a'));
      expect(tmpA.existsSync(), isFalse);

      // Case B: Destination remains locked against overwrite across all 5 backoff steps
      // ([5, 15, 45, 100, 250] ms), triggering fallback relocation to .<name>.old_<pid>_<ts>
      final destB = File(p.join(tempDir.path, 'flutter_windows.dll'))
        ..writeAsStringSync('locked active dll v1');
      final tmpB = File(
        p.join(tempDir.path, '.flutter_windows.dll.tmp_100_300'),
      )..writeAsStringSync('updated dll v2');

      final recordedSleepsB = <int>[];
      String? relocatedTombstonePath;

      ArchiveUtil.atomicRenameWithTombstone(
        tmpB,
        destB,
        isWindowsOverride: true,
        sleepFn: (d) => recordedSleepsB.add(d.inMilliseconds),
        renameFn: (file, newPath) {
          // Direct overwrite of destB while destB still exists at destB.path fails
          if (file.path == tmpB.path &&
              newPath == destB.path &&
              File(destB.path).existsSync()) {
            throw PathAccessException(
              newPath,
              const OSError('Access is denied.', 5),
              'Cannot overwrite active binary',
            );
          }
          if (file.path == destB.path && newPath.contains('.old_')) {
            relocatedTombstonePath = newPath;
          }
          file.renameSync(newPath);
        },
        deleteFn: (file) {
          // Simulate active process still holding handle so tombstone cannot be deleted immediately
          throw PathAccessException(
            file.path,
            const OSError('Access is denied.', 5),
            'Cannot delete active tombstone',
          );
        },
      );

      expect(recordedSleepsB, equals([5, 15, 45, 100, 250]));
      expect(relocatedTombstonePath, isNotNull);
      expect(
        p.basename(relocatedTombstonePath!),
        matches(RegExp(r'^\.flutter_windows\.dll\.old_\d+_\d+$')),
      );
      expect(File(relocatedTombstonePath!).existsSync(), isTrue);
      expect(
        File(relocatedTombstonePath!).readAsStringSync(),
        equals('locked active dll v1'),
      );
      expect(destB.existsSync(), isTrue);
      expect(destB.readAsStringSync(), equals('updated dll v2'));
      expect(tmpB.existsSync(), isFalse);
    });

    test('21. ZeroCasEngine sweeps and removes stale .*.old_* and .*.tmp_* files during [Cleaning Up Obsolete Files]', () async {
      final sourceManifest = ManifestConverter.load(manifestDbV1.path);
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      late File lingeringOldTombstone;
      late File lingeringTmpStaging;
      bool injectedDuringCleanup = false;

      final result = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
        onStatus: (step, _) {
          if (step == 'cleanup' && !injectedDuringCleanup) {
            injectedDuringCleanup = true;
            lingeringOldTombstone =
                File(
                    p.join(
                      upgradeTargetDir.path,
                      'bin',
                      'cache',
                      'dart-sdk',
                      'bin',
                      '.dart.exe.old_4321_987654321',
                    ),
                  )
                  ..parent.createSync(recursive: true)
                  ..writeAsStringSync('orphaned windows tombstone');
            lingeringTmpStaging =
                File(
                    p.join(
                      upgradeTargetDir.path,
                      'bin',
                      'cache',
                      'dart-sdk',
                      'bin',
                      '.gen_snapshot.exe.tmp_4321_987654322',
                    ),
                  )
                  ..parent.createSync(recursive: true)
                  ..writeAsStringSync('orphaned staging tmp');
          }
        },
      );

      expect(result.isSuccess, isTrue);
      expect(injectedDuringCleanup, isTrue);
      expect(
        lingeringOldTombstone.existsSync(),
        isFalse,
        reason: 'Lingering .<name>.old_<pid>_<ts> tombstone must be swept during [Cleaning Up Obsolete Files]',
      );
      expect(
        lingeringTmpStaging.existsSync(),
        isFalse,
        reason: 'Lingering .<name>.tmp_<pid>_<ts> staging file must be swept during [Cleaning Up Obsolete Files]',
      );
    });

    test('22. ZeroCasEngine skips zucchini_split, zucchini_merge, and deflate_compress_member for unchanged archive members during point upgrades and enforces -O2 optimization in zucchini build config', () async {
      Uint8List buildSyntheticElf({
        required int skeletonSeed,
        required int displacementShift,
        required int relaEntries,
      }) {
        final textOff = 0x200;
        final textSize = 0x100;
        final relaOff = textOff + textSize;
        final relaSize = relaEntries * 24;
        final shstr = '\x00.text\x00.rela.dyn\x00.shstrtab\x00'.codeUnits;
        final shstrOff = relaOff + relaSize;
        final shoff = (shstrOff + shstr.length + 7) & ~7;
        final totalSize = shoff + 4 * 64;

        final buf = Uint8List(totalSize);
        final bd = ByteData.sublistView(buf);
        buf[0] = 0x7F;
        buf[1] = 0x45;
        buf[2] = 0x4C;
        buf[3] = 0x46;
        buf[4] = 2; // ELFCLASS64
        buf[5] = 1; // ELFDATA2LSB
        buf[6] = 1; // EV_CURRENT
        bd.setUint16(16, 3, Endian.little); // ET_DYN
        bd.setUint16(18, 62, Endian.little); // EM_X86_64
        bd.setUint32(20, 1, Endian.little);
        bd.setUint64(40, shoff, Endian.little);
        bd.setUint16(52, 64, Endian.little);
        bd.setUint16(58, 64, Endian.little);
        bd.setUint16(60, 4, Endian.little);
        bd.setUint16(62, 3, Endian.little);

        buf[textOff] = 0xE8;
        bd.setInt32(textOff + 1, 0x1B + displacementShift, Endian.little);

        int rng = skeletonSeed ^ 0x13579BDF;
        int nextWord() {
          rng ^= (rng << 13) & 0xFFFFFFFF;
          rng ^= (rng >> 17) & 0xFFFFFFFF;
          rng ^= (rng << 5) & 0xFFFFFFFF;
          return rng;
        }

        for (int i = 0; i < relaEntries; i++) {
          final off = relaOff + i * 24;
          bd.setUint32(off + 0, nextWord() | 1, Endian.little);
          bd.setUint32(off + 4, nextWord() | 1, Endian.little);
          bd.setUint64(off + 8, 8, Endian.little);
          bd.setUint32(
            off + 16,
            (nextWord() + displacementShift) | 1,
            Endian.little,
          );
          bd.setUint32(off + 20, nextWord() | 1, Endian.little);
        }

        buf.setRange(shstrOff, shstrOff + shstr.length, shstr);

        // [1] .text
        bd.setUint32(shoff + 64 + 0, 1, Endian.little);
        bd.setUint32(shoff + 64 + 4, 1, Endian.little);
        bd.setUint64(shoff + 64 + 8, 6, Endian.little);
        bd.setUint64(shoff + 64 + 16, textOff, Endian.little);
        bd.setUint64(shoff + 64 + 24, textOff, Endian.little);
        bd.setUint64(shoff + 64 + 32, textSize, Endian.little);
        // [2] .rela.dyn
        bd.setUint32(shoff + 128 + 0, 7, Endian.little);
        bd.setUint32(shoff + 128 + 4, 4, Endian.little);
        bd.setUint64(shoff + 128 + 8, 2, Endian.little);
        bd.setUint64(shoff + 128 + 16, relaOff, Endian.little);
        bd.setUint64(shoff + 128 + 24, relaOff, Endian.little);
        bd.setUint64(shoff + 128 + 32, relaSize, Endian.little);
        bd.setUint64(shoff + 128 + 56, 24, Endian.little);
        // [3] .shstrtab
        bd.setUint32(shoff + 192 + 0, 17, Endian.little);
        bd.setUint32(shoff + 192 + 4, 3, Endian.little);
        bd.setUint64(shoff + 192 + 24, shstrOff, Endian.little);
        bd.setUint64(shoff + 192 + 32, shstr.length, Endian.little);
        return buf;
      }

      // Unchanged third-party validation layer ELF and .class entry
      final vkValidationSo = buildSyntheticElf(
        skeletonSeed: 0xABCD01,
        displacementShift: 0x10,
        relaEntries: 2000,
      );
      final flutterClass = Uint8List.fromList(
        List<int>.generate(16384, (i) => (i * 31 + 7) & 0xFF),
      );
      // Changed libflutter.so between v1 and v2 (identical skeleton, shifted displacements)
      final libFlutterV1 = buildSyntheticElf(
        skeletonSeed: 0x1000,
        displacementShift: 0x20,
        relaEntries: 2500,
      );
      final libFlutterV2 = buildSyntheticElf(
        skeletonSeed: 0x1000,
        displacementShift: 0x40,
        relaEntries: 2500,
      );

      final jarV1Bytes = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(
          name: 'io/flutter/FlutterInjector.class',
          data: flutterClass,
          mode: 0x1A4,
        ),
        ArchiveEntry(
          name: 'lib/arm64-v8a/libVkLayer_khronos_validation.so',
          data: vkValidationSo,
          mode: 0x1ED,
        ),
        ArchiveEntry(
          name: 'lib/arm64-v8a/libflutter.so',
          data: libFlutterV1,
          mode: 0x1ED,
        ),
      ], level: 9);

      final jarV2Bytes = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(
          name: 'io/flutter/FlutterInjector.class',
          data: flutterClass,
          mode: 0x1A4,
        ),
        ArchiveEntry(
          name: 'lib/arm64-v8a/libVkLayer_khronos_validation.so',
          data: vkValidationSo,
          mode: 0x1ED,
        ),
        ArchiveEntry(
          name: 'lib/arm64-v8a/libflutter.so',
          data: libFlutterV2,
          mode: 0x1ED,
        ),
      ], level: 9);

      final dirV1 = Directory(p.join(tempDir.path, 'jar_v1'))
        ..createSync(recursive: true);
      final dirV2 = Directory(p.join(tempDir.path, 'jar_v2'))
        ..createSync(recursive: true);
      final targetDir = Directory(p.join(tempDir.path, 'jar_target'))
        ..createSync(recursive: true);

      const jarRelPath = 'bin/cache/artifacts/engine/android-arm64/flutter.jar';
      File(p.join(dirV1.path, jarRelPath))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(jarV1Bytes);
      File(p.join(dirV2.path, jarRelPath))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(jarV2Bytes);

      final casV1 = CasPool(Directory(p.join(tempDir.path, 'jar_cas_v1')));
      final casV2 = CasPool(Directory(p.join(tempDir.path, 'jar_cas_v2')));
      final dbV1 = p.join(tempDir.path, 'jar_v1.db');
      final dbV2 = p.join(tempDir.path, 'jar_v2.db');
      final packV1 = File(p.join(tempDir.path, 'jar_v1.pack'));
      final packV2 = File(p.join(tempDir.path, 'jar_v2.pack'));

      await CiManifestBuilder(casPool: casV1).buildManifest(
        sourceDir: dirV1,
        version: '3.47.4',
        outputDbPath: dbV1,
        outputPackPath: packV1.path,
      );
      await CiManifestBuilder(casPool: casV2).buildManifest(
        sourceDir: dirV2,
        version: '3.47.5',
        outputDbPath: dbV2,
        outputPackPath: packV2.path,
      );

      final manifestV1 = ManifestConverter.load(dbV1);
      final manifestV2 = ManifestConverter.load(dbV2);

      // 1. Fresh install v1 into targetDir
      final installRes = await ZeroCasEngine().upgrade(
        targetDir: targetDir,
        targetManifest: manifestV1,
        localPackFile: packV1,
        allowArchiveSizeMismatch: false,
      );
      expect(installRes.isSuccess, isTrue, reason: '${installRes.errors}');

      // 2. Point upgrade v1 -> v2 with TraceRecorder
      final tracer = TraceRecorder();
      final upgradeRes = await ZeroCasEngine(tracer: tracer).upgrade(
        targetDir: targetDir,
        sourceManifest: manifestV1,
        targetManifest: manifestV2,
        localPackFile: packV2,
        allowArchiveSizeMismatch: false,
      );
      expect(upgradeRes.isSuccess, isTrue, reason: '${upgradeRes.errors}');
      expect(
        File(p.join(targetDir.path, jarRelPath)).readAsBytesSync(),
        equals(jarV2Bytes),
      );

      final splitMembers = tracer.events
          .where((e) => e.name == 'zucchini_split_member_index')
          .map((e) => e.args?['member'] as String?)
          .whereType<String>()
          .toList();
      final mergedMembers = tracer.events
          .where((e) => e.name == 'zucchini_merge')
          .map((e) => e.args?['path'] as String?)
          .whereType<String>()
          .toList();
      final deflatedMembers = tracer.events
          .where((e) => e.name == 'deflate_compress_member')
          .map((e) => e.args?['member'] as String?)
          .whereType<String>()
          .toList();

      // Unchanged archive members must NOT be zucchini-split during indexing
      expect(
        splitMembers,
        isNot(contains('lib/arm64-v8a/libVkLayer_khronos_validation.so')),
        reason: 'Unchanged archive binary libVkLayer_khronos_validation.so must not run zucchini_split_member_index during [Building Chunk Slicing Index]',
      );
      expect(
        splitMembers,
        contains('lib/arm64-v8a/libflutter.so'),
        reason: 'Changed archive binary libflutter.so must still be indexed for local skeleton reuse',
      );

      // Unchanged archive members must NOT be zucchini-merged or level-9 re-deflated during assembly
      expect(
        mergedMembers.any(
          (p) => p.contains('libVkLayer_khronos_validation.so'),
        ),
        isFalse,
        reason: 'Unchanged archive binary libVkLayer_khronos_validation.so must not run zucchini_merge during [Assembling Files]',
      );
      expect(
        deflatedMembers,
        equals(['lib/arm64-v8a/libflutter.so']),
        reason: 'Only changed archive members should run deflate_compress_member; unchanged members must reuse precompressed streams from local archive',
      );

      // Verify zucchini/BUILD.bazel enforces -O2 optimization so bazel build never produces -O0 libzucchini
      final zucchiniBuildFile = File(
        p.join(Directory.current.path, '..', 'zucchini', 'BUILD.bazel'),
      );
      if (zucchiniBuildFile.existsSync()) {
        final buildContent = zucchiniBuildFile.readAsStringSync();
        expect(
          buildContent,
          contains('-O2'),
          reason: 'zucchini/BUILD.bazel must specify -O2 in copts so libzucchini.so is never compiled unoptimized (-O0)',
        );
      }
    });

    test('23. ZeroCasEngine obsolete symlink removal never chmods external symlink target and _sweepStaleTempFiles spares non-suffix .tmp_ files', () async {
      final sourceManifest = ManifestConverter.load(manifestDbV1.path);
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine();

      final externalReadOnlyTarget = File(
        p.join(tempDir.path, 'external_readonly_secret.txt'),
      )..writeAsStringSync('immutable external secret');
      if (!Platform.isWindows) {
        PosixFfi.chmod(externalReadOnlyTarget.path, 0x124); // 0444 read-only
      }

      final obsoleteLinkPath = p.join(
        upgradeTargetDir.path,
        'bin',
        'obsolete_external_link',
      );
      Link(obsoleteLinkPath).createSync(externalReadOnlyTarget.path);

      final normalTmpNamedFile =
          File(
              p.join(
                upgradeTargetDir.path,
                'bin',
                'cache',
                'app.tmp_config.json',
              ),
            )
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('{"keep":true}');

      final tmpHash =
          'xxh128:${xxh3_128(Uint8List.fromList(utf8.encode('{"keep":true}'))).toHex()}';
      final sourceWithLink = ReleaseManifest(
        releaseId: sourceManifest.releaseId,
        totalUncompressedSize: sourceManifest.totalUncompressedSize,
        artifacts: [
          ...sourceManifest.artifacts,
          ManifestArtifact(
            path: 'bin/obsolete_external_link',
            routingType: 'symlink',
            finalHash: externalReadOnlyTarget.path,
            finalSize: externalReadOnlyTarget.path.length,
          ),
          ManifestArtifact(
            path: 'bin/cache/app.tmp_config.json',
            routingType: 'blob',
            finalHash: tmpHash,
            finalSize: 13,
          ),
        ],
      );
      final targetWithNormalTmpFile = ReleaseManifest(
        releaseId: targetManifest.releaseId,
        totalUncompressedSize: targetManifest.totalUncompressedSize,
        infoBlock: targetManifest.infoBlock,
        dictHash: targetManifest.dictHash,
        dictOffset: targetManifest.dictOffset,
        dictLength: targetManifest.dictLength,
        artifacts: [
          ...targetManifest.artifacts,
          ManifestArtifact(
            path: 'bin/cache/app.tmp_config.json',
            routingType: 'blob',
            finalHash: tmpHash,
            finalSize: 13,
            blob: BlobMetadata(
              compressedSize: 13,
              compressionAlgorithm: 'zstd',
              blobHash: tmpHash,
              blobUrl: 'cas/$tmpHash',
            ),
          ),
        ],
      );

      final res = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceWithLink,
        targetManifest: targetWithNormalTmpFile,
        localPackFile: packFileV2,
        allowArchiveSizeMismatch: true,
      );

      expect(res.isSuccess, isTrue, reason: '${res.errors}');
      expect(
        FileSystemEntity.typeSync(obsoleteLinkPath, followLinks: false),
        equals(FileSystemEntityType.notFound),
        reason: 'Obsolete symlink must be unlinked',
      );
      expect(externalReadOnlyTarget.existsSync(), isTrue);
      if (!Platform.isWindows) {
        final mode = externalReadOnlyTarget.statSync().mode & 0x1FF;
        expect(
          mode,
          equals(0x124),
          reason:
              'Obsolete symlink removal must never chmod the symlink target',
        );
      }
      expect(
        normalTmpNamedFile.existsSync(),
        isTrue,
        reason: 'Files containing .tmp_ in the middle of the name must not be swept as stale temp files',
      );
    });

    test('24. ZeroCasEngine Step 6A corrupt local packfile entry falls back to Step 6B serverUrl instead of injecting unverified bytes', () async {
      final sourceManifest = ManifestConverter.load(manifestDbV1.path);
      final targetManifest = ManifestConverter.load(manifestDbV2.path);

      // Set up a PackServer serving the valid packFileV2
      final serverRoot = Directory(p.join(tempDir.path, 'fallback_server'))
        ..createSync(recursive: true);
      final serverPacksDir = Directory(p.join(serverRoot.path, 'packs'))
        ..createSync(recursive: true);
      packFileV2.copySync(
        p.join(serverPacksDir.path, '${targetManifest.releaseId}.pack'),
      );
      final packServer = PackServer(rootDir: serverRoot);
      await packServer.start();
      addTearDown(() async => packServer.stop());

      // Create a corrupted copy of packFileV2 where the payload bytes after the header are zeroed out
      final corruptPackFile = File(p.join(tempDir.path, 'corrupt_v2.pack'));
      final corruptBytes = Uint8List.fromList(packFileV2.readAsBytesSync());
      for (int i = corruptBytes.length - 512; i < corruptBytes.length; i++) {
        if (i >= 64) corruptBytes[i] ^= 0xFF;
      }
      corruptPackFile.writeAsBytesSync(corruptBytes, flush: true);

      final res = await ZeroCasEngine().upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        localPackFile: corruptPackFile,
        serverUrl: Uri.parse('http://127.0.0.1:${packServer.port}'),
        allowArchiveSizeMismatch: true,
      );

      expect(
        res.isSuccess,
        isTrue,
        reason:
            'Corrupt local pack entries must fall through to serverUrl and complete upgrade cleanly: ${res.errors}',
      );
      expect(res.downloadedChunks, greaterThan(0));
    });

    test('25. FlutterProfile declarative upgrade_lock_files acquires .flutter_patch.lock and bin/cache/lockfile with FileMode.append and preserves lockfile inodes across cleanup and unlock', () async {
      expect(
        ProjectProfile.flutter.clientHooks.upgradeLockFiles,
        equals(const ['.flutter_patch.lock', 'bin/cache/lockfile']),
      );
      expect(
        ProjectProfile.flutter.clientHooks.upgradeLockFileSet,
        equals(const {'.flutter_patch.lock', 'bin/cache/lockfile'}),
      );

      // Verify non-canonical lockfile paths in YAML are normalized via p.posix.normalize.
      final customYamlProfile = YamlProjectProfile.fromYamlString('''
id: lock_norm_test
paths:
  upgrade_lock_files:
    - ./bin//cache/lockfile/
    - .flutter_patch.lock
''');
      expect(
        customYamlProfile.clientHooks.upgradeLockFileSet,
        equals(const {'bin/cache/lockfile', '.flutter_patch.lock'}),
      );

      // Verify a pre-existing symlink at .flutter_patch.lock is unlinked before locking so external target is untouched.
      final externalTarget = File(
        p.join(tempDir.path, 'external_lock_target.txt'),
      )..writeAsStringSync('external-untouched');
      final patchLockPath = p.join(
        upgradeTargetDir.path,
        '.flutter_patch.lock',
      );
      Link(patchLockPath).createSync(externalTarget.path);
      final patchLockFile = File(patchLockPath);
      final flutterToolsLockFile =
          File(p.join(upgradeTargetDir.path, 'bin', 'cache', 'lockfile'))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('flutter-tools-existing-lock-content');
      final obsoleteCacheFile = File(
        p.join(upgradeTargetDir.path, 'bin', 'cache', 'obsolete_orphan.bin'),
      )..writeAsStringSync('delete-me');

      final sourceManifest = ManifestConverter.load(manifestDbV1.path);
      final targetManifest = ManifestConverter.load(manifestDbV2.path);
      final engine = ZeroCasEngine(profile: ProjectProfile.flutter);

      // Helper script run in a child process to test cross-process fcntl/LockFileEx contention on the exact file inode.
      final probeScript = File(p.join(tempDir.path, 'probe_lock.dart'))
        ..writeAsStringSync('''
import 'dart:io';
void main(List<String> args) {
  final file = File(args.first);
  final raf = file.openSync(mode: FileMode.append);
  try {
    raf.lockSync(FileLock.exclusive);
    raf.unlockSync();
    exit(0);
  } on FileSystemException {
    exit(42);
  } finally {
    raf.closeSync();
  }
}
''');

      var checkedMidUpgradeLocks = false;
      final res = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        profile: ProjectProfile.flutter,
        allowArchiveSizeMismatch: true,
        onStatus: (step, _) {
          if (step == 'stat_scan' && !checkedMidUpgradeLocks) {
            checkedMidUpgradeLocks = true;
            // .flutter_patch.lock symlink must have been unlinked and replaced with a regular file.
            expect(FileSystemEntity.isLinkSync(patchLockFile.path), isFalse);
            expect(
              externalTarget.readAsStringSync(),
              equals('external-untouched'),
            );
            // bin/cache/lockfile must retain its pre-existing byte length (opened with FileMode.append, never truncated).
            // Note: use stat/lengthSync here rather than readAsStringSync in the same process because POSIX fcntl
            // locks are per-(pid, inode) and closing any fd for that inode in the same process would release the lock.
            expect(
              flutterToolsLockFile.lengthSync(),
              equals('flutter-tools-existing-lock-content'.length),
            );

            // Both .flutter_patch.lock and bin/cache/lockfile must be exclusively locked during upgrade().
            final probePatchLock = Process.runSync(
              Platform.resolvedExecutable,
              [probeScript.path, patchLockFile.path],
            );
            expect(
              probePatchLock.exitCode,
              equals(42),
              reason: '.flutter_patch.lock must hold an exclusive lock during upgrade()',
            );

            final probeToolsLock = Process.runSync(
              Platform.resolvedExecutable,
              [probeScript.path, flutterToolsLockFile.path],
            );
            expect(
              probeToolsLock.exitCode,
              equals(42),
              reason: 'bin/cache/lockfile must hold an exclusive lock during upgrade()',
            );
          }
        },
      );

      expect(res.isSuccess, isTrue, reason: 'Upgrade failed: ${res.errors}');
      expect(checkedMidUpgradeLocks, isTrue);

      // Obsolete files in bin/cache are still pruned normally.
      expect(obsoleteCacheFile.existsSync(), isFalse);

      // Neither .flutter_patch.lock nor bin/cache/lockfile may be unlinked during cleanup or _releaseUpgradeLock.
      expect(patchLockFile.existsSync(), isTrue);
      expect(FileSystemEntity.isLinkSync(patchLockFile.path), isFalse);
      expect(flutterToolsLockFile.existsSync(), isTrue);
      expect(
        flutterToolsLockFile.readAsStringSync(),
        equals('flutter-tools-existing-lock-content'),
      );

      // Verify executeGeneratedArtifactRule sets FLUTTER_ALREADY_LOCKED=true so warmup subprocesses do not self-deadlock.
      final envOutRel = 'bin/cache/env_check.out';
      final envRule = YamlGeneratedArtifactRule(
        name: 'check_flutter_already_locked_env',
        outputPath: envOutRel,
        run: 'printf "%s" "\$FLUTTER_ALREADY_LOCKED" > "\$PACHUNK_OUTPUT_PATH"',
        runWindows: 'Set-Content -Path \$env:PACHUNK_OUTPUT_PATH -Value \$env:FLUTTER_ALREADY_LOCKED -NoNewline',
      );
      final warmed = await YamlClientHooks.executeGeneratedArtifactRule(
        rule: envRule,
        targetDir: upgradeTargetDir,
      );
      expect(warmed, isTrue);
      expect(
        File(p.join(upgradeTargetDir.path, envOutRel))
            .readAsStringSync()
            .trim(),
        equals('true'),
      );

      // Holding an exclusive lock on the preserved bin/cache/lockfile in another handle must contend on the exact same file.
      final holdScript = File(p.join(tempDir.path, 'hold_lock.dart'))
        ..writeAsStringSync('''
import 'dart:io';
Future<void> main(List<String> args) async {
  final raf = File(args.first).openSync(mode: FileMode.append);
  raf.lockSync(FileLock.exclusive);
  stdout.writeln('LOCKED');
  await stdout.flush();
  await stdin.first;
  raf.unlockSync();
  raf.closeSync();
}
''');
      final externalHolder = await Process.start(Platform.resolvedExecutable, [
        holdScript.path,
        flutterToolsLockFile.path,
      ]);
      try {
        final readyLine = await externalHolder.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
        expect(readyLine, equals('LOCKED'));

        // Attempting ZeroCasEngine.upgrade while bin/cache/lockfile is exclusively held by externalHolder throws FileSystemException.
        await expectLater(
          () => engine.upgrade(
            targetDir: upgradeTargetDir,
            sourceManifest: targetManifest,
            targetManifest: targetManifest,
            localPackFile: packFileV2,
            profile: ProjectProfile.flutter,
            allowArchiveSizeMismatch: true,
          ),
          throwsA(isA<FileSystemException>()),
        );
      } finally {
        externalHolder.stdin.writeln('RELEASE');
        await externalHolder.exitCode;
      }
    });

    test('26. TamperPolicy.keep (--on-tamper=keep) preserves locally modified files, symlinks, obsolete modified files, and newly introduced paths while persisting source manifest entries', () async {
      final baseSourceManifest = ManifestConverter.load(manifestDbV1.path);
      final baseTargetManifest = ManifestConverter.load(manifestDbV2.path);

      // 1. Tamper with a file that ALSO changes between v1 and v2 (flutter_tools.snapshot)
      const changedRelPath = 'bin/cache/flutter_tools.snapshot';
      final changedFile = File(p.join(upgradeTargetDir.path, changedRelPath));
      final changedOrigBytes = changedFile.readAsBytesSync();
      final changedTamperedBytes = Uint8List.fromList(changedOrigBytes);
      changedTamperedBytes[0] ^= 0xFF;
      changedTamperedBytes[1] ^= 0xAA;
      changedFile.writeAsBytesSync(changedTamperedBytes, flush: true);

      // 2. Tamper with a file that is UNCHANGED between v1 and v2 (colors.dart)
      const unchangedRelPath = 'packages/flutter/lib/src/material/colors.dart';
      final unchangedFile = File(
        p.join(upgradeTargetDir.path, unchangedRelPath),
      );
      final unchangedTamperedBytes = Uint8List.fromList([
        ...unchangedFile.readAsBytesSync(),
        ...utf8.encode('\n// User local modification\n'),
      ]);
      unchangedFile.writeAsBytesSync(unchangedTamperedBytes, flush: true);

      // 3. Tamper with a symlink and an obsolete v1 file, and pre-create a user file at a newly introduced v2 path
      const symlinkRelPath = 'bin/custom_tool_link';
      final linkOnDisk = Link(p.join(upgradeTargetDir.path, symlinkRelPath))
        ..parent.createSync(recursive: true)
        ..createSync('user_custom_target');

      const obsoleteModifiedRelPath = 'bin/cache/obsolete_user_edited.txt';
      final v1ObsoleteCleanBytes = Uint8List.fromList(utf8.encode('v1 clean'));
      final v1ObsoleteHash = 'xxh128:${xxh3_128(v1ObsoleteCleanBytes).toHex()}';
      final obsoleteModifiedFile =
          File(p.join(upgradeTargetDir.path, obsoleteModifiedRelPath))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('user edited obsolete file');

      const newInV2RelPath = 'bin/cache/flutter_tools_clean_copy.snapshot';
      const userCreatedNewPathRel = 'bin/cache/user_preexisting_at_new_v2.txt';
      final userPreexistingFile =
          File(p.join(upgradeTargetDir.path, userCreatedNewPathRel))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('user preexisting content');

      final sourceSnapshotArt = baseSourceManifest.artifacts.firstWhere(
        (a) => a.path == changedRelPath,
      );
      final targetSnapshotArt = baseTargetManifest.artifacts.firstWhere(
        (a) => a.path == changedRelPath,
      );

      final sourceManifest = ReleaseManifest(
        manifestVersion: baseSourceManifest.manifestVersion,
        releaseId: baseSourceManifest.releaseId,
        totalUncompressedSize: baseSourceManifest.totalUncompressedSize,
        artifacts: [
          ...baseSourceManifest.artifacts,
          ManifestArtifact(
            path: symlinkRelPath,
            routingType: 'symlink',
            finalSize: 'v1_link_target'.length,
            finalHash: 'symlink:v1_link_target',
          ),
          ManifestArtifact(
            path: obsoleteModifiedRelPath,
            routingType: 'blob',
            finalSize: v1ObsoleteCleanBytes.length,
            finalHash: v1ObsoleteHash,
          ),
        ],
        dictHash: baseSourceManifest.dictHash,
        dictSize: baseSourceManifest.dictSize,
        dictOffset: baseSourceManifest.dictOffset,
        dictLength: baseSourceManifest.dictLength,
        packUrl: baseSourceManifest.packUrl,
        engineRevision: baseSourceManifest.engineRevision,
        upstreamArtifacts: baseSourceManifest.upstreamArtifacts,
        sourcePackages: baseSourceManifest.sourcePackages,
        infoBlock: baseSourceManifest.infoBlock,
      );

      final targetManifest = ReleaseManifest(
        manifestVersion: baseTargetManifest.manifestVersion,
        releaseId: baseTargetManifest.releaseId,
        totalUncompressedSize:
            baseTargetManifest.totalUncompressedSize +
            targetSnapshotArt.finalSize,
        artifacts: [
          ...baseTargetManifest.artifacts,
          targetSnapshotArt.copyWith(path: newInV2RelPath),
          targetSnapshotArt.copyWith(path: userCreatedNewPathRel),
          ManifestArtifact(
            path: symlinkRelPath,
            routingType: 'symlink',
            finalSize: 'v2_link_target'.length,
            finalHash: 'symlink:v2_link_target',
          ),
        ],
        dictHash: baseTargetManifest.dictHash,
        dictSize: baseTargetManifest.dictSize,
        dictOffset: baseTargetManifest.dictOffset,
        dictLength: baseTargetManifest.dictLength,
        packUrl: baseTargetManifest.packUrl,
        engineRevision: baseTargetManifest.engineRevision,
        upstreamArtifacts: baseTargetManifest.upstreamArtifacts,
        sourcePackages: baseTargetManifest.sourcePackages,
        infoBlock: baseTargetManifest.infoBlock,
      );

      final engine = ZeroCasEngine();
      final result = await engine.upgrade(
        targetDir: upgradeTargetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        localPackFile: packFileV2,
        tamperPolicy: TamperPolicy.keep,
        allowArchiveSizeMismatch: true,
      );

      expect(
        result.isSuccess,
        isTrue,
        reason: 'Upgrade with TamperPolicy.keep failed: ${result.errors}',
      );
      for (final keptDiskPath in [
        changedFile.path,
        unchangedFile.path,
        linkOnDisk.path,
        obsoleteModifiedFile.path,
        userPreexistingFile.path,
      ]) {
        expect(
          result.warnings.any(
            (w) =>
                w.contains(keptDiskPath) &&
                w.contains('keeping local modifications (--on-tamper=keep)'),
          ),
          isTrue,
          reason:
              'Expected --on-tamper=keep warning for $keptDiskPath, got: ${result.warnings}',
        );
      }
      expect(
        result.warnings.any(
          (w) => w.contains('fetching clean chunk delta from CDN'),
        ),
        isFalse,
        reason:
            'Must not emit duplicate fetching clean chunk delta from CDN warning for kept files: ${result.warnings}',
      );

      // Verify all tampered entities on disk retained the user's local modifications
      expect(changedFile.readAsBytesSync(), equals(changedTamperedBytes));
      expect(unchangedFile.readAsBytesSync(), equals(unchangedTamperedBytes));
      expect(linkOnDisk.targetSync(), equals('user_custom_target'));
      expect(
        obsoleteModifiedFile.readAsStringSync(),
        equals('user edited obsolete file'),
      );
      expect(
        userPreexistingFile.readAsStringSync(),
        equals('user preexisting content'),
      );

      // Verify persisted .version_manifest.fb.zst retains the v1 source artifact metadata for tamperedKeptPaths
      final persistedFbZst = File(
        p.join(upgradeTargetDir.path, '.version_manifest.fb.zst'),
      );
      final persistedManifest = ManifestFlatBuffer.deserialize(
        TriPathDispatcher.decompressZstd(persistedFbZst.readAsBytesSync()),
      );
      final persistedSnapshotArt = persistedManifest.artifacts.firstWhere(
        (a) => a.path == changedRelPath,
      );
      expect(
        persistedSnapshotArt.finalHash,
        equals(sourceSnapshotArt.finalHash),
        reason: 'Persisted manifest must retain source (v1) artifact entry for tamperedKeptPaths',
      );

      // Verify the artifact sharing chunks with the tampered file assembled cleanly to v2 without corruption
      final expectedV2SnapshotBytes = File(
        p.join(sdkV2Dir.path, changedRelPath),
      ).readAsBytesSync();
      final copyFile = File(p.join(upgradeTargetDir.path, newInV2RelPath));
      expect(copyFile.existsSync(), isTrue);
      expect(copyFile.readAsBytesSync(), equals(expectedV2SnapshotBytes));

      // Verify all other non-tampered files upgraded to v2 bit-exactly
      for (final entity in sdkV2Dir.listSync(recursive: true)) {
        if (entity is File) {
          final rel = p.relative(entity.path, from: sdkV2Dir.path);
          if (p.basename(rel).startsWith('.')) continue;
          if (rel == changedRelPath || rel == unchangedRelPath) continue;
          final installedFile = File(p.join(upgradeTargetDir.path, rel));
          expect(
            installedFile.existsSync(),
            isTrue,
            reason: 'Missing installed file: $rel',
          );
          if (!rel.endsWith('.jar') && !rel.endsWith('.zip')) {
            expect(
              TriPathDispatcher.computeSha256File(installedFile.path),
              equals(TriPathDispatcher.computeSha256File(entity.path)),
              reason: 'File content mismatch on $rel',
            );
          }
        }
      }
    });

    test('27. Unverified tampered CDC source donor slice (isClean: false) does not shadow clean archive or sibling donor in _isHashSatisfied', () async {
      final chunkBytes = Uint8List.fromList(
        List<int>.generate(16384, (i) => (i * 37 + 11) & 0xFF),
      );
      final chunkHash = 'xxh128:${xxh3_128(chunkBytes).toHex()}';
      final chunkSha256 = TriPathDispatcher.computeSha256(chunkBytes);

      final jarBytes = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(
          name: 'classes/SharedDonor.class',
          data: chunkBytes,
          mode: 0x1A4,
        ),
      ], level: 9);
      final jarSha256 = TriPathDispatcher.computeSha256(jarBytes);

      final donorDir = Directory(p.join(tempDir.path, 'shadow_target'))
        ..createSync(recursive: true);

      // First source donor is a CDC file that is TAMPERED on disk
      const tamperedCdcRel = 'bin/cache/a_tampered_donor.bin';
      final tamperedOnDisk = Uint8List.fromList(chunkBytes)..[0] ^= 0xFF;
      File(p.join(donorDir.path, tamperedCdcRel))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(tamperedOnDisk, flush: true);

      // Second source donor is a CLEAN archive containing the exact same chunk
      const cleanJarRel = 'bin/cache/artifacts/engine/android-arm64/clean.jar';
      File(p.join(donorDir.path, cleanJarRel))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(jarBytes, flush: true);

      const targetConsumerRel = 'bin/cache/consumer_v2.bin';
      final sourceManifest = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: chunkBytes.length + jarBytes.length,
        artifacts: [
          ManifestArtifact(
            path: tamperedCdcRel,
            routingType: 'cdc',
            finalSize: chunkBytes.length,
            finalHash: chunkSha256,
            chunks: [ManifestChunk(hash: chunkHash, size: chunkBytes.length)],
          ),
          ManifestArtifact(
            path: cleanJarRel,
            routingType: 'archive',
            finalSize: jarBytes.length,
            finalHash: jarSha256,
          ),
          ManifestArtifact(
            path: '$cleanJarRel\x1Fclasses/SharedDonor.class',
            routingType: 'cdc',
            finalSize: chunkBytes.length,
            finalHash: chunkHash,
            chunks: [ManifestChunk(hash: chunkHash, size: chunkBytes.length)],
          ),
        ],
      );

      final targetManifest = ReleaseManifest(
        releaseId: '2.0.0',
        totalUncompressedSize: chunkBytes.length + jarBytes.length,
        artifacts: [
          ManifestArtifact(
            path: cleanJarRel,
            routingType: 'archive',
            finalSize: jarBytes.length,
            finalHash: jarSha256,
          ),
          ManifestArtifact(
            path: '$cleanJarRel\x1Fclasses/SharedDonor.class',
            routingType: 'cdc',
            finalSize: chunkBytes.length,
            finalHash: chunkHash,
            chunks: [ManifestChunk(hash: chunkHash, size: chunkBytes.length)],
          ),
          ManifestArtifact(
            path: targetConsumerRel,
            routingType: 'cdc',
            finalSize: chunkBytes.length,
            finalHash: chunkSha256,
            chunks: [ManifestChunk(hash: chunkHash, size: chunkBytes.length)],
          ),
        ],
      );

      // Run upgrade with NO localPackFile and NO serverUrl: must harvest chunkBytes from clean.jar
      final res = await ZeroCasEngine().upgrade(
        targetDir: donorDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        tamperPolicy: TamperPolicy.keep,
        allowArchiveSizeMismatch: true,
      );

      expect(
        res.isSuccess,
        isTrue,
        reason:
            'Tampered CDC donor (isClean: false) must not shadow clean archive donor in _isHashSatisfied: ${res.errors}',
      );
      expect(res.downloadedChunks, equals(0));
      expect(
        File(p.join(donorDir.path, targetConsumerRel)).readAsBytesSync(),
        equals(chunkBytes),
      );
    });

    test('28. In-place upgrade seamlessly handles target release manifest formatted as sharded multi-frame .fb.zst', () async {
      final upgradeDir = Directory(p.join(tempDir.path, 'upgrade_sharded_test'))
        ..createSync(recursive: true);

      final chunkBytes = Uint8List.fromList(
        List.generate(2000, (i) => (i * 3) & 0xFF),
      );
      final chunkHash = 'xxh128:${xxh3_128(chunkBytes).toHex()}';
      final fileSha256 =
          'sha256:4b26ff54066fd29f3bebd2a90efb58cfd2a7d6bb6c5166be241438d381a48e87';

      final filePath = 'lib/tool.dart';
      File(p.join(upgradeDir.path, filePath))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(chunkBytes);

      final targetManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '4.0.0',
        engineRevision: 'eng400',
        totalUncompressedSize: chunkBytes.length,
        artifacts: [
          ManifestArtifact(
            path: filePath,
            routingType: 'cdc',
            finalSize: chunkBytes.length,
            finalHash: fileSha256,
            chunks: [ManifestChunk(hash: chunkHash, size: chunkBytes.length)],
          ),
        ],
      );

      final shardedFile = File(
        p.join(upgradeDir.path, '.version_manifest.fb.zst'),
      );
      ManifestConverter.save(targetManifest, shardedFile.path, sharded: true);

      expect(
        ShardedManifestCodec.isSkippablePmsiFrame(
          shardedFile.readAsBytesSync(),
        ),
        isTrue,
      );

      final loadedTarget = ManifestConverter.load(shardedFile.path);
      expect(loadedTarget.releaseId, equals('4.0.0'));

      final res = await ZeroCasEngine().upgrade(
        targetDir: upgradeDir,
        sourceManifest: null,
        targetManifest: loadedTarget,
      );

      expect(res.isSuccess, isTrue, reason: 'Upgrade failed: ${res.errors}');
      expect(res.preservedFiles, equals(1));
      expect(res.downloadedChunks, equals(0));
    });
  });
}
