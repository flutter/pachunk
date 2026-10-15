import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'common/archive_util.dart';
import 'common/schema.dart';
import 'src/ffi/crypto_ffi.dart';
import 'xxh3_128.dart';

/// Universal Content-Addressable Storage (CAS) pool for deduplicated chunks.
class CasPool {
  static final RegExp _kValidHashHex = RegExp(r'^[0-9a-fA-F]{32,64}$');

  final Directory storageDir;
  final Map<String, Uint8List> _memoryCache = {};

  CasPool(this.storageDir) {
    if (!storageDir.existsSync()) {
      storageDir.createSync(recursive: true);
    }
  }

  static CasPool inMemory() {
    final temp = Directory.systemTemp.createTempSync('cas_in_memory_');
    return CasPool(temp);
  }

  /// Verifies that [bytes] match [expectedHash] (XXH3-128 for 32-char hex or
  /// SHA-256 for 64-char hex).
  static bool verifyHashMatch(Uint8List bytes, String expectedHash) {
    final clean = cleanHashPrefix(expectedHash.trim()).toLowerCase();
    if (clean.length == 32) {
      return xxh3_128(bytes).toHex().toLowerCase() == clean;
    }
    if (clean.length == 64) {
      return cleanHashPrefix(CryptoFfi.computeSha256(bytes)).toLowerCase() ==
          clean;
    }
    return false;
  }

  String _sanitizeHash(String hash) {
    final clean = cleanHashPrefix(hash.trim());
    if (!_kValidHashHex.hasMatch(clean)) {
      throw ArgumentError.value(
        hash,
        'hash',
        'CAS hash must be a 32..64 character hexadecimal digest',
      );
    }
    return clean.toLowerCase();
  }

  File getEntryFile(String hash) {
    final clean = _sanitizeHash(hash);
    return File(p.join(storageDir.path, clean));
  }

  /// Clears in-memory chunk cache to minimize Dart VM heap retention.
  void clearMemoryCache() {
    _memoryCache.clear();
  }

  /// Stores a chunk in the CAS pool. Returns canonical 'xxh128:<hex32>' hash.
  String putChunk(Uint8List bytes, {bool cacheInMemory = true}) {
    final digest = xxh3_128(bytes);
    final canonicalHash = digest.toString();
    putByHash(canonicalHash, bytes, cacheInMemory: cacheInMemory);
    return canonicalHash;
  }

  /// Stores bytes under an explicit hash identifier ('sha256:<hex>' or 'xxh3:<hex>').
  void putByHash(String hash, Uint8List bytes, {bool cacheInMemory = true}) {
    final clean = _sanitizeHash(hash);
    if (cacheInMemory) {
      _memoryCache[clean] = bytes;
    }
    if (!storageDir.existsSync()) {
      storageDir.createSync(recursive: true);
    }
    final file = File(p.join(storageDir.path, clean));
    if (!file.existsSync() || file.lengthSync() != bytes.length) {
      final tmpFile = File(
        '${file.path}.tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}',
      );
      tmpFile.writeAsBytesSync(bytes);
      ArchiveUtil.atomicRenameWithTombstone(tmpFile, file);
    }
  }

  /// Retrieves entry bytes from the CAS pool by hash ('xxh3:...' or 'sha256:...').
  Uint8List? getByHash(String hash, {bool cacheInMemory = true}) {
    final clean = _sanitizeHash(hash);
    final cached = _memoryCache[clean];
    if (cached != null) return cached;

    final file = File(p.join(storageDir.path, clean));
    if (!file.existsSync()) return null;

    final bytes = file.readAsBytesSync();
    if (!verifyHashMatch(bytes, clean)) {
      try {
        file.deleteSync();
      } catch (_) {}
      return null;
    }
    if (cacheInMemory) {
      _memoryCache[clean] = bytes;
    }
    return bytes;
  }

  /// Alias for getByHash
  Uint8List? getChunk(String hash, {bool cacheInMemory = true}) =>
      getByHash(hash, cacheInMemory: cacheInMemory);

  bool hasEntry(String hash) {
    final clean = _sanitizeHash(hash);
    if (_memoryCache.containsKey(clean)) return true;
    return File(p.join(storageDir.path, clean)).existsSync();
  }

  bool hasChunk(String hash) => hasEntry(hash);

  Iterable<File> _validEntryFiles() {
    if (!storageDir.existsSync()) return const <File>[];
    return storageDir.listSync().whereType<File>().where(
      (f) => _kValidHashHex.hasMatch(p.basename(f.path)),
    );
  }

  int get count => _validEntryFiles().length;

  int get totalStoredBytes => _validEntryFiles().fold<int>(
    0,
    (sum, entity) => sum + entity.lengthSync(),
  );

  /// Deletes an entry from the CAS pool by its hash.
  bool deleteEntry(String hash) {
    final clean = _sanitizeHash(hash);
    _memoryCache.remove(clean);
    final file = File(p.join(storageDir.path, clean));
    if (file.existsSync()) {
      try {
        file.deleteSync();
        return true;
      } catch (_) {}
    }
    return false;
  }

  /// Clears in-memory cache and optionally deletes the storage directory.
  void cleanUp({bool deleteDir = true}) {
    _memoryCache.clear();
    if (!storageDir.existsSync()) return;
    try {
      if (deleteDir) {
        storageDir.deleteSync(recursive: true);
      } else {
        for (final entity in storageDir.listSync()) {
          entity.deleteSync(recursive: true);
        }
      }
    } catch (_) {}
  }

  /// Disposes the CAS pool and deletes the storage directory.
  void dispose() => cleanUp(deleteDir: true);
}
