import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pachunk/common/fast_path_cache.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/ffi/crypto_ffi.dart';
import 'package:pachunk/src/ffi/posix_ffi.dart';
import 'package:pachunk/xxh3_128.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _path = 'bin/tool';

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

/// A single-chunk manifest for [_path], so preloading derives an xxh3 too.
ReleaseManifest _manifest({
  required int size,
  required String finalHash,
  String? chunkHash,
}) => ReleaseManifest(
  releaseId: 'test',
  totalUncompressedSize: size,
  artifacts: [
    ManifestArtifact(
      path: _path,
      routingType: 'blob',
      finalSize: size,
      finalHash: finalHash,
      chunks: chunkHash == null
          ? null
          : [ManifestChunk(hash: chunkHash, size: size)],
    ),
  ],
);

void main() {
  late Directory tmp;
  late File file;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fast_path_cache_test_');
    file = File(p.join(tmp.path, 'tool'));
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  group('[MEDIUM-1] unverified manifest preload', () {
    final original = _bytes('original-content');
    final tampered = _bytes('tampered-content');
    final originalSha = CryptoFfi.computeSha256(original);
    final originalXxh3 = 'xxh128:${xxh3_128(original).toHex()}';

    setUp(() {
      expect(tampered.length, original.length);
      file.writeAsBytesSync(tampered);
    });

    test('same-size different content is not unchanged even when trusting '
        'the preload (sha256 expected)', () {
      final cache = FastPathCache()
        ..preloadFromManifest(
          _manifest(size: original.length, finalHash: originalSha),
        );
      final preloaded = cache.getEntry(_path)!;
      expect(preloaded.mtimeUs, isNull);
      expect(preloaded.isVerified, isFalse);

      final unchanged = cache.isFileUnchanged(
        relativePath: _path,
        expectedSize: original.length,
        expectedHash: originalSha,
        file: file,
        trustManifestPreload: true,
      );

      expect(unchanged, isFalse);
      final after = cache.getEntry(_path)!;
      expect(after.mtimeUs, isNull, reason: 'mismatch must not anchor mtime');
      expect(after.isVerified, isFalse);
    });

    test('same-size different content is not unchanged even when trusting '
        'the preload (xxh3 expected)', () {
      final cache = FastPathCache()
        ..preloadFromManifest(
          _manifest(
            size: original.length,
            finalHash: originalSha,
            chunkHash: originalXxh3,
          ),
        );

      final unchanged = cache.isFileUnchanged(
        relativePath: _path,
        expectedSize: original.length,
        expectedHash: originalXxh3,
        file: file,
        trustManifestPreload: true,
      );

      expect(unchanged, isFalse);
      expect(cache.getEntry(_path)!.isVerified, isFalse);
    });

    test('genuine content is hashed once, then anchored as verified', () {
      file.writeAsBytesSync(original);
      final cache = FastPathCache()
        ..preloadFromManifest(
          _manifest(size: original.length, finalHash: originalSha),
        );

      final unchanged = cache.isFileUnchanged(
        relativePath: _path,
        expectedSize: original.length,
        expectedHash: originalSha,
        file: file,
        trustManifestPreload: true,
      );

      expect(unchanged, isTrue);
      final anchored = cache.getEntry(_path)!;
      expect(anchored.isVerified, isTrue);
      expect(anchored.mtimeUs, file.statSync().modified.microsecondsSinceEpoch);
      expect(anchored.sha256, originalSha);
    });

    test('xxh3 match on an unverified entry does not promote its sha256', () {
      file.writeAsBytesSync(original);
      final bogusSha = 'sha256:${'ab' * 32}';
      final cache = FastPathCache()
        ..preloadFromManifest(
          _manifest(
            size: original.length,
            finalHash: bogusSha,
            chunkHash: originalXxh3,
          ),
        );
      expect(cache.getEntry(_path)!.sha256, bogusSha);

      // Disk xxh3 equals the cached (manifest) xxh3, but the manifest sha256
      // was never verified: the real sha256 must be computed.
      expect(
        cache.isFileUnchanged(
          relativePath: _path,
          expectedSize: original.length,
          expectedHash: bogusSha,
          file: file,
        ),
        isFalse,
      );

      // A genuine xxh3 verification anchors the entry without carrying over
      // the unverified manifest sha256.
      expect(
        cache.isFileUnchanged(
          relativePath: _path,
          expectedSize: original.length,
          expectedHash: originalXxh3,
          file: file,
        ),
        isTrue,
      );
      final anchored = cache.getEntry(_path)!;
      expect(anchored.isVerified, isTrue);
      expect(anchored.sha256, isNull);

      // Still rejected via the verified-digest path.
      expect(
        cache.isFileUnchanged(
          relativePath: _path,
          expectedSize: original.length,
          expectedHash: bogusSha,
          file: file,
        ),
        isFalse,
      );
    });

    test('preload does not graft a manifest sha256 onto a verified entry', () {
      file.writeAsBytesSync(original);
      final bogusSha = 'sha256:${'cd' * 32}';
      final mtimeUs = file.statSync().modified.microsecondsSinceEpoch;
      final cache = FastPathCache()
        ..updateEntry(
          path: _path,
          size: original.length,
          xxh3Hex: xxh3_128(original).toHex(),
          mtimeUs: mtimeUs,
        )
        ..preloadFromManifest(
          _manifest(size: original.length, finalHash: bogusSha),
        );

      final merged = cache.getEntry(_path)!;
      expect(merged.isVerified, isTrue);
      expect(merged.sha256, isNull);
      expect(merged.mtimeUs, mtimeUs);

      expect(
        cache.isFileUnchanged(
          relativePath: _path,
          expectedSize: original.length,
          expectedHash: bogusSha,
          file: file,
          trustManifestPreload: true,
        ),
        isFalse,
      );
    });

    test('unverified manifest hashes are not laundered through save/load', () {
      final bogusSha = 'sha256:${'ef' * 32}';
      final cacheFile = File(p.join(tmp.path, '.fast_cache.fb'));
      FastPathCache()
        ..preloadFromManifest(
          _manifest(
            size: tampered.length,
            finalHash: bogusSha,
            chunkHash: 'xxh128:${xxh3_128(tampered).toHex()}',
          ),
        )
        ..saveToFile(cacheFile);

      final reloaded = FastPathCache.loadFromFile(cacheFile);
      final entry = reloaded.getEntry(_path)!;
      expect(entry.sha256, isNull);
      expect(entry.xxh3Hex, isEmpty);
      expect(
        reloaded.isFileUnchanged(
          relativePath: _path,
          expectedSize: tampered.length,
          expectedHash: bogusSha,
          file: file,
        ),
        isFalse,
      );
    });
  });

  group('saveToFile', () {
    FastPathCache sampleCache() => FastPathCache()
      ..updateEntry(
        path: 'a/b.bin',
        size: 42,
        xxh3Hex: '00112233445566778899aabbccddeeff',
        sha256: 'sha256:${'12' * 32}',
        mode: 0x1ED,
        mtimeUs: 1700000000000000,
        chunkCoords: const [
          FastPathChunkCoord(
            hash: 'xxh128:ffeeddccbbaa99887766554433221100',
            offset: 0,
            length: 42,
          ),
        ],
        cachedChunks: const {'k': 'djE='},
        refsHash: 'refs',
        compressedRefs: 'cmVmcw==',
      );

    test('round-trips via loadFromFile and leaves no temp file', () {
      final cacheFile = File(p.join(tmp.path, '.fast_cache.fb'));
      final cache = sampleCache();
      cache.saveToFile(cacheFile);
      // Overwrite an existing cache file as well.
      cache.saveToFile(cacheFile);

      expect(
        tmp.listSync().map((e) => p.basename(e.path)),
        equals(['.fast_cache.fb']),
      );
      final reloaded = FastPathCache.loadFromFile(cacheFile);
      expect(jsonEncode(reloaded.toJson()), equals(jsonEncode(cache.toJson())));
      expect(cacheFile.readAsBytesSync(), equals(cache.serializeFlatBuffer()));
    });

    test('normalizes an existing parent directory to 0755, never 0777', () {
      final parent = Directory(p.join(tmp.path, 'cache_dir'))..createSync();
      PosixFfi.chmod(parent.path, 0x1FF);
      sampleCache().saveToFile(File(p.join(parent.path, '.fast_cache.fb')));

      final perms = parent.statSync().mode & 0x1FF;
      expect(perms, isNot(0x1FF));
      expect(perms, 0x1ED);
    }, testOn: '!windows');

    test('removes the temp file when the commit fails', () {
      // A directory at the destination path makes the rename fail.
      final dest = Directory(p.join(tmp.path, '.fast_cache.fb'))..createSync();
      sampleCache().saveToFile(File(dest.path));

      expect(
        tmp.listSync().map((e) => p.basename(e.path)),
        equals(['.fast_cache.fb']),
      );
      expect(FileSystemEntity.isDirectorySync(dest.path), isTrue);
    });
  });
}
