import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/ci/manifest_updater.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/schema.dart';

void main() {
  group('ManifestUpdater Incremental Updates', () {
    late Directory tempDir;
    late Directory sourceV1Dir;
    late Directory casDir;
    late Directory servedDir;
    late File manifestFileV1;
    late File packFileV1;
    late CasPool casPool;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('manifest_updater_test_');
      sourceV1Dir = Directory(p.join(tempDir.path, 'sdk_v1'))
        ..createSync(recursive: true);
      casDir = Directory(p.join(tempDir.path, 'cas_pool'))
        ..createSync(recursive: true);
      servedDir = Directory(p.join(tempDir.path, 'served_releases'))
        ..createSync(recursive: true);
      casPool = CasPool(casDir);

      // 1. Create base SDK v1 release files
      final flutterBin = File(p.join(sourceV1Dir.path, 'bin', 'flutter'))
        ..parent.createSync(recursive: true);
      flutterBin.writeAsStringSync('#!/bin/bash\necho "Flutter 3.44.8"');

      final engineStamp = File(
        p.join(sourceV1Dir.path, 'bin', 'cache', 'engine.stamp'),
      )..parent.createSync(recursive: true);
      engineStamp.writeAsStringSync('abcdef1234567890');

      final pkgCore = File(
        p.join(sourceV1Dir.path, 'packages', 'core', 'core.dart'),
      )..parent.createSync(recursive: true);
      pkgCore.writeAsStringSync('void main() { print("Core v1"); }');

      // Shared chunk data file (128 KB of patterned bytes)
      final sharedChunkFile = File(
        p.join(sourceV1Dir.path, 'packages', 'core', 'shared_asset.dat'),
      );
      final sharedData = Uint8List.fromList(
        List.generate(131072, (i) => (i * 37 + 11) & 0xFF),
      );
      sharedChunkFile.writeAsBytesSync(sharedData);

      // Package to be removed in tests
      final pkgToRemove = File(
        p.join(sourceV1Dir.path, 'packages', 'deprecated', 'old_module.dart'),
      )..parent.createSync(recursive: true);
      pkgToRemove.writeAsStringSync('class OldModule { int v = 1; }');

      // Build base release v1
      final manifestsDir = Directory(p.join(servedDir.path, 'manifests'))
        ..createSync(recursive: true);
      final packsDir = Directory(p.join(servedDir.path, 'packs'))
        ..createSync(recursive: true);

      manifestFileV1 = File(
        p.join(manifestsDir.path, 'manifest_3.44.8.fb.zst'),
      );
      packFileV1 = File(p.join(packsDir.path, '3.44.8.pack'));

      final builder = CiManifestBuilder(
        casPool: casPool,
        compression: CompressionLevel.fast,
      );
      await builder.buildManifest(
        sourceDir: sourceV1Dir,
        version: '3.44.8',
        outputDbPath: manifestFileV1.path,
        outputPackPath: packFileV1.path,
      );
    });

    tearDown(() {
      try {
        casPool.dispose();
      } catch (_) {}
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('1. Incrementally adds a new folder with target prefix to existing release', () async {
      final baseManifest = ManifestConverter.load(manifestFileV1.path);
      final initialArtifactCount = baseManifest.artifacts.length;

      // Prepare new folder to add
      final newPluginDir = Directory(p.join(tempDir.path, 'my_plugin'))
        ..createSync(recursive: true);
      File(p.join(newPluginDir.path, 'my_plugin.dart'))
          .writeAsStringSync('class MyPlugin { void init() {} }');
      File(p.join(newPluginDir.path, 'pubspec.yaml'))
          .writeAsStringSync('name: my_plugin\nversion: 1.0.0');
      File(p.join(newPluginDir.path, 'assets', 'icon.png')).parent
          .createSync(recursive: true);
      File(p.join(newPluginDir.path, 'assets', 'icon.png'))
          .writeAsBytesSync(Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]));

      final updater = ManifestUpdater(casPool: casPool);
      final result = await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        addDirectories: [
          DirectoryAddition(newPluginDir, targetPrefix: 'packages/my_plugin'),
        ],
        compression: CompressionLevel.fast,
      );

      expect(result.addedFiles, equals(3));
      expect(result.removedFiles, equals(0));
      expect(result.retainedFiles, equals(initialArtifactCount));
      expect(result.totalFiles, equals(initialArtifactCount + 3));

      // Verify artifacts in updated manifest
      final updatedManifest = ManifestConverter.load(manifestFileV1.path);
      final paths = updatedManifest.artifacts.map((a) => a.path).toSet();
      expect(paths.contains('packages/my_plugin/my_plugin.dart'), isTrue);
      expect(paths.contains('packages/my_plugin/pubspec.yaml'), isTrue);
      expect(paths.contains('packages/my_plugin/assets/icon.png'), isTrue);
      expect(paths.contains('bin/flutter'), isTrue);

      // Verify all chunks in updated packfile are readable
      final header = PackfileReader.readHeaderFromFileSync(packFileV1);
      expect(header.entryCount, greaterThan(0));

      final raf = packFileV1.openSync(mode: FileMode.read);
      try {
        final iconArt = updatedManifest.artifacts.firstWhere(
          (a) => a.path == 'packages/my_plugin/assets/icon.png',
        );
        expect(iconArt.chunks, isNotNull);
        expect(iconArt.chunks, isNotEmpty);

        final chunk = iconArt.chunks!.first;
        final entry = header.getEntry(chunk.hash);
        expect(entry, isNotNull);
        expect(entry!.offset, equals(chunk.packOffset));
        expect(entry.length, equals(chunk.packLength));
      } finally {
        raf.closeSync();
      }
    });

    test('2. Deduplicates chunks in O(1) against existing pack chunks without recompression', () async {
      final baseManifest = ManifestConverter.load(manifestFileV1.path);
      final baseSharedArt = baseManifest.artifacts.firstWhere(
        (a) => a.path == 'packages/core/shared_asset.dat',
      );
      expect(baseSharedArt.chunks, isNotNull);
      expect(baseSharedArt.chunks, isNotEmpty);

      // Create new folder containing:
      // 1. File identical to shared_asset.dat (all chunks must be reused!)
      // 2. File with brand new content
      final extraDir = Directory(p.join(tempDir.path, 'extra_dir'))
        ..createSync(recursive: true);
      final dupFile = File(p.join(extraDir.path, 'duplicate_asset.dat'));
      final sharedData = Uint8List.fromList(
        List.generate(131072, (i) => (i * 37 + 11) & 0xFF),
      );
      dupFile.writeAsBytesSync(sharedData);

      final brandNewFile = File(p.join(extraDir.path, 'brand_new.dat'));
      brandNewFile.writeAsBytesSync(
        Uint8List.fromList(List.generate(65536, (i) => (i * 89 + 3) & 0xFF)),
      );

      final updater = ManifestUpdater(casPool: casPool);
      final result = await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        addDirectories: [
          DirectoryAddition(extraDir, targetPrefix: 'packages/extra'),
        ],
        compression: CompressionLevel.fast,
      );

      // Verify that shared chunks were identified as reused
      expect(result.reusedChunks, greaterThan(0));
      expect(result.newChunks, greaterThan(0));

      final updatedManifest = ManifestConverter.load(manifestFileV1.path);
      final dupArt = updatedManifest.artifacts.firstWhere(
        (a) => a.path == 'packages/extra/duplicate_asset.dat',
      );
      expect(dupArt.chunks, isNotNull);

      // Verify that chunk hashes match the base artifact
      final baseHashes = baseSharedArt.chunks!.map((c) => c.hash).toList();
      final dupHashes = dupArt.chunks!.map((c) => c.hash).toList();
      expect(dupHashes, equals(baseHashes));

      // Verify packfile contains no duplicate chunk hashes
      final header = PackfileReader.readHeaderFromFileSync(packFileV1);
      final allHashes = header.entries.map((e) => e.hashHex).toSet();
      expect(allHashes.length, equals(header.entries.length));
    });

    test('3. Reuses trained Zstandard dictionary without retraining', () async {
      final baseManifest = ManifestConverter.load(manifestFileV1.path);
      final baseDictHash = baseManifest.dictHash;
      final baseDictSize = baseManifest.dictSize;
      expect(baseDictHash, isNotNull);
      expect(baseDictSize, isNotNull);
      expect(baseDictSize, greaterThan(0));

      // Extract dictionary bytes from base packfile
      final baseRaf = packFileV1.openSync(mode: FileMode.read);
      final baseHeader = PackfileReader.readHeaderFromRafSync(baseRaf);
      final baseDictEntry = baseHeader.getEntry(baseDictHash!);
      expect(baseDictEntry, isNotNull);
      final baseDictBytes = PackfileReader.readChunkFromRafSync(
        baseRaf,
        baseDictEntry!,
      );
      baseRaf.closeSync();

      // Perform incremental update
      final newDir = Directory(p.join(tempDir.path, 'dict_test_add'))
        ..createSync(recursive: true);
      File(p.join(newDir.path, 'sample.txt'))
          .writeAsStringSync('Sample text for dict test');

      final updater = ManifestUpdater(casPool: casPool);
      final result = await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        addDirectories: [
          DirectoryAddition(newDir, targetPrefix: 'packages/dict_test'),
        ],
        compression: CompressionLevel.fast,
      );

      expect(result.manifest.dictHash, equals(baseDictHash));
      expect(result.manifest.dictSize, equals(baseDictSize));

      // Verify updated packfile Chunk 0 dictionary is bit-identical
      final updatedRaf = packFileV1.openSync(mode: FileMode.read);
      final updatedHeader = PackfileReader.readHeaderFromRafSync(updatedRaf);
      final updatedDictEntry = updatedHeader.getEntry(baseDictHash);
      expect(updatedDictEntry, isNotNull);
      final updatedDictBytes = PackfileReader.readChunkFromRafSync(
        updatedRaf,
        updatedDictEntry!,
      );
      updatedRaf.closeSync();

      expect(updatedDictBytes, equals(baseDictBytes));
    });

    test(
      '4. Removes a folder without --compact (retains old pack chunks)',
      () async {
        final baseManifest = ManifestConverter.load(manifestFileV1.path);
        final initialArtifactCount = baseManifest.artifacts.length;
        final initialPackHeader = PackfileReader.readHeaderFromFileSync(
          packFileV1,
        );
        final initialPackChunkCount = initialPackHeader.entryCount;

        final updater = ManifestUpdater(casPool: casPool);
        final result = await updater.update(
          manifestFile: manifestFileV1,
          packFile: packFileV1,
          removePrefixes: ['packages/deprecated'],
          compact: false,
          compression: CompressionLevel.fast,
        );

        expect(result.removedFiles, equals(1));
        expect(result.totalFiles, equals(initialArtifactCount - 1));

        final updatedManifest = ManifestConverter.load(manifestFileV1.path);
        final paths = updatedManifest.artifacts.map((a) => a.path).toSet();
        expect(paths.contains('packages/deprecated/old_module.dart'), isFalse);
        expect(paths.contains('bin/flutter'), isTrue);

        // Without compaction, all existing pack chunks remain in TOC
        final updatedHeader = PackfileReader.readHeaderFromFileSync(packFileV1);
        expect(updatedHeader.entryCount, equals(initialPackChunkCount));
      },
    );

    test('5. Removes a folder with --compact (garbage-collects unreferenced pack chunks)', () async {
      final initialPackSize = packFileV1.lengthSync();
      final baseManifest = ManifestConverter.load(manifestFileV1.path);
      final oldArt = baseManifest.artifacts.firstWhere(
        (a) => a.path == 'packages/deprecated/old_module.dart',
      );
      expect(oldArt.chunks, isNotNull);
      final oldChunkHash = cleanHashPrefix(oldArt.chunks!.first.hash);

      final updater = ManifestUpdater(casPool: casPool);
      final result = await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        removePrefixes: ['packages/deprecated'],
        compact: true,
        compression: CompressionLevel.fast,
      );

      expect(result.removedFiles, equals(1));

      // Packfile TOC should no longer contain unreferenced chunks
      final updatedHeader = PackfileReader.readHeaderFromFileSync(packFileV1);
      expect(updatedHeader.containsHash(oldChunkHash), isFalse);

      // Compacted packfile size should be <= initial size
      expect(packFileV1.lengthSync(), lessThanOrEqualTo(initialPackSize));

      // Verify remaining artifacts can still be decompressed bit-exactly
      final updatedManifest = ManifestConverter.load(manifestFileV1.path);
      final coreArt = updatedManifest.artifacts.firstWhere(
        (a) => a.path == 'packages/core/core.dart',
      );
      expect(coreArt.chunks, isNotNull);

      final raf = packFileV1.openSync(mode: FileMode.read);
      try {
        final coreEntry = updatedHeader.getEntry(coreArt.chunks!.first.hash);
        expect(coreEntry, isNotNull);
        final dictEntry = updatedHeader.getEntry(updatedManifest.dictHash!);
        final dictBytes = PackfileReader.readChunkFromRafSync(raf, dictEntry!);
        final decomp = PackfileReader.readChunkFromRafSync(
          raf,
          coreEntry!,
          dict: dictBytes,
        );
        expect(
          String.fromCharCodes(decomp),
          equals('void main() { print("Core v1"); }'),
        );
      } finally {
        raf.closeSync();
      }
    });

    test('6. End-to-end client download and in-place upgrade against updated release', () async {
      // Step A: Client installs initial release v1
      final clientInstallDir = Directory(
        p.join(tempDir.path, 'client_installed_sdk'),
      )..createSync(recursive: true);

      for (final entity in sourceV1Dir.listSync(recursive: true)) {
        if (entity is File) {
          final rel = p.relative(entity.path, from: sourceV1Dir.path);
          final dest = File(p.join(clientInstallDir.path, rel));
          dest.parent.createSync(recursive: true);
          dest.writeAsBytesSync(entity.readAsBytesSync());
        }
      }

      final manifestV1 = ManifestConverter.load(manifestFileV1.path);

      // Step B: Server incrementally updates release to v2
      // - Adds packages/feature_x/feature.dart
      // - Modifies bin/flutter
      // - Removes packages/deprecated
      final featureDir = Directory(p.join(tempDir.path, 'feature_x'))
        ..createSync(recursive: true);
      File(p.join(featureDir.path, 'feature.dart'))
          .writeAsStringSync('void newFeature() { print("Hello v2"); }');

      final modifiedBinDir = Directory(p.join(tempDir.path, 'mod_bin'))
        ..createSync(recursive: true);
      File(p.join(modifiedBinDir.path, 'flutter'))
          .writeAsStringSync('#!/bin/bash\necho "Flutter 3.44.8-patched"');

      final updatedManifestFile = File(
        p.join(servedDir.path, 'manifests', 'manifest_3.44.8-p1.fb.zst'),
      );
      final updatedPackFile = File(
        p.join(servedDir.path, 'packs', '3.44.8-p1.pack'),
      );

      final updater = ManifestUpdater(casPool: casPool);
      await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        addDirectories: [
          DirectoryAddition(featureDir, targetPrefix: 'packages/feature_x'),
          DirectoryAddition(modifiedBinDir, targetPrefix: 'bin'),
        ],
        removePrefixes: ['packages/deprecated'],
        compact: true,
        outputManifestPath: updatedManifestFile.path,
        outputPackPath: updatedPackFile.path,
        version: '3.44.8-p1',
        compression: CompressionLevel.fast,
      );

      final manifestV2 = ManifestConverter.load(updatedManifestFile.path);

      // Step C: Client runs in-place upgrade using ZeroCasEngine
      final engine = ZeroCasEngine();
      final upgradeResult = await engine.upgrade(
        targetDir: clientInstallDir,
        sourceManifest: manifestV1,
        targetManifest: manifestV2,
        localPackFile: updatedPackFile,
        allowArchiveSizeMismatch: true,
      );

      expect(upgradeResult.errors, isEmpty);

      // Verify client directory contents
      final updatedFlutterBin = File(
        p.join(clientInstallDir.path, 'bin', 'flutter'),
      );
      expect(updatedFlutterBin.existsSync(), isTrue);
      expect(
        updatedFlutterBin.readAsStringSync(),
        equals('#!/bin/bash\necho "Flutter 3.44.8-patched"'),
      );

      final newFeatureFile = File(
        p.join(clientInstallDir.path, 'packages', 'feature_x', 'feature.dart'),
      );
      expect(newFeatureFile.existsSync(), isTrue);
      expect(
        newFeatureFile.readAsStringSync(),
        equals('void newFeature() { print("Hello v2"); }'),
      );

      final deprecatedFile = File(
        p.join(
          clientInstallDir.path,
          'packages',
          'deprecated',
          'old_module.dart',
        ),
      );
      expect(deprecatedFile.existsSync(), isFalse);

      final preservedCoreFile = File(
        p.join(clientInstallDir.path, 'packages', 'core', 'core.dart'),
      );
      expect(preservedCoreFile.existsSync(), isTrue);
      expect(
        preservedCoreFile.readAsStringSync(),
        equals('void main() { print("Core v1"); }'),
      );
    });

    test('7. CLI execution via inject --update and update commands', () async {
      final cliAddDir = Directory(p.join(tempDir.path, 'cli_add'))
        ..createSync(recursive: true);
      File(p.join(cliAddDir.path, 'cli_test.dart'))
          .writeAsStringSync('void cli() {}');

      // Test inject --update
      final injectResult = await Process.run(
        Platform.resolvedExecutable,
        [
          'bin/pachunk_pack.dart',
          'inject',
          '--update',
          '3.44.8',
          '--dir',
          servedDir.path,
          '--add-dir',
          cliAddDir.path,
          '--prefix',
          'packages/cli_pkg',
        ],
        workingDirectory: p.current.endsWith('pachunk')
            ? p.current
            : p.join(p.current, 'pachunk'),
      );

      expect(
        injectResult.exitCode,
        equals(0),
        reason:
            'inject --update stderr: ${injectResult.stderr}\nstdout: ${injectResult.stdout}',
      );

      final manifestAfterInject = ManifestConverter.load(manifestFileV1.path);
      expect(
        manifestAfterInject.artifacts.any(
          (a) => a.path == 'packages/cli_pkg/cli_test.dart',
        ),
        isTrue,
      );

      // Test update top-level command
      final updateCmdResult = await Process.run(
        Platform.resolvedExecutable,
        [
          'bin/pachunk_pack.dart',
          'update',
          '3.44.8',
          '--dir',
          servedDir.path,
          '--remove',
          'packages/cli_pkg',
          '--compact',
        ],
        workingDirectory: p.current.endsWith('pachunk')
            ? p.current
            : p.join(p.current, 'pachunk'),
      );

      expect(
        updateCmdResult.exitCode,
        equals(0),
        reason:
            'update stderr: ${updateCmdResult.stderr}\nstdout: ${updateCmdResult.stdout}',
      );

      final manifestAfterUpdate = ManifestConverter.load(manifestFileV1.path);
      expect(
        manifestAfterUpdate.artifacts.any(
          (a) => a.path == 'packages/cli_pkg/cli_test.dart',
        ),
        isFalse,
      );
    });

    test('8. Archive container (.zip) unrolling, member replacement, and prefix removal', () async {
      // 1. Create a zip archive with entries asset1.txt and asset2.txt
      final zipDir = Directory(p.join(tempDir.path, 'zip_stage'))
        ..createSync(recursive: true);
      final zipFile = File(p.join(zipDir.path, 'assets.zip'));
      final zipBytes1 = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(
          name: 'asset1.txt',
          data: Uint8List.fromList(utf8.encode('Asset 1 Content')),
        ),
        ArchiveEntry(
          name: 'asset2.txt',
          data: Uint8List.fromList(
            utf8.encode('Asset 2 Content to be replaced'),
          ),
        ),
      ]);
      zipFile.writeAsBytesSync(zipBytes1);

      final updater = ManifestUpdater(casPool: casPool);
      final res1 = await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        addDirectories: [
          DirectoryAddition(zipDir, targetPrefix: 'packages/my_lib'),
        ],
        compression: CompressionLevel.fast,
      );

      expect(
        res1.manifest.artifacts.any(
          (a) =>
              a.path == 'packages/my_lib/assets.zip' &&
              a.routingType == 'archive',
        ),
        isTrue,
      );
      expect(
        res1.manifest.artifacts.any(
          (a) =>
              a.path ==
              'packages/my_lib/assets.zip${kPathSeparatorUnit}asset1.txt',
        ),
        isTrue,
      );
      expect(
        res1.manifest.artifacts.any(
          (a) =>
              a.path ==
              'packages/my_lib/assets.zip${kPathSeparatorUnit}asset2.txt',
        ),
        isTrue,
      );

      // Verify uncompressed size only sums top-level files (not double counting archive members)
      final topLevelSize = res1.manifest.artifacts
          .where((a) => !isArchivePath(a.path))
          .map((a) => a.finalSize)
          .reduce((a, b) => a + b);
      expect(res1.manifest.totalUncompressedSize, equals(topLevelSize));

      // 2. Replace zip with new version containing asset1.txt and asset3.txt (asset2.txt deleted)
      final zipBytes2 = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(
          name: 'asset1.txt',
          data: Uint8List.fromList(utf8.encode('Asset 1 Content')),
        ),
        ArchiveEntry(
          name: 'asset3.txt',
          data: Uint8List.fromList(utf8.encode('Brand New Asset 3')),
        ),
      ]);
      zipFile.writeAsBytesSync(zipBytes2);

      final res2 = await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        addDirectories: [
          DirectoryAddition(zipDir, targetPrefix: 'packages/my_lib'),
        ],
        compression: CompressionLevel.fast,
      );

      expect(
        res2.manifest.artifacts.any(
          (a) =>
              a.path ==
              'packages/my_lib/assets.zip${kPathSeparatorUnit}asset1.txt',
        ),
        isTrue,
      );
      expect(
        res2.manifest.artifacts.any(
          (a) =>
              a.path ==
              'packages/my_lib/assets.zip${kPathSeparatorUnit}asset3.txt',
        ),
        isTrue,
      );
      // asset2.txt MUST NOT be retained
      expect(
        res2.manifest.artifacts.any(
          (a) =>
              a.path ==
              'packages/my_lib/assets.zip${kPathSeparatorUnit}asset2.txt',
        ),
        isFalse,
      );

      // 3. Remove the entire archive via --remove packages/my_lib/assets.zip with compact
      final res3 = await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        removePrefixes: ['packages/my_lib/assets.zip'],
        compact: true,
        compression: CompressionLevel.fast,
      );

      // Both the archive container and all member artifacts must be removed
      expect(
        res3.manifest.artifacts.any(
          (a) => a.path.startsWith('packages/my_lib/assets.zip'),
        ),
        isFalse,
      );
    });

    test('9. CLI execution with -v option and --add-file flag', () async {
      final singleFile = File(p.join(tempDir.path, 'standalone.dart'));
      singleFile.writeAsStringSync(
        'void standalone() { print("I am standalone"); }',
      );

      final updateResult = await Process.run(
        Platform.resolvedExecutable,
        [
          'bin/pachunk_pack.dart',
          'update',
          '-v',
          '3.44.8',
          '--dir',
          servedDir.path,
          '--add-file',
          singleFile.path,
        ],
        workingDirectory: p.current.endsWith('pachunk')
            ? p.current
            : p.join(p.current, 'pachunk'),
      );

      expect(
        updateResult.exitCode,
        equals(0),
        reason:
            'update stderr: ${updateResult.stderr}\nstdout: ${updateResult.stdout}',
      );
      final manifestAfterAdd = ManifestConverter.load(manifestFileV1.path);
      expect(
        manifestAfterAdd.artifacts.any(
          (a) => a.path.endsWith('standalone.dart'),
        ),
        isTrue,
      );
    });

    test('10. ManifestUpdater creates dual-keying alias symlinks for engineContentSha', () async {
      const contentSha = 'engine_content_sha_upd_12345';
      final updater = ManifestUpdater(casPool: casPool);

      final updateRes = await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        engineContentSha: contentSha,
        compression: CompressionLevel.fast,
      );

      expect(updateRes.version, equals('3.44.8'));

      final aliasManifest = File(
        p.join(servedDir.path, 'manifests', 'manifest_$contentSha.fb.zst'),
      );
      expect(aliasManifest.existsSync(), isTrue);

      final aliasPack = File(
        p.join(servedDir.path, 'packs', '$contentSha.pack'),
      );
      expect(aliasPack.existsSync(), isTrue);

      final loadedAliasManifest = ManifestConverter.load(aliasManifest.path);
      expect(loadedAliasManifest.releaseId, equals('3.44.8'));
    });

    test('11. Replacing an archive with a regular file purges old archive member entries ([MEDIUM-1])', () async {
      final updater = ManifestUpdater(casPool: casPool);
      final zipDir = Directory(p.join(tempDir.path, 'add_zip_for_replace'))
        ..createSync(recursive: true);
      final zipBytes = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(
          name: 'inner/member.txt',
          data: Uint8List.fromList(utf8.encode('archive inner member payload')),
        ),
      ]);
      File(p.join(zipDir.path, 'container.zip')).writeAsBytesSync(zipBytes);

      final vWithZipManifest = File(
        p.join(servedDir.path, 'manifests', 'manifest_with_zip.fb.zst'),
      );
      final vWithZipPack = File(
        p.join(servedDir.path, 'packs', 'with_zip.pack'),
      );
      await updater.update(
        manifestFile: manifestFileV1,
        packFile: packFileV1,
        addDirectories: [
          DirectoryAddition(zipDir, targetPrefix: 'packages/my_lib'),
        ],
        outputManifestPath: vWithZipManifest.path,
        outputPackPath: vWithZipPack.path,
      );

      final manifestBefore = ManifestConverter.load(vWithZipManifest.path);
      expect(
        manifestBefore.artifacts.any(
          (a) => a.path == 'packages/my_lib/container.zip\x1Finner/member.txt',
        ),
        isTrue,
      );

      // Now replace packages/my_lib/container.zip with a symlink!
      final plainDir = Directory(p.join(tempDir.path, 'add_plain_for_replace'))
        ..createSync(recursive: true);
      Link(p.join(plainDir.path, 'container.zip')).createSync('fallback.zip');

      final resAfter = await updater.update(
        manifestFile: vWithZipManifest,
        packFile: vWithZipPack,
        addDirectories: [
          DirectoryAddition(plainDir, targetPrefix: 'packages/my_lib'),
        ],
        compact: true,
      );

      final replacedContainer = resAfter.manifest.artifacts.firstWhere(
        (a) => a.path == 'packages/my_lib/container.zip',
      );
      expect(replacedContainer.routingType, equals('symlink'));
      expect(
        resAfter.manifest.artifacts.any(
          (a) => a.path.startsWith('packages/my_lib/container.zip\x1F'),
        ),
        isFalse,
      );
    });

    test('12. buildMergedInfoBlock overlays current runtime compression settings and preserves zstd.version ([HIGH-8])', () {
      final oldManifest = ReleaseManifest(
        releaseId: '3.44.8',
        totalUncompressedSize: 100,
        artifacts: const [],
        infoBlock: const {
          BuildInfoBlock.kZstdChunkLevel: '9',
          BuildInfoBlock.kZipCompressionLevel: '6',
          'custom.metadata': 'retained_from_manifest',
        },
      );
      final oldHeader = PackfileHeader(
        version: kPackfileVersion,
        entryCount: 0,
        compressedTocSize: 0,
        headerSize: 32,
        entries: const [],
        sourcePackages: const [],
        infoBlock: const {
          BuildInfoBlock.kZstdChunkLevel: '9',
          BuildInfoBlock.kZstdVersion: '1.5.5-old-ci',
        },
      );

      final merged = ManifestUpdater.buildMergedInfoBlock(
        existingManifest: oldManifest,
        oldHeader: oldHeader,
        effectiveCompression: CompressionLevel.ultra,
        zdict: Uint8List.fromList([1, 2, 3, 4]),
      );

      expect(merged[BuildInfoBlock.kZstdChunkLevel], equals('22'));
      // Archives are always canonicalized at L9, whatever the profile, so the
      // merged block records that canonical level rather than ultra's L12.
      expect(merged[BuildInfoBlock.kZipCompressionLevel], equals('9'));
      expect(merged[BuildInfoBlock.kZstdDictSize], equals('4'));
      expect(merged[BuildInfoBlock.kZstdVersion], equals('1.5.5-old-ci'));
      expect(merged['custom.metadata'], equals('retained_from_manifest'));
    });

    test('13. ManifestUpdater rejects truncated packfile when TOC entry exceeds file length ([HIGH-6])', () async {
      final truncatedPack = File(
        p.join(tempDir.path, 'truncated_corrupt.pack'),
      );
      final fullBytes = packFileV1.readAsBytesSync();
      // Truncate the last 16 bytes of the packfile so the final TOC entry points past EOF
      truncatedPack.writeAsBytesSync(
        Uint8List.sublistView(fullBytes, 0, fullBytes.length - 16),
      );

      final updater = ManifestUpdater(casPool: casPool);
      await expectLater(
        updater.update(manifestFile: manifestFileV1, packFile: truncatedPack),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
