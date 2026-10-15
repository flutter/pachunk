import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/profiles/flutter/flutter_profile.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:pachunk/src/ffi/posix_ffi.dart';
import 'package:pachunk/tri_path_dispatcher.dart';

void main() {
  group('Compressed Manifest & Snapshot Normalization Tests', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('comp_manifest_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('1. Normalized FlatBuffer Schema v2 (FPM2) Deduplicates Chunks & Preserves Offsets', () {
      final sharedChunk1 = ManifestChunk(
        hash: 'xxh128:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        size: 4096,
        packOffset: 1024,
        packLength: 512,
      );
      final sharedChunk2 = ManifestChunk(
        hash: 'xxh128:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        size: 8192,
        packOffset: 1536,
        packLength: 1024,
      );
      final uniqueChunk = ManifestChunk(
        hash: 'xxh128:cccccccccccccccccccccccccccccccc',
        size: 2048,
        packOffset: 2560,
        packLength: 256,
      );

      final artifact1 = ManifestArtifact(
        path: 'bin/cache/file1.bin',
        routingType: 'cdc',
        finalSize: 12288,
        finalHash: 'sha256:11111111111111111111111111111111',
        mode: 420,
        chunks: [sharedChunk1, sharedChunk2],
      );

      final artifact2 = ManifestArtifact(
        path: 'bin/cache/file2.bin',
        routingType: 'cdc',
        finalSize: 14336,
        finalHash: 'sha256:22222222222222222222222222222222',
        mode: 420,
        chunks: [sharedChunk1, sharedChunk2, uniqueChunk],
      );

      final manifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.44.10',
        totalUncompressedSize: 26624,
        artifacts: [artifact1, artifact2],
      );

      final fbBytes = ManifestFlatBuffer.serialize(manifest);
      expect(fbBytes.length, greaterThan(0));

      // Magic file identifier check ("FPM2" at offset 4..8)
      final magic = String.fromCharCodes(fbBytes.sublist(4, 8));
      expect(magic, equals('FPM2'));

      // Deserialization roundtrip
      final restored = ManifestFlatBuffer.deserialize(fbBytes);
      expect(restored.manifestVersion, equals('2.0'));
      expect(restored.releaseId, equals('3.44.10'));
      expect(restored.artifacts.length, equals(2));

      final rArt1 = restored.artifacts[0];
      final rArt2 = restored.artifacts[1];

      expect(rArt1.chunks?.length, equals(2));
      expect(
        rArt1.chunks?[0].hash,
        equals('xxh128:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),
      );
      expect(rArt1.chunks?[0].size, equals(4096));
      expect(rArt1.chunks?[0].packOffset, equals(1024));
      expect(rArt1.chunks?[0].packLength, equals(512));

      expect(rArt2.chunks?.length, equals(3));
      expect(
        rArt2.chunks?[0].hash,
        equals('xxh128:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),
      );
      expect(
        rArt2.chunks?[1].hash,
        equals('xxh128:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'),
      );
      expect(
        rArt2.chunks?[2].hash,
        equals('xxh128:cccccccccccccccccccccccccccccccc'),
      );
      expect(rArt2.chunks?[2].packOffset, equals(2560));
      expect(rArt2.chunks?[2].packLength, equals(256));
    });

    test(
      '2. Pre-Compressed Manifests (.fb.zst) Roundtrip & Transparent Loading',
      () {
        final artifact = ManifestArtifact(
          path: 'bin/cache/engine.stamp',
          routingType: 'cdc',
          finalSize: 1024,
          finalHash: 'sha256:abcdef123456',
          mode: 420,
          chunks: [
            ManifestChunk(
              hash: 'xxh128:deadbeefcafebabe0123456789abcdef',
              size: 1024,
              packOffset: 2048,
              packLength: 128,
            ),
          ],
        );
        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.44.10',
          totalUncompressedSize: 1024,
          artifacts: [artifact],
        );

        final fbZstPath = p.join(tempDir.path, 'manifest_3.44.10.fb.zst');
        ManifestConverter.save(manifest, fbZstPath);

        final fbZstFile = File(fbZstPath);
        expect(fbZstFile.existsSync(), isTrue);
        expect(fbZstFile.lengthSync(), greaterThan(0));

        final loaded = ManifestConverter.load(fbZstPath);
        expect(loaded.releaseId, equals('3.44.10'));
        expect(loaded.artifacts.length, equals(1));
        expect(loaded.artifacts[0].path, equals('bin/cache/engine.stamp'));
        expect(loaded.artifacts[0].chunks?[0].packOffset, equals(2048));
        expect(loaded.artifacts[0].chunks?[0].packLength, equals(128));
      },
    );

    test('3. Legacy JIT Snapshot Stripping in --trim', () {
      // Legacy snapshot paths must be stripped
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/artifacts/engine/android-arm/analysis_server.dart.snapshot',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/dart-sdk/bin/snapshots/dartdevc.dart.snapshot',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/dart-sdk/bin/snapshots/kernel-service.dart.snapshot',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/dart-sdk/bin/snapshots/dart2bytecode.dart.snapshot',
          stripCache: false,
        ),
        isFalse,
      );

      // const_finder and flutter_tools.dill must be preserved; flutter_tools.snapshot stripped
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/artifacts/engine/common/const_finder.dart.snapshot',
          stripCache: false,
        ),
        isTrue,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/flutter_tools.dill',
          stripCache: false,
        ),
        isTrue,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/flutter_tools.snapshot',
          stripCache: false,
        ),
        isFalse,
      );

      // flutter_tools source code and entrypoints must be preserved; tests stripped
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter_tools/bin/flutter_tools.dart',
          stripCache: false,
        ),
        isTrue,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter_tools/lib/executable.dart',
          stripCache: false,
        ),
        isTrue,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter_tools/test/general.shard/args_test.dart',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter_tools/gradle/src/test/kotlin/FlutterTest.kt',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter_tools/doc/attach.md',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter_tools/tool/run.dart',
          stripCache: false,
        ),
        isFalse,
      );

      // Other package tests and contributor artifacts must be stripped
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter/test_fixes/flutter.dart',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter/test_private/private.dart',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/integration_test/example/lib/main.dart',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter_driver/test_driver/driver.dart',
          stripCache: false,
        ),
        isFalse,
      );

      // Sanitizer runtimes and symbol files must be stripped
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/dart-sdk/bin/dartaotruntime_asan',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/dart-sdk/bin/dartvm.sym',
          stripCache: false,
        ),
        isFalse,
      );

      // Redundant download cache and lockfiles must be stripped
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/downloads/storage.googleapis.com/archive.zip',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/lockfile',
          stripCache: false,
        ),
        isFalse,
      );

      // Root non-essential directories must be stripped
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'agent-artifacts/README.md',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'buildtools/README.md',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'third_party/README.md',
          stripCache: false,
        ),
        isFalse,
      );

      // Hidden metadata and ignore files in packages must be stripped
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter_tools/.gitignore',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'packages/flutter/.DS_Store',
          stripCache: false,
        ),
        isFalse,
      );
    });

    test('4. Canonical flutter_tools.dill Classification', () {
      final tag = TriPathDispatcher.classifyArtifact(
        'bin/cache/flutter_tools.dill',
      );
      expect(tag.component, equals('universal'));
      expect(tag.isRequired, isTrue);
    });

    test('5. CiManifestBuilder Emits .fb, .fb.zst, and Computes Exact Pack Offsets', () async {
      final sourceDir = Directory(p.join(tempDir.path, 'source'))..createSync();
      final serverDir = Directory(p.join(tempDir.path, 'server'))..createSync();

      // Create synthetic source files
      final file1 = File(p.join(sourceDir.path, 'bin', 'cache', 'engine.stamp'))
        ..parent.createSync(recursive: true);
      file1.writeAsStringSync('Engine Stamp Content v1.0.0');

      final file2 = File(
        p.join(sourceDir.path, 'bin', 'cache', 'flutter_tools.dill'),
      )..parent.createSync(recursive: true);
      file2.writeAsBytesSync(
        Uint8List.fromList(List.generate(10000, (i) => (i * 31) & 0xFF)),
      );

      final casPool = CasPool(Directory(p.join(tempDir.path, 'ci_cas')));
      final builder = CiManifestBuilder(casPool: casPool);

      final dbPath = p.join(serverDir.path, 'manifest_1.0.0.db');
      final packPath = p.join(serverDir.path, '1.0.0.pack');

      final result = await builder.buildManifest(
        sourceDir: sourceDir,
        version: '1.0.0',
        outputDbPath: dbPath,
        outputPackPath: packPath,
      );

      expect(result.packBytes, greaterThan(0));

      // Verify .fb and .fb.zst files exist alongside .db
      final fbFile = File(p.join(serverDir.path, 'manifest_1.0.0.fb'));
      final fbZstFile = File(p.join(serverDir.path, 'manifest_1.0.0.fb.zst'));
      expect(fbFile.existsSync(), isTrue);
      expect(fbZstFile.existsSync(), isTrue);
      expect(fbZstFile.lengthSync(), greaterThan(0));

      // Load manifest from .fb.zst and verify pack offsets
      final manifest = ManifestConverter.load(fbZstFile.path);
      expect(manifest.releaseId, equals('1.0.0'));
      expect(manifest.artifacts, isNotEmpty);

      for (final art in manifest.artifacts) {
        if (art.chunks != null && art.chunks!.isNotEmpty) {
          for (final chunk in art.chunks!) {
            expect(chunk.packOffset, greaterThan(0));
            expect(chunk.packLength, greaterThan(0));
          }
        }
      }
    });

    test(
      '6. Zero-TOC Range Downloads & Local Pack Slicing (Zero TOC Wire Bytes)',
      () async {
        final sourceDir = Directory(p.join(tempDir.path, 'source'))
          ..createSync();
        final serverDir = Directory(p.join(tempDir.path, 'server'))
          ..createSync();
        final clientDir = Directory(p.join(tempDir.path, 'client'))
          ..createSync();

        final file1 = File(
          p.join(sourceDir.path, 'bin', 'cache', 'engine.stamp'),
        )..parent.createSync(recursive: true);
        file1.writeAsStringSync('Engine Stamp Content v1.0.0');

        final file2 = File(
          p.join(sourceDir.path, 'bin', 'cache', 'flutter_tools.dill'),
        )..parent.createSync(recursive: true);
        final dillBytes = Uint8List.fromList(
          List.generate(20000, (i) => (i * 37) & 0xFF),
        );
        file2.writeAsBytesSync(dillBytes);

        final casPool = CasPool(Directory(p.join(tempDir.path, 'ci_cas')));
        final builder = CiManifestBuilder(casPool: casPool);

        final dbPath = p.join(serverDir.path, 'manifest_1.0.0.db');
        final packPath = p.join(serverDir.path, '1.0.0.pack');

        await builder.buildManifest(
          sourceDir: sourceDir,
          version: '1.0.0',
          outputDbPath: dbPath,
          outputPackPath: packPath,
        );

        final server = await PackServer.startServer(
          rootDir: serverDir,
          port: 0,
        );
        final downloader = PackDownloader();
        final clientDb = ClientCasDb.open(p.join(clientDir.path, 'cas.db'));

        try {
          // 1. Fetch manifest (server has .fb.zst, downloader transparently unpacks)
          final destManifest = File(
            p.join(clientDir.path, 'downloaded_manifest.fb'),
          );
          final fetchedFile = await downloader.fetchManifest(
            serverUrl: server.url,
            version: '1.0.0',
            destinationFile: destManifest,
          );

          expect(fetchedFile.existsSync(), isTrue);
          final manifest = ManifestConverter.load(fetchedFile.path);
          expect(manifest.releaseId, equals('1.0.0'));

          // 2. Build chunkEntries map from manifest for Zero-TOC
          final chunkEntries = <String, PackEntry>{};
          if (manifest.dictHash != null &&
              manifest.dictOffset != null &&
              manifest.dictLength != null) {
            final clean = cleanHashPrefix(manifest.dictHash!);
            final entry = PackEntry(
              hashBlob: hexToBytes(clean),
              offset: manifest.dictOffset!,
              length: manifest.dictLength!,
            );
            chunkEntries[clean] = entry;
            chunkEntries[manifest.dictHash!] = entry;
            chunkEntries['xxh128:$clean'] = entry;
            chunkEntries['xxh3:$clean'] = entry;
          }

          for (final art in manifest.artifacts) {
            if (art.chunks != null) {
              for (final c in art.chunks!) {
                final clean = cleanHashPrefix(c.hash);
                final entry = PackEntry(
                  hashBlob: hexToBytes(clean),
                  offset: c.packOffset,
                  length: c.packLength,
                );
                chunkEntries[clean] = entry;
                chunkEntries[c.hash] = entry;
                chunkEntries['xxh128:$clean'] = entry;
                chunkEntries['xxh3:$clean'] = entry;
              }
            }
          }
          expect(chunkEntries, isNotEmpty);

          // 3. Download missing chunks using Zero-TOC (chunkEntries provided)
          clientDb.importReleaseManifest(manifest);
          final missing = clientDb.getMissingChunks('1.0.0');
          expect(missing, isNotEmpty);

          final stats = await downloader.downloadMissingChunks(
            serverUrl: server.url,
            version: '1.0.0',
            missingChunks: missing,
            clientDb: clientDb,
            chunkEntries: chunkEntries,
            packUrl: '/1.0.0.pack',
          );

          // Verify that TOC wire bytes are exactly 0 (Zero-TOC verified!)
          expect(stats.metadata.tocWireBytes, equals(0));
          expect(stats.totalChunks, equals(missing.length));
          expect(clientDb.getMissingChunks('1.0.0'), isEmpty);

          // 4. Memory-only Zero-TOC download
          final missingHashes = {for (final m in missing) m.hashHex};
          final memoryMap = await downloader.downloadMissingChunksToMemory(
            serverUrl: server.url,
            version: '1.0.0',
            missingHashes: missingHashes,
            chunkEntries: chunkEntries,
            dictHash: manifest.dictHash,
            packUrl: '/1.0.0.pack',
          );
          expect(memoryMap.length, greaterThanOrEqualTo(missingHashes.length));
        } finally {
          downloader.close();
          clientDb.dispose();
          await server.stop();
        }
      },
    );

    void setupTargetDartSdk(Directory targetDir) {
      final dartSdkBin = Directory(
        p.join(targetDir.path, 'bin', 'cache', 'dart-sdk', 'bin'),
      )..createSync(recursive: true);
      final dartExe = File(
        p.join(dartSdkBin.path, Platform.isWindows ? 'dart.bat' : 'dart'),
      );
      if (!Platform.isWindows) {
        dartExe.writeAsStringSync('''#!/bin/sh
exec "${Platform.resolvedExecutable}" "\$@"
''');
        PosixFfi.chmod(dartExe.path, 493);
      } else {
        dartExe.writeAsStringSync('''@echo off
"${Platform.resolvedExecutable}" %*
''');
      }
    }

    test('7. Local JIT Warmup Execution for flutter_tools.snapshot', () async {
      final targetDir = Directory(p.join(tempDir.path, 'sdk_target'))
        ..createSync();
      final cacheDir = Directory(p.join(targetDir.path, 'bin', 'cache'))
        ..createSync(recursive: true);
      setupTargetDartSdk(targetDir);

      // Create a valid executable dart script in place of flutter_tools.dill for test simulation
      final dillFile = File(p.join(cacheDir.path, 'flutter_tools.dill'));
      dillFile.writeAsStringSync(
        'void main(List<String> args) { print("Flutter Tools CLI"); }\n',
      );

      final warmed = await FlutterClientHooks.warmupFlutterToolsSnapshot(
        targetDir: targetDir,
      );

      final snapshotFile = File(
        p.join(cacheDir.path, 'flutter_tools.snapshot'),
      );
      expect(warmed, isTrue);
      expect(snapshotFile.existsSync(), isTrue);
      expect(snapshotFile.lengthSync(), greaterThan(0));
    });

    test(
      '8. ClientCasDb.importManifest Imports .fb.zst & Records release_info',
      () {
        final artifact = ManifestArtifact(
          path: 'bin/cache/file.bin',
          routingType: 'cdc',
          finalSize: 4096,
          finalHash: 'sha256:3333333333333333',
          mode: 420,
          chunks: [
            ManifestChunk(
              hash: 'xxh128:ffffffffffffffffffffffffffffffff',
              size: 4096,
              packOffset: 1024,
              packLength: 512,
            ),
          ],
        );
        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '4.0.0',
          totalUncompressedSize: 4096,
          artifacts: [artifact],
          dictHash: 'xxh128:dddddddddddddddddddddddddddddddd',
          dictSize: 1024,
          packUrl: '/packs/4.0.0.pack',
        );

        final fbZstPath = p.join(tempDir.path, 'manifest_4.0.0.fb.zst');
        ManifestConverter.save(manifest, fbZstPath);

        final clientDb = ClientCasDb.open(p.join(tempDir.path, 'cas.db'));
        try {
          clientDb.importManifest(fbZstPath);

          final versions = clientDb.listVersions();
          expect(versions, contains('4.0.0'));

          final relInfo = clientDb.getReleaseInfo('4.0.0');
          expect(relInfo, isNotNull);
          expect(relInfo?.packUrl, equals('/packs/4.0.0.pack'));
          expect(relInfo?.dictSize, equals(1024));

          final missing = clientDb.getMissingChunks('4.0.0');
          expect(missing.length, equals(2));
          final missingHexes = missing.map((m) => m.hashHex).toSet();
          expect(
            missingHexes,
            contains('xxh128:ffffffffffffffffffffffffffffffff'),
          );
          expect(
            missingHexes,
            contains('xxh128:dddddddddddddddddddddddddddddddd'),
          );
        } finally {
          clientDb.dispose();
        }
      },
    );

    test('9. ZeroCasEngine Upgrade Preserves Locally Warmed flutter_tools.snapshot Across Obsolete File Cleanup', () async {
      final targetDir = Directory(p.join(tempDir.path, 'sdk_upgrade'))
        ..createSync();
      final cacheDir = Directory(p.join(targetDir.path, 'bin', 'cache'))
        ..createSync(recursive: true);
      setupTargetDartSdk(targetDir);

      // Previous version had a pre-existing flutter_tools.snapshot
      final oldSnapshotFile = File(
        p.join(cacheDir.path, 'flutter_tools.snapshot'),
      );
      oldSnapshotFile.writeAsStringSync('Old snapshot content from 3.44.7');

      final dillScript =
          'void main(List<String> args) { print("Tools Dill AST"); }\n';
      final dillBytes = Uint8List.fromList(dillScript.codeUnits);
      final dillHash = TriPathDispatcher.computeSha256(dillBytes);

      // Target release manifest contains flutter_tools.dill but NOT flutter_tools.snapshot (because snapshot is warmed locally)
      final dillArtifact = ManifestArtifact(
        path: 'bin/cache/flutter_tools.dill',
        routingType: 'cdc',
        finalSize: dillBytes.length,
        finalHash: dillHash,
        mode: 420,
        component: 'universal',
        isRequired: true,
        chunks: [
          ManifestChunk(
            hash: 'xxh128:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee',
            size: dillBytes.length,
          ),
        ],
      );

      final dartExeRelPath = p
          .join(
            'bin',
            'cache',
            'dart-sdk',
            'bin',
            Platform.isWindows ? 'dart.bat' : 'dart',
          )
          .replaceAll('\\', '/');
      final dartExeFile = File(p.join(targetDir.path, dartExeRelPath));
      final dartBytes = dartExeFile.readAsBytesSync();
      final dartHash = TriPathDispatcher.computeSha256(dartBytes);
      final dartArtifact = ManifestArtifact(
        path: dartExeRelPath,
        routingType: 'cdc',
        finalSize: dartBytes.length,
        finalHash: dartHash,
        mode: 493,
        component: 'dart-sdk',
        isRequired: true,
        chunks: [
          ManifestChunk(
            hash: 'xxh128:dddddddddddddddddddddddddddddddd',
            size: dartBytes.length,
          ),
        ],
      );

      final targetManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.44.8',
        totalUncompressedSize: dillBytes.length + dartBytes.length,
        artifacts: [dillArtifact, dartArtifact],
      );

      final engine = ZeroCasEngine();
      final preloaded = {
        'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee': dillBytes,
        'dddddddddddddddddddddddddddddddd': dartBytes,
      };

      final result = await engine.upgrade(
        targetDir: targetDir,
        targetManifest: targetManifest,
        preloadedChunks: preloaded,
      );

      expect(result.isSuccess, isTrue);

      // Verify flutter_tools.dill was assembled
      final dillFile = File(p.join(cacheDir.path, 'flutter_tools.dill'));
      expect(dillFile.existsSync(), isTrue);

      // Verify flutter_tools.snapshot was warmed up for target version
      final newSnapshotFile = File(
        p.join(cacheDir.path, 'flutter_tools.snapshot'),
      );
      expect(newSnapshotFile.existsSync(), isTrue);
      expect(newSnapshotFile.lengthSync(), greaterThan(0));

      // Verify .version_manifest.fb.zst is saved in target directory
      final fbZstManifest = File(
        p.join(targetDir.path, '.version_manifest.fb.zst'),
      );
      expect(fbZstManifest.existsSync(), isTrue);

      // Run second upgrade of same version to verify .version_manifest.fb.zst and snapshot are preserved
      final result2 = await engine.upgrade(
        targetDir: targetDir,
        targetManifest: targetManifest,
        preloadedChunks: preloaded,
      );
      expect(result2.isSuccess, isTrue);
      expect(fbZstManifest.existsSync(), isTrue);
      expect(newSnapshotFile.existsSync(), isTrue);
    });

    test('10. Local JIT Warmup with Relative targetDir path and absolute FLUTTER_ROOT resolution', () async {
      final relTargetDirPath = p.relative(
        p.join(tempDir.path, 'sdk_rel_target'),
        from: Directory.current.path,
      );
      final targetDir = Directory(relTargetDirPath)
        ..createSync(recursive: true);
      final cacheDir = Directory(p.join(targetDir.path, 'bin', 'cache'))
        ..createSync(recursive: true);
      setupTargetDartSdk(targetDir);

      final dillFile = File(p.join(cacheDir.path, 'flutter_tools.dill'));
      dillFile.writeAsStringSync(
        'import "dart:io"; void main() { print(Platform.environment["FLUTTER_ROOT"]); }\n',
      );

      final warmed = await FlutterClientHooks.warmupFlutterToolsSnapshot(
        targetDir: targetDir,
      );

      expect(warmed, isTrue);
      final snapshotFile = File(
        p.join(cacheDir.path, 'flutter_tools.snapshot'),
      );
      expect(snapshotFile.existsSync(), isTrue);
      expect(snapshotFile.lengthSync(), greaterThan(0));
    });

    test(
      '11. Local JIT Warmup Prunes Stale Snapshot on Compilation Failure',
      () async {
        final targetDir = Directory(p.join(tempDir.path, 'sdk_fail_target'))
          ..createSync();
        final cacheDir = Directory(p.join(targetDir.path, 'bin', 'cache'))
          ..createSync(recursive: true);
        setupTargetDartSdk(targetDir);

        // Pre-existing stale snapshot from another version
        final snapshotFile = File(
          p.join(cacheDir.path, 'flutter_tools.snapshot'),
        );
        snapshotFile.writeAsStringSync(
          'stale snapshot binary from old version',
        );

        // Invalid dill binary that will fail to compile/run
        final dillFile = File(p.join(cacheDir.path, 'flutter_tools.dill'));
        dillFile.writeAsBytesSync([0x00, 0x01, 0x02, 0x03, 0xFF, 0xFE]);

        final warmed = await FlutterClientHooks.warmupFlutterToolsSnapshot(
          targetDir: targetDir,
        );

        expect(warmed, isFalse);
        // Stale snapshot must be cleaned up so VM does not crash with mismatched snapshot
        expect(snapshotFile.existsSync(), isFalse);
      },
    );

    test('12. Local JIT Warmup Skips Compilation & Deletes Stale Snapshot when target SDK has no Dart VM', () async {
      final targetDir = Directory(p.join(tempDir.path, 'sdk_no_dart_target'))
        ..createSync();
      final cacheDir = Directory(p.join(targetDir.path, 'bin', 'cache'))
        ..createSync(recursive: true);

      // Pre-existing stale snapshot from another version
      final snapshotFile = File(
        p.join(cacheDir.path, 'flutter_tools.snapshot'),
      );
      snapshotFile.writeAsStringSync('stale snapshot binary from old version');

      final dillFile = File(p.join(cacheDir.path, 'flutter_tools.dill'));
      dillFile.writeAsStringSync('void main() { print("Tools"); }\n');

      // Target directory has NO bin/cache/dart-sdk/bin/dart
      final warmed = await FlutterClientHooks.warmupFlutterToolsSnapshot(
        targetDir: targetDir,
      );

      // Must return false and NOT fall back to host Platform.resolvedExecutable
      expect(warmed, isFalse);
      // Stale snapshot must be cleanly removed
      expect(snapshotFile.existsSync(), isFalse);
    });
  });
}
