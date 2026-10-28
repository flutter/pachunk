import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flat_buffers/flat_buffers.dart' as fb;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/xxh3_128.dart';

void main() {
  group('Hash Conversion Utilities', () {
    test('128-bit XXH3 digest to and from BLOB', () {
      const digest = XXH128Digest(0x0123456789ABCDEF, 0xFEDCBA9876543210);
      final blob = digest.toBytes();
      expect(blob.length, equals(16));

      final restored = XXH128Digest.fromBytes(blob);
      expect(restored, equals(digest));
      expect(restored.high, equals(digest.high));
      expect(restored.low, equals(digest.low));
    });

    test('Hex string to bytes and back', () {
      final original = Uint8List.fromList([
        0xDE,
        0xAD,
        0xBE,
        0xEF,
        0x01,
        0x02,
        0xFF,
      ]);
      final hex = bytesToHex(original);
      expect(hex, equals('deadbeef0102ff'));

      final fromHex = hexToBytes(hex);
      expect(fromHex, equals(original));
    });

    test('hashStringToBlob parses various prefixes correctly', () {
      final h128 = 'xxh128:0123456789abcdef0123456789abcdef';
      final b128 = hashStringToBlob(h128);
      expect(b128.length, equals(16));
      expect(blobToHashString(b128), equals(h128));

      final h3 = 'xxh3:0123456789abcdef0123456789abcdef';
      final b3 = hashStringToBlob(h3);
      expect(b3.length, equals(16));

      final h256 =
          'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
      final b256 = hashStringToBlob(h256);
      expect(b256.length, equals(32));
      expect(blobToHashString(b256), equals(h256));
    });

    test('cleanHashPrefix strips prefixes cleanly', () {
      expect(
        cleanHashPrefix('xxh128:0123456789abcdef0123456789abcdef'),
        equals('0123456789abcdef0123456789abcdef'),
      );
      expect(
        cleanHashPrefix('sha256:0123456789abcdef'),
        equals('0123456789abcdef'),
      );
      expect(cleanHashPrefix('0123456789abcdef'), equals('0123456789abcdef'));
    });

    test('Invalid hex throws ArgumentError', () {
      expect(() => hexToBytes('abc'), throwsArgumentError);
      expect(() => hexToBytes('zzzz'), throwsArgumentError);
      expect(() => hexToBytes('../lib/libfoo.dylib'), throwsArgumentError);
      expect(() => hexToBytes('bin/dart'), throwsArgumentError);
    });
  });

  group('XXH3-128 Short Input Collision Resistance & Secret Validation', () {
    test(
      '4-8 byte inputs with overlapping prefixes/suffixes do not collide',
      () {
        final hAbcde = xxh3_128(Uint8List.fromList('abcde'.codeUnits));
        final hAbcdbcde = xxh3_128(Uint8List.fromList('abcdbcde'.codeUnits));
        expect(hAbcde, isNot(equals(hAbcdbcde)));

        final hWxyz = xxh3_128(Uint8List.fromList('wxyz'.codeUnits));
        final hWxyzwxyz = xxh3_128(Uint8List.fromList('wxyzwxyz'.codeUnits));
        expect(hWxyz, isNot(equals(hWxyzwxyz)));

        final zeroDigests = <XXH128Digest>{};
        for (int len = 0; len <= 16; len++) {
          zeroDigests.add(xxh3_128(Uint8List(len)));
        }
        expect(zeroDigests, hasLength(17));
      },
    );

    test(
      'xxh3_128 respects sliced secret offsetInBytes and rejects short secret',
      () {
        final payload = Uint8List.fromList(List.generate(64, (i) => i));
        final paddedSecret = Uint8List(kDefaultSecret.length + 16);
        paddedSecret.setRange(8, 8 + kDefaultSecret.length, kDefaultSecret);
        final slicedSecret = Uint8List.sublistView(
          paddedSecret,
          8,
          8 + kDefaultSecret.length,
        );

        expect(
          xxh3_128(payload, secret: slicedSecret),
          equals(xxh3_128(payload)),
        );
        expect(
          () => xxh3_128(payload, secret: Uint8List(kSecretSizeMin - 1)),
          throwsArgumentError,
        );
      },
    );
  });

  group('FastCDC & FastCdcConfig Validation', () {
    test('FastCdcConfig falls back to safe defaults on degenerate bounds', () {
      final badConfig = FastCdcConfig.fromJson({
        'min_size_bytes': 0,
        'avg_size_bytes': -5,
        'max_size_bytes': 0,
        'pdb_page_size_bytes': 300,
      });
      expect(badConfig.minSize, equals(FastCDC.defaultMinSize));
      expect(badConfig.avgSize, equals(FastCDC.defaultAvgSize));
      expect(badConfig.maxSize, equals(FastCDC.defaultMaxSize));
      expect(badConfig.pdbPageSize, equals(4096));

      final invertedConfig = FastCdcConfig.fromInfoBlock({
        'fastcdc.min_size': '65536',
        'fastcdc.avg_size': '16384',
        'fastcdc.max_size': '8192',
      });
      expect(invertedConfig.minSize, equals(FastCDC.defaultMinSize));
      expect(invertedConfig.avgSize, equals(FastCDC.defaultAvgSize));
      expect(invertedConfig.maxSize, equals(FastCDC.defaultMaxSize));
    });

    test('FastCDC.computeBoundaries rejects invalid size bounds and shift', () {
      final data = Uint8List(1024);
      expect(
        () => FastCDC.computeBoundaries(data, minSize: 0),
        throwsArgumentError,
      );
      expect(
        () => FastCDC.computeBoundaries(
          data,
          minSize: 4096,
          avgSize: 2048,
          maxSize: 8192,
        ),
        throwsArgumentError,
      );
      expect(
        () => FastCDC.computeBoundaries(
          data,
          minSize: 1024,
          avgSize: 4096,
          maxSize: 2048,
        ),
        throwsArgumentError,
      );
      expect(
        () => FastCDC.computeBoundaries(data, shift: -1),
        throwsArgumentError,
      );
      expect(
        () => FastCDC.computeBoundaries(data, shift: 64),
        throwsArgumentError,
      );
      expect(
        () => FastCDC.computeBoundaries(data, gearTable: Uint64List(10)),
        throwsArgumentError,
      );
      expect(() => FastCDC.chunkBytes(data, shift: -1), throwsArgumentError);
      expect(() => FastCDC.chunkBytes(data, shift: 64), throwsArgumentError);
    });

    test('FastCDC.gearTable matches canonical unsigned 64-bit SplitMix64 golden values', () {
      expect(FastCDC.gearTable[0], equals(0xae54d7f999835fc4));
      expect(FastCDC.gearTable[255], equals(0x715991cd93d6b9ef));
      expect(
        FastCDC.buildGearTable(FastCDC.defaultGearSeed),
        equals(FastCDC.gearTable),
      );
      final customTable = FastCDC.buildGearTable(0x123456789abcdef0);
      expect(customTable, isNot(equals(FastCDC.gearTable)));
    });

    test('FastCdcConfig and ManifestFlatBuffer round-trip unsigned 64-bit gear_seed and custom shift', () {
      expect(
        parseFlexibleInt('0x853c49e6748fea9b'),
        equals(FastCDC.defaultGearSeed),
      );
      expect(
        parseFlexibleInt('9600629759793949339'),
        equals(FastCDC.defaultGearSeed),
      );
      expect(parseFlexibleInt('0xffffffffffffffff'), equals(-1));
      expect(parseFlexibleInt('18446744073709551615'), equals(-1));
      expect(parseFlexibleInt('0x10000000000000000'), isNull);
      expect(parseFlexibleInt('0x-1'), isNull);
      expect(parseFlexibleInt('0x+1'), isNull);

      final defaultInfo = BuildInfoBlock.createDefault();
      final defaultCfg = FastCdcConfig.fromInfoBlock(defaultInfo);
      expect(defaultCfg.isDefault, isTrue);
      expect(defaultCfg.gearSeed, equals(FastCDC.defaultGearSeed));
      expect(defaultCfg.shift, equals(FastCDC.defaultShift));
      expect(identical(defaultCfg.gearTable, FastCDC.gearTable), isTrue);

      const customSeed = 0xfeedfacecafebabe;
      final customInfo = BuildInfoBlock.createDefault(
        fastCdcGearSeed: '0xfeedfacecafebabe',
        fastCdcShift: 24,
      );
      final manifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '3.48.0-gear',
        totalUncompressedSize: 16,
        infoBlock: customInfo,
        artifacts: const [],
      );
      final fbBytes = ManifestFlatBuffer.serialize(manifest);
      final restored = ManifestFlatBuffer.deserialize(fbBytes);
      expect(
        restored.infoBlock[BuildInfoBlock.kFastCdcGearSeed],
        equals('0xfeedfacecafebabe'),
      );
      expect(restored.infoBlock[BuildInfoBlock.kFastCdcShift], equals('24'));

      final restoredCfg = FastCdcConfig.fromInfoBlock(restored.infoBlock);
      expect(restoredCfg.gearSeed, equals(customSeed));
      expect(restoredCfg.shift, equals(24));
      expect(restoredCfg.isDefault, isFalse);
      expect(identical(restoredCfg.gearTable, restoredCfg.gearTable), isTrue);
      expect(restoredCfg.gearTable, equals(FastCDC.buildGearTable(customSeed)));
      expect(
        FastCdcConfig.fromJson(restoredCfg.toJson()).gearSeed,
        equals(customSeed),
      );
      expect(FastCdcConfig.fromJson(restoredCfg.toJson()).shift, equals(24));

      // Verify typed FastCdcConfigFb sub-table (without entries vector fallback)
      // formats unsigned 64-bit hex with MSB=1 (0x853c49e6748fea9b) without a minus sign
      final builder = fb.Builder(initialSize: 256);
      builder.startTable(9);
      builder.addUint64(1, FastCDC.defaultGearSeed);
      builder.addUint32(7, 20);
      final fastcdcOff = builder.endTable();
      builder.startTable(9);
      builder.addOffset(0, fastcdcOff);
      final rootOff = builder.endTable();
      builder.finish(rootOff, BuildMetadataFlatBuffer.fileIdentifier);
      final subTableOnly = BuildMetadataFlatBuffer.deserialize(builder.buffer);
      expect(
        subTableOnly.infoBlock[BuildInfoBlock.kFastCdcGearSeed],
        equals('0x853c49e6748fea9b'),
      );
      expect(
        subTableOnly.infoBlock[BuildInfoBlock.kFastCdcShift],
        equals('20'),
      );
      final subTableCfg = FastCdcConfig.fromInfoBlock(subTableOnly.infoBlock);
      expect(subTableCfg.gearSeed, equals(FastCDC.defaultGearSeed));
      expect(subTableCfg.shift, equals(20));

      // Out-of-range shifts or shifts where shift + mask.bitLength > 64 fall back to defaultShift (16)
      expect(
        FastCdcConfig.fromInfoBlock({'fastcdc.shift': '64'}).shift,
        equals(FastCDC.defaultShift),
      );
      expect(
        FastCdcConfig.fromInfoBlock({'fastcdc.shift': '-5'}).shift,
        equals(FastCDC.defaultShift),
      );
      expect(
        FastCdcConfig.fromInfoBlock({'fastcdc.shift': '50'}).shift,
        equals(FastCDC.defaultShift),
      );
    });

    test('FastCdcConfig.namedProfiles exposes c4k, c8k, c12k, c16k, c24k, c32k and round-trips min/avg/max/masks', () {
      const expectedKeys = [
        't0',
        'c32k',
        'c24k',
        'c16k',
        'c12k',
        'c8k',
        'c4k',
        'c2k',
      ];
      expect(FastCdcConfig.namedProfiles.keys, containsAll(expectedKeys));
      expect(FastCdcConfig.c24k, equals(FastCdcConfig.t0));
      expect(
        FastCdcConfig.c12k,
        equals(
          const FastCdcConfig(
            minSize: 3072,
            avgSize: 10106,
            maxSize: 49152,
            maskS: 0xFFFF,
            maskL: 0x0FFF,
          ),
        ),
      );

      for (final entry in FastCdcConfig.namedProfiles.entries) {
        final cfg = entry.value;
        expect(cfg.validationError, isNull, reason: entry.key);
        final info = BuildInfoBlock.createDefault(fastCdcConfig: cfg);
        expect(
          FastCdcConfig.fromInfoBlock(info),
          equals(cfg),
          reason: '${entry.key} info_block round-trip',
        );
        final fbBytes = ManifestFlatBuffer.serialize(
          ReleaseManifest(
            manifestVersion: '2.0',
            releaseId: '3.50.0-${entry.key}',
            totalUncompressedSize: 0,
            infoBlock: info,
            artifacts: const [],
          ),
        );
        final restored = ManifestFlatBuffer.deserialize(fbBytes);
        expect(
          FastCdcConfig.fromInfoBlock(restored.infoBlock),
          equals(cfg),
          reason: '${entry.key} FlatBuffer round-trip',
        );
      }
    });

    test('FastCdcConfig.fromInfoBlock with custom fallback handles unrecorded blocks and canonicalizes legacy t0 blocks', () {
      const c8k = FastCdcConfig.c8k;

      // 1. Returns fallback when infoBlock is null, empty, or lacks any fastcdc.* keys
      expect(FastCdcConfig.fromInfoBlock(null, fallback: c8k), equals(c8k));
      expect(FastCdcConfig.fromInfoBlock(const {}, fallback: c8k), equals(c8k));
      expect(
        FastCdcConfig.fromInfoBlock(const {'version': '1.0.0'}, fallback: c8k),
        equals(c8k),
      );

      // 2. Legacy unstamped t0 block canonicalizes 0x7ff8/0x3ff8 to 0x7fff/0x0fff
      // even when fallback is a non-t0 config (e.g. c8k)
      final legacyT0 = FastCdcConfig.fromInfoBlock(const {
        'fastcdc.min_size': '4096',
        'fastcdc.avg_size': '32768',
        'fastcdc.max_size': '262144',
        'fastcdc.mask_s': '0x7ff8',
        'fastcdc.mask_l': '0x3ff8',
      }, fallback: c8k);
      expect(legacyT0.maskS, equals(0x7fff));
      expect(legacyT0.maskL, equals(0x0fff));
      expect(legacyT0.minSize, equals(4096));
      expect(legacyT0.avgSize, equals(32768));
      expect(legacyT0.maxSize, equals(262144));
    });
  });

  group('Path Double-Encoding', () {
    test('kPathSeparatorUnit is ASCII Unit Separator 0x1F', () {
      expect(kPathSeparatorUnit, equals('\x1F'));
      expect(kPathSeparatorUnit.codeUnitAt(0), equals(0x1F));
    });

    test('isArchivePath accurately identifies double-encoded paths', () {
      expect(isArchivePath('flutter.jar'), isFalse);
      expect(isArchivePath('flutter.jar\x1Fclasses.dex'), isTrue);
      expect(isArchivePath('engine.zip\x1Flib/libflutter.so'), isTrue);
    });

    test('encodeArchivePath and decodeArchivePath round-trip cleanly', () {
      const parent = 'bin/cache/artifacts/engine/android-arm/flutter.jar';
      const internal = 'lib/armeabi-v7a/libflutter.so';

      final encoded = encodeArchivePath(parent, internal);
      expect(encoded, equals('$parent\x1F$internal'));

      final decoded = decodeArchivePath(encoded);
      expect(decoded.archivePath, equals(parent));
      expect(decoded.internalPath, equals(internal));
    });

    test('encodeArchivePath normalizes Windows backslashes in both paths', () {
      final encoded = encodeArchivePath(
        r'bin\cache\engine\flutter.jar',
        r'lib\armeabi-v7a\libflutter.so',
      );
      expect(
        encoded,
        equals('bin/cache/engine/flutter.jar\x1Flib/armeabi-v7a/libflutter.so'),
      );
    });

    test('decodeArchivePath throws ArgumentError on unencoded path', () {
      expect(
        () => decodeArchivePath('plain_file.txt'),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('Path Sanitization & Zip-Slip Protection', () {
    test(
      'sanitizeArchiveEntryName rejects traversal and directory entries',
      () {
        expect(
          sanitizeArchiveEntryName('lib/main.dart'),
          equals('lib/main.dart'),
        );
        expect(
          sanitizeArchiveEntryName(r'lib\src\app.dart'),
          equals('lib/src/app.dart'),
        );
        expect(
          sanitizeArchiveEntryName('/leading/slash.txt'),
          equals('leading/slash.txt'),
        );
        expect(sanitizeArchiveEntryName('../escape.txt'), isNull);
        expect(sanitizeArchiveEntryName('../../etc/passwd'), isNull);
        expect(sanitizeArchiveEntryName('foo/../../bar.txt'), isNull);
        expect(sanitizeArchiveEntryName(r'..\windows_escape.dll'), isNull);
        expect(
          sanitizeArchiveEntryName(r'C:\Windows\system32\cmd.exe'),
          isNull,
        );
        expect(sanitizeArchiveEntryName('dir/'), isNull);
        expect(sanitizeArchiveEntryName(''), isNull);
        expect(sanitizeArchiveEntryName('bad\x00file.txt'), isNull);
      },
    );

    test('sanitizeRelativePath rejects path traversal, absolute paths, and escaping symlinks', () {
      final tempDir = Directory.systemTemp.createTempSync('sanitize_test_');
      final rootDir = Directory(p.join(tempDir.path, 'sdk'))..createSync();
      final outsideDir = Directory(p.join(tempDir.path, 'outside'))
        ..createSync();
      try {
        expect(
          sanitizeRelativePath(rootDir.path, 'bin/flutter'),
          equals(p.join(rootDir.path, 'bin/flutter')),
        );
        expect(
          sanitizeRelativePath(
            rootDir.path,
            'bin/cache/FlutterMacOS.framework/FlutterMacOS',
            symlinkTarget: 'Versions/Current/FlutterMacOS',
          ),
          equals(
            p.join(
              rootDir.path,
              'bin/cache/FlutterMacOS.framework/FlutterMacOS',
            ),
          ),
        );

        expect(
          () => sanitizeRelativePath(rootDir.path, '../outside/pwn.txt'),
          throwsArgumentError,
        );
        expect(
          () => sanitizeRelativePath(rootDir.path, '/etc/passwd'),
          throwsArgumentError,
        );
        expect(
          () => sanitizeRelativePath(
            rootDir.path,
            'bin/evil_link',
            symlinkTarget: '../../outside/secret.txt',
          ),
          throwsArgumentError,
        );
        expect(
          () => sanitizeRelativePath(
            rootDir.path,
            'bin/abs_link',
            symlinkTarget: '/etc/shadow',
          ),
          throwsArgumentError,
        );

        // Ancestor symlink escaping rootDir on disk
        if (!Platform.isWindows) {
          Link(p.join(rootDir.path, 'escaped_dir')).createSync(outsideDir.path);
          expect(
            () => sanitizeRelativePath(rootDir.path, 'escaped_dir/payload.txt'),
            throwsArgumentError,
          );

          // Broken ancestor symlink escaping rootDir on disk (must throw ArgumentError, not FileSystemException)
          Link(p.join(rootDir.path, 'broken_escaped_dir'))
              .createSync('../outside/nonexistent_dir');
          expect(
            () => sanitizeRelativePath(
              rootDir.path,
              'broken_escaped_dir/payload.txt',
            ),
            throwsArgumentError,
          );

          // Existing destination symlink escaping rootDir when symlinkTarget == null
          Link(p.join(rootDir.path, 'existing_evil_file_link'))
              .createSync('../outside/target.txt');
          expect(
            () => sanitizeRelativePath(rootDir.path, 'existing_evil_file_link'),
            throwsArgumentError,
          );

          // Multi-hop chained broken symlinks escaping rootDir
          Link(p.join(rootDir.path, 'chain_b'))
              .createSync('../outside/nonexistent');
          Link(p.join(rootDir.path, 'chain_a')).createSync('chain_b');
          expect(
            () => sanitizeRelativePath(rootDir.path, 'chain_a'),
            throwsArgumentError,
          );
          expect(
            () => sanitizeRelativePath(rootDir.path, 'chain_a/payload.txt'),
            throwsArgumentError,
          );

          // Symlink cycle (ELOOP: loop_a -> loop_b -> loop_a)
          Link(p.join(rootDir.path, 'loop_a')).createSync('loop_b');
          Link(p.join(rootDir.path, 'loop_b')).createSync('loop_a');
          expect(
            () => sanitizeRelativePath(rootDir.path, 'loop_a'),
            throwsArgumentError,
          );
          expect(
            () => sanitizeRelativePath(rootDir.path, 'loop_a/payload.txt'),
            throwsArgumentError,
          );

          // Relative symlinkTarget inside a shallower symlinked ancestor directory
          Directory(p.join(rootDir.path, 'x')).createSync();
          Directory(p.join(rootDir.path, 'a', 'b')).createSync(recursive: true);
          Link(p.join(rootDir.path, 'a', 'b', 'c')).createSync('../../x');
          expect(
            () => sanitizeRelativePath(
              rootDir.path,
              'a/b/c/evil_link',
              symlinkTarget: '../../outside/secret.txt',
            ),
            throwsArgumentError,
          );
          expect(
            sanitizeRelativePath(
              rootDir.path,
              'a/b/c/safe_link',
              symlinkTarget: '../safe_target.txt',
            ),
            equals(p.join(rootDir.path, 'a', 'b', 'c', 'safe_link')),
          );
        }
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('ArchiveUtil.unrollArchive and unrollTar strip Zip-Slip traversal entries', () async {
      final entries = [
        ArchiveEntry(
          name: 'safe/file.txt',
          data: Uint8List.fromList([1, 2, 3]),
        ),
        ArchiveEntry(name: '../evil.txt', data: Uint8List.fromList([4, 5, 6])),
        ArchiveEntry(
          name: 'a/../../root.txt',
          data: Uint8List.fromList([7, 8]),
        ),
      ];
      expect(
        () => ArchiveUtil.createDeterministicZip(entries),
        throwsArgumentError,
      );
      await expectLater(
        ArchiveUtil.createDeterministicZipParallel(entries),
        throwsArgumentError,
      );
      expect(() => ArchiveUtil.createTar(entries), throwsArgumentError);

      final zipBytes = ArchiveUtil.createDeterministicZip(
        entries,
        allowUnsafeEntryNames: true,
      );
      final unrolledZip = ArchiveUtil.unrollArchive(zipBytes);
      expect(
        unrolledZip.map((e) => e.name).toList(),
        equals(['safe/file.txt']),
      );

      final tarBytes = ArchiveUtil.createTar(
        entries,
        allowUnsafeEntryNames: true,
      );
      final unrolledTar = ArchiveUtil.unrollTar(tarBytes);
      expect(
        unrolledTar.map((e) => e.name).toList(),
        equals(['safe/file.txt']),
      );
    });

    test('ArchiveUtil.createDeterministicZip matches computeDeterministicZipSummary on leading slashes and dot segments', () {
      final entries = [
        ArchiveEntry(
          name: '/leading/slash.txt',
          data: Uint8List.fromList([10, 20, 30]),
        ),
        ArchiveEntry(
          name: 'nested/./clean.txt',
          data: Uint8List.fromList([40, 50, 60]),
        ),
      ];
      final zipBytes = ArchiveUtil.createDeterministicZip(entries);
      final summary = ArchiveUtil.computeDeterministicZipSummary(entries);
      expect(zipBytes.length, equals(summary.finalSize));
      expect(
        'sha256:${crypto.sha256.convert(zipBytes)}',
        equals(summary.finalHash),
      );
    });

    test('ZeroCasEngine.upgrade blocks manifest path traversal and symlink escapes', () async {
      final tempDir = Directory.systemTemp.createTempSync('zerocas_sec_');
      final sdkDir = Directory(p.join(tempDir.path, 'sdk'))..createSync();
      try {
        final payload = Uint8List.fromList('safe content'.codeUnits);
        final chunkHash = xxh3_128(payload).toString();
        final manifest = ReleaseManifest(
          releaseId: '3.47.4-sec',
          totalUncompressedSize: payload.length,
          artifacts: [
            ManifestArtifact(
              path: '../escaped_from_manifest.txt',
              routingType: 'cdc',
              finalSize: payload.length,
              finalHash: 'sha256:00',
              chunks: [ManifestChunk(hash: chunkHash, size: payload.length)],
            ),
            ManifestArtifact(
              path: 'bin/evil_symlink',
              routingType: 'symlink',
              finalSize: 0,
              finalHash: 'symlink:../../outside_target',
            ),
            ManifestArtifact(
              path: 'bin/bundle.jar',
              routingType: 'archive',
              finalSize: 100,
              finalHash: 'sha256:00',
            ),
            ManifestArtifact(
              path: 'bin/bundle.jar\x1Fsafe.txt',
              routingType: 'cdc',
              finalSize: payload.length,
              finalHash: 'sha256:00',
              chunks: [ManifestChunk(hash: chunkHash, size: payload.length)],
            ),
            ManifestArtifact(
              path: 'bin/bundle.jar\x1F../evil_member.txt',
              routingType: 'cdc',
              finalSize: payload.length,
              finalHash: 'sha256:00',
              chunks: [ManifestChunk(hash: chunkHash, size: payload.length)],
            ),
          ],
        );

        final result = await ZeroCasEngine().upgrade(
          targetDir: sdkDir,
          targetManifest: manifest,
          preloadedChunks: {chunkHash: payload},
        );

        expect(result.errors, hasLength(3));
        expect(
          File(p.join(tempDir.path, 'escaped_from_manifest.txt')).existsSync(),
          isFalse,
        );
        expect(
          FileSystemEntity.isLinkSync(p.join(sdkDir.path, 'bin/evil_symlink')),
          isFalse,
        );
        expect(
          File(p.join(sdkDir.path, 'bin/bundle.jar')).existsSync(),
          isFalse,
        );
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });
  });

  group('LocalChunkSlice', () {
    test('LocalChunkSlice stores properties correctly', () {
      final slice = LocalChunkSlice(
        filePath: '/tmp/test.bin',
        offset: 1024,
        size: 4096,
        hash: 'xxh128:abcdef',
      );
      expect(slice.filePath, equals('/tmp/test.bin'));
      expect(slice.offset, equals(1024));
      expect(slice.size, equals(4096));
      expect(slice.hash, equals('xxh128:abcdef'));
    });
  });

  group('RoutingType & ManifestArtifact.route (Section 6.2)', () {
    test('RoutingType.fromString roundtrips all valid routing types and rejects unknown', () {
      for (final rt in RoutingType.values) {
        expect(RoutingType.fromString(rt.value), equals(rt));
        expect(RoutingType.tryParse(rt.value), equals(rt));
      }
      expect(RoutingType.tryParse('unknown_type'), isNull);
      expect(
        () => RoutingType.fromString('unknown_type'),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('ManifestArtifact.route exposes strongly-typed RoutingType', () {
      final artifact = ManifestArtifact(
        path: 'bin/cache/flutter_tester',
        finalSize: 1024,
        finalHash: 'xxh128:00112233445566778899aabbccddeeff',
        routingType: RoutingType.normalizedCdc.value,
      );
      expect(artifact.route, equals(RoutingType.normalizedCdc));
    });

    test('BuildInfoBlock.createDefault uses FastCDC.kGearSeedHex (0x853c49e6748fea9b) and extractArchivePrefix decodes container path', () {
      expect(FastCDC.kGearSeedHex, equals('0x853c49e6748fea9b'));
      final info = BuildInfoBlock.createDefault();
      expect(
        info[BuildInfoBlock.kFastCdcGearSeed],
        equals('0x853c49e6748fea9b'),
      );
      final encoded = encodeArchivePath(
        'bin/cache/foo.jar',
        'META-INF/MANIFEST.MF',
      );
      expect(extractArchivePrefix(encoded), equals('bin/cache/foo.jar'));
    });
  });
}
