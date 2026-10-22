import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flat_buffers/flat_buffers.dart' as fb;
import 'package:path/path.dart' as p;

import '../manifest_model.dart';
import '../src/ffi/crypto_ffi.dart';
import '../src/ffi/posix_ffi.dart';
import '../xxh3_128.dart';
import 'archive_util.dart' show ArchiveUtil;
import 'flatbuffer_reader.dart';
import 'schema.dart';

/// Lightweight chunk coordinate `(hash, offset, length)` stored in [FastPathEntry].
class FastPathChunkCoord {
  final String hash;
  final int offset;
  final int length;

  const FastPathChunkCoord({
    required this.hash,
    required this.offset,
    required this.length,
  });

  factory FastPathChunkCoord.fromJson(Map<String, dynamic> json) =>
      FastPathChunkCoord(
        hash: json['hash'] as String,
        offset: (json['offset'] as num).toInt(),
        length: (json['length'] as num).toInt(),
      );

  Map<String, dynamic> toJson() => {
    'hash': hash,
    'offset': offset,
    'length': length,
  };
}

/// An entry in the deterministic fast-path cache.
/// Uses (path, size, xxh3_128) and lightweight chunk coordinates.
class FastPathEntry {
  final String path;
  final int size;
  final String xxh3Hex;
  final String? sha256;
  final int? mode;
  final List<FastPathChunkCoord>? chunkCoords;
  final Map<String, String>? cachedChunks;
  final String? refsHash;
  final String? compressedRefs;
  final Map<String, FastPathEntry>? archiveMembers;
  final int? mtimeUs;
  final bool isVerified;

  FastPathEntry({
    required this.path,
    required this.size,
    required this.xxh3Hex,
    this.sha256,
    this.mode,
    this.chunkCoords,
    this.cachedChunks,
    this.refsHash,
    this.compressedRefs,
    this.archiveMembers,
    this.mtimeUs,
    this.isVerified = true,
  });

  Map<String, Uint8List> getDecodedChunks() {
    if (cachedChunks == null || cachedChunks!.isEmpty) return const {};
    final result = <String, Uint8List>{};
    for (final e in cachedChunks!.entries) {
      try {
        result[e.key] = base64Decode(e.value);
      } catch (_) {}
    }
    return result;
  }

  Uint8List? getDecodedRefs() {
    if (compressedRefs == null || compressedRefs!.isEmpty) return null;
    try {
      return base64Decode(compressedRefs!);
    } catch (_) {
      return null;
    }
  }

  factory FastPathEntry.fromJson(Map<String, dynamic> json) {
    Map<String, FastPathEntry>? members;
    if (json['members'] is Map<String, dynamic>) {
      members = (json['members'] as Map<String, dynamic>).map(
        (k, v) =>
            MapEntry(k, FastPathEntry.fromJson(v as Map<String, dynamic>)),
      );
    }
    Map<String, String>? chunks;
    if (json['chunks'] is Map<String, dynamic>) {
      chunks = (json['chunks'] as Map<String, dynamic>).map(
        (k, v) => MapEntry(k, v as String),
      );
    }
    List<FastPathChunkCoord>? coords;
    if (json['chunk_coords'] is List) {
      coords = (json['chunk_coords'] as List)
          .whereType<Map<String, dynamic>>()
          .map(FastPathChunkCoord.fromJson)
          .toList();
    }
    return FastPathEntry(
      path: json['path'] as String,
      size: (json['size'] as num).toInt(),
      xxh3Hex: json['xxh3'] as String,
      sha256: json['sha256'] as String?,
      mode: json['mode'] != null ? (json['mode'] as num).toInt() : null,
      chunkCoords: coords,
      cachedChunks: chunks,
      refsHash: json['refs_hash'] as String?,
      compressedRefs: json['compressed_refs'] as String?,
      archiveMembers: members,
      mtimeUs: json['mtime_us'] != null
          ? (json['mtime_us'] as num).toInt()
          : null,
      isVerified: true,
    );
  }

  Map<String, dynamic> toJson() => {
    'path': path,
    'size': size,
    'xxh3': xxh3Hex,
    if (sha256 != null) 'sha256': sha256,
    if (mode != null) 'mode': mode,
    if (mtimeUs != null) 'mtime_us': mtimeUs,
    if (chunkCoords != null && chunkCoords!.isNotEmpty)
      'chunk_coords': chunkCoords!.map((c) => c.toJson()).toList(),
    if (cachedChunks != null && cachedChunks!.isNotEmpty)
      'chunks': cachedChunks,
    if (refsHash != null) 'refs_hash': refsHash,
    if (compressedRefs != null) 'compressed_refs': compressedRefs,
    if (archiveMembers != null && archiveMembers!.isNotEmpty)
      'members': archiveMembers!.map((k, v) => MapEntry(k, v.toJson())),
  };
}

/// Fast-Path Cache indexing local files by `(path, size, xxh3_128)`.
/// Serializes to binary FlatBuffer format (`FPC1`) for zero-copy reads and compact binary storage.
class FastPathCache {
  static const String fileIdentifier = 'FPC1';

  final Map<String, FastPathEntry> _entries = {};

  /// FastCDC parameters that every cached chunk coordinate was computed with,
  /// or `null` for caches written before this stamp existed.
  ///
  /// Persisted in `.fast_cache.fb` (root table field 2) so a client trusts
  /// cached coordinates only for an upgrade that uses the same config; call
  /// [clearChunkCoordinates] when the config changes.
  FastCdcConfig? fastCdcConfig;

  FastPathCache();

  factory FastPathCache.fromJson(Map<String, dynamic> json) {
    final cache = FastPathCache();
    final entriesList = json['entries'] as List?;
    if (entriesList != null) {
      for (final e in entriesList) {
        if (e is Map<String, dynamic>) {
          final entry = FastPathEntry.fromJson(e);
          cache._entries[entry.path] = entry;
        }
      }
    }
    final stamp = json['fastcdc'];
    if (stamp is Map<String, dynamic>) {
      cache.fastCdcConfig = FastCdcConfig.fromInfoBlock({
        for (final e in stamp.entries)
          if (e.value is String) e.key: e.value as String,
      });
    }
    return cache;
  }

  /// Loads fast-path cache from [file] if it exists (supporting FlatBuffer 'FPC1' and legacy JSON).
  static FastPathCache loadFromFile(File file) {
    File target = file;
    if (!target.existsSync()) {
      if (target.path.endsWith('.fast_cache.fb')) {
        final legacyJson = File(p.join(target.parent.path, '.fast_cache.json'));
        if (legacyJson.existsSync()) {
          target = legacyJson;
        } else {
          return FastPathCache();
        }
      } else {
        return FastPathCache();
      }
    }
    try {
      final bytes = target.readAsBytesSync();
      if (bytes.length >= 8 &&
          bytes[4] == 0x46 && // 'F'
          bytes[5] == 0x50 && // 'P'
          bytes[6] == 0x43 && // 'C'
          bytes[7] == 0x31) {
        // '1'
        return deserializeFlatBuffer(bytes);
      }
      final jsonStr = utf8.decode(bytes);
      final map = jsonDecode(jsonStr) as Map<String, dynamic>;
      return FastPathCache.fromJson(map);
    } catch (_) {
      return FastPathCache();
    }
  }

  /// Saves the cache contents to [file] atomically as a FlatBuffer binary ('FPC1').
  void saveToFile(File file) {
    _prepareParentDirectory(file.parent);
    final tmpFile = File(
      '${file.path}.tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      tmpFile.writeAsBytesSync(serializeFlatBuffer(), flush: true);
      ArchiveUtil.atomicRenameWithTombstone(tmpFile, file);
    } catch (_) {
      try {
        if (tmpFile.existsSync()) tmpFile.deleteSync();
      } catch (_) {}
    }
  }

  /// Creates [parent] if missing; otherwise normalizes it to `0755` on POSIX
  /// (never world-writable).
  static void _prepareParentDirectory(Directory parent) {
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
      return;
    }
    if (Platform.isWindows) return;
    try {
      PosixFfi.chmod(parent.path, 0x1ED);
    } catch (_) {}
  }

  /// Serializes this [FastPathCache] into a binary FlatBuffer ('FPC1').
  Uint8List serializeFlatBuffer() {
    final builder = fb.Builder(initialSize: 4096);
    final entryOffsets = <int>[];
    for (final entry in _entries.values) {
      entryOffsets.add(_writeEntryFb(builder, entry));
    }
    final entriesVecOffset = entryOffsets.isNotEmpty
        ? builder.writeList(entryOffsets)
        : null;
    final stamp = fastCdcConfig;
    final fastCdcOffset = stamp != null
        ? builder.writeString(jsonEncode(stamp.toInfoBlockEntries()))
        : null;

    builder.startTable(3);
    builder.addUint32(0, 1);
    if (entriesVecOffset != null) {
      builder.addOffset(1, entriesVecOffset);
    }
    _addOptionalOffsetFb(builder, 2, fastCdcOffset);
    final rootOffset = builder.endTable();
    builder.finish(rootOffset, fileIdentifier);
    return builder.buffer;
  }

  /// Deserializes a [FastPathCache] from a binary FlatBuffer ('FPC1').
  static FastPathCache deserializeFlatBuffer(Uint8List bytes) {
    final cache = FastPathCache();
    final bc = FlatBufferTableReader.createBoundedContext(
      bytes,
      fileIdentifier,
    );
    final rootOffset = bc.derefObject(0);
    final entries = FlatBufferTableReader.readTableVector<FastPathEntry>(
      bc,
      rootOffset,
      1,
      _readEntryFb,
    );
    for (final e in entries) {
      cache._entries[e.path] = e;
    }
    cache.fastCdcConfig = _decodeFastCdcStamp(
      FlatBufferTableReader.readStringNullable(bc, rootOffset, 2),
    );
    return cache;
  }

  /// Decodes the JSON `fastcdc.*` info-block stamp, or returns `null` (legacy
  /// cache) when it is absent or unreadable.
  static FastCdcConfig? _decodeFastCdcStamp(String? stamp) {
    if (stamp == null || stamp.isEmpty) return null;
    try {
      final decoded = jsonDecode(stamp);
      if (decoded is! Map<String, dynamic>) return null;
      return FastCdcConfig.fromInfoBlock({
        for (final e in decoded.entries)
          if (e.value is String) e.key: e.value as String,
      });
    } catch (_) {
      return null;
    }
  }

  static bool _isCanonicalLowerHex(String s) {
    if (s.length != 32 && s.length != 64) return false;
    for (int i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      final isDigit = c >= 0x30 && c <= 0x39;
      final isLowerHex = c >= 0x61 && c <= 0x66;
      if (!isDigit && !isLowerHex) return false;
    }
    return true;
  }

  static (int? blobOffset, int? strOffset, int prefixType) _encodeHashFb(
    fb.Builder builder,
    String? hash,
  ) {
    if (hash == null || hash.isEmpty) return (null, null, 0);
    int prefixType = 0;
    String clean = hash;
    if (hash.startsWith('xxh128:')) {
      prefixType = 1;
      clean = hash.substring(7);
    } else if (hash.startsWith('xxh3:')) {
      prefixType = 2;
      clean = hash.substring(5);
    } else if (hash.startsWith('sha256:')) {
      prefixType = 3;
      clean = hash.substring(7);
    }
    if (_isCanonicalLowerHex(clean)) {
      final blob = hexToBytes(clean);
      return (builder.writeListUint8(blob), null, prefixType);
    }
    return (null, builder.writeString(hash), 0);
  }

  static String? _decodeHashFb(
    fb.BufferContext bc,
    int tableOffset,
    int blobField,
    int strField,
    int prefixField,
  ) {
    final blob = FlatBufferTableReader.readUint8Vector(
      bc,
      tableOffset,
      blobField,
    );
    if (blob != null && blob.isNotEmpty) {
      final hex = bytesToHex(blob);
      final prefix = FlatBufferTableReader.readUint8(
        bc,
        tableOffset,
        prefixField,
        0,
      );
      return switch (prefix) {
        1 => 'xxh128:$hex',
        2 => 'xxh3:$hex',
        3 => 'sha256:$hex',
        _ => hex,
      };
    }
    return FlatBufferTableReader.readStringNullable(bc, tableOffset, strField);
  }

  /// Writes [entry] as an `FPC1` entry table.
  ///
  /// Hashes of unverified entries (manifest preloads) are not persisted: every
  /// entry is reloaded as verified, so persisting an unverified manifest hash
  /// would launder it into a locally verified digest. Preloads are rebuilt from
  /// the manifest on the next run.
  static int _writeEntryFb(fb.Builder builder, FastPathEntry entry) {
    final pathOffset = builder.writeString(entry.path);
    final xxh3 = _encodeHashFb(
      builder,
      entry.isVerified ? entry.xxh3Hex : null,
    );
    final sha = _encodeHashFb(builder, entry.isVerified ? entry.sha256 : null);
    final coordsVecOffset = _writeChunkCoordsFb(builder, entry.chunkCoords);
    final refsHashOffset = _writeOptionalString(builder, entry.refsHash);
    final cachedChunksVecOffset = _writeCachedChunksFb(
      builder,
      entry.cachedChunks,
    );
    final compRefsOffset = _writeOptionalString(builder, entry.compressedRefs);
    final membersVecOffset = _writeMembersFb(builder, entry.archiveMembers);

    builder.startTable(15);
    builder.addOffset(0, pathOffset);
    builder.addUint64(1, entry.size);
    _addHashFieldsFb(builder, xxh3, 2, 3, 4);
    _addHashFieldsFb(builder, sha, 5, 6, 7);
    if (entry.mode != null) builder.addUint32(8, entry.mode!);
    if (entry.mtimeUs != null) builder.addUint64(9, entry.mtimeUs!);
    _addOptionalOffsetFb(builder, 10, coordsVecOffset);
    _addOptionalOffsetFb(builder, 11, refsHashOffset);
    _addOptionalOffsetFb(builder, 12, cachedChunksVecOffset);
    _addOptionalOffsetFb(builder, 13, compRefsOffset);
    _addOptionalOffsetFb(builder, 14, membersVecOffset);
    return builder.endTable();
  }

  static int? _writeOptionalString(fb.Builder builder, String? value) =>
      value != null ? builder.writeString(value) : null;

  static void _addOptionalOffsetFb(fb.Builder builder, int field, int? offset) {
    if (offset != null) builder.addOffset(field, offset);
  }

  /// Adds the `(blob, string, prefix)` field triple produced by [_encodeHashFb].
  static void _addHashFieldsFb(
    fb.Builder builder,
    (int?, int?, int) hash,
    int blobField,
    int strField,
    int prefixField,
  ) {
    final (blobOffset, strOffset, prefixType) = hash;
    _addOptionalOffsetFb(builder, blobField, blobOffset);
    _addOptionalOffsetFb(builder, strField, strOffset);
    if (prefixType != 0) builder.addUint8(prefixField, prefixType);
  }

  static int? _writeChunkCoordsFb(
    fb.Builder builder,
    List<FastPathChunkCoord>? coords,
  ) {
    if (coords == null || coords.isEmpty) return null;
    final coordOffsets = <int>[];
    for (final c in coords) {
      final (hBlob, hStr, hPre) = _encodeHashFb(builder, c.hash);
      builder.startTable(5);
      _addOptionalOffsetFb(builder, 0, hBlob);
      builder.addUint64(1, c.offset);
      builder.addUint32(2, c.length);
      _addOptionalOffsetFb(builder, 3, hStr);
      if (hPre != 0) builder.addUint8(4, hPre);
      coordOffsets.add(builder.endTable());
    }
    return builder.writeList(coordOffsets);
  }

  static int? _writeCachedChunksFb(
    fb.Builder builder,
    Map<String, String>? cachedChunks,
  ) {
    if (cachedChunks == null || cachedChunks.isEmpty) return null;
    final chunkOffsets = <int>[];
    for (final kv in cachedChunks.entries) {
      final kOff = builder.writeString(kv.key);
      final vOff = builder.writeString(kv.value);
      builder.startTable(2);
      builder.addOffset(0, kOff);
      builder.addOffset(1, vOff);
      chunkOffsets.add(builder.endTable());
    }
    return builder.writeList(chunkOffsets);
  }

  static int? _writeMembersFb(
    fb.Builder builder,
    Map<String, FastPathEntry>? members,
  ) {
    if (members == null || members.isEmpty) return null;
    final mOffsets = <int>[
      for (final m in members.values) _writeEntryFb(builder, m),
    ];
    return builder.writeList(mOffsets);
  }

  static FastPathEntry _readEntryFb(fb.BufferContext bc, int offset) {
    final path = FlatBufferTableReader.readString(bc, offset, 0, '');
    final size = FlatBufferTableReader.readUint64(bc, offset, 1, 0);
    final xxh3Hex = _decodeHashFb(bc, offset, 2, 3, 4) ?? '';
    final sha256 = _decodeHashFb(bc, offset, 5, 6, 7);
    final mode = FlatBufferTableReader.readUint32Nullable(bc, offset, 8);
    final mtimeUs = FlatBufferTableReader.readUint64Nullable(bc, offset, 9);

    final coordsList =
        FlatBufferTableReader.readTableVector<FastPathChunkCoord>(
          bc,
          offset,
          10,
          (b, o) => FastPathChunkCoord(
            hash: _decodeHashFb(b, o, 0, 3, 4) ?? '',
            offset: FlatBufferTableReader.readUint64(b, o, 1, 0),
            length: FlatBufferTableReader.readUint32(b, o, 2, 0),
          ),
        );

    final refsHash = FlatBufferTableReader.readStringNullable(bc, offset, 11);

    final kvList =
        FlatBufferTableReader.readTableVector<MapEntry<String, String>>(
          bc,
          offset,
          12,
          (b, o) => MapEntry(
            FlatBufferTableReader.readString(b, o, 0, ''),
            FlatBufferTableReader.readString(b, o, 1, ''),
          ),
        );
    final cachedChunks = kvList.isNotEmpty
        ? Map<String, String>.fromEntries(kvList)
        : null;

    final compressedRefs = FlatBufferTableReader.readStringNullable(
      bc,
      offset,
      13,
    );

    final membersList = FlatBufferTableReader.readTableVector<FastPathEntry>(
      bc,
      offset,
      14,
      _readEntryFb,
    );
    final archiveMembers = membersList.isNotEmpty
        ? {for (final m in membersList) m.path: m}
        : null;

    return FastPathEntry(
      path: path,
      size: size,
      xxh3Hex: xxh3Hex,
      sha256: sha256,
      mode: mode,
      mtimeUs: mtimeUs,
      chunkCoords: coordsList.isNotEmpty ? coordsList : null,
      refsHash: refsHash,
      cachedChunks: cachedChunks,
      compressedRefs: compressedRefs,
      archiveMembers: archiveMembers,
      isVerified: true,
    );
  }

  Map<String, dynamic> toJson() => {
    'version': 1,
    if (fastCdcConfig != null) 'fastcdc': fastCdcConfig!.toInfoBlockEntries(),
    'entries': _entries.values.map((e) => e.toJson()).toList(),
  };

  /// Drops every cached chunk coordinate (including archive members') while
  /// keeping the config-independent `(size, xxh3, sha256, mtime)` identity
  /// used by the fast-stat scan.
  ///
  /// Called when the FastCDC config changes: coordinates cut with another
  /// config never match the new chunk hashes, and trusting them would skip
  /// re-chunking the only local donors.
  void clearChunkCoordinates() {
    for (final path in _entries.keys.toList()) {
      _entries[path] = _withoutChunkCoords(_entries[path]!);
    }
  }

  static FastPathEntry _withoutChunkCoords(FastPathEntry e) => FastPathEntry(
    path: e.path,
    size: e.size,
    xxh3Hex: e.xxh3Hex,
    sha256: e.sha256,
    mode: e.mode,
    cachedChunks: e.cachedChunks,
    refsHash: e.refsHash,
    compressedRefs: e.compressedRefs,
    archiveMembers: e.archiveMembers?.map(
      (name, member) => MapEntry(name, _withoutChunkCoords(member)),
    ),
    mtimeUs: e.mtimeUs,
    isVerified: e.isVerified,
  );

  /// Returns the cached entry for [relativePath], or null if absent.
  FastPathEntry? getEntry(String relativePath) => _entries[relativePath];

  /// Inserts or updates an entry in the cache.
  ///
  /// When [sha256] is omitted, a `sha256` already cached for the same content is
  /// carried over only if that entry was verified, so an unverified manifest
  /// hash is never promoted into the resulting verified entry.
  void updateEntry({
    required String path,
    required int size,
    required String xxh3Hex,
    String? sha256,
    int? mode,
    int? mtimeUs,
    List<FastPathChunkCoord>? chunkCoords,
    Map<String, String>? cachedChunks,
    String? refsHash,
    String? compressedRefs,
    Map<String, FastPathEntry>? archiveMembers,
  }) {
    final existing = _entries[path];
    final isSameContent =
        existing != null &&
        existing.xxh3Hex == xxh3Hex &&
        existing.size == size;
    final carriedSha256 = isSameContent && existing.isVerified
        ? existing.sha256
        : null;
    _entries[path] = FastPathEntry(
      path: path,
      size: size,
      xxh3Hex: xxh3Hex,
      sha256: sha256 ?? carriedSha256,
      mode: mode ?? existing?.mode,
      mtimeUs: mtimeUs ?? (isSameContent ? existing.mtimeUs : null),
      chunkCoords: chunkCoords ?? (isSameContent ? existing.chunkCoords : null),
      cachedChunks:
          cachedChunks ?? (isSameContent ? existing.cachedChunks : null),
      refsHash: refsHash ?? (isSameContent ? existing.refsHash : null),
      compressedRefs:
          compressedRefs ?? (isSameContent ? existing.compressedRefs : null),
      archiveMembers:
          archiveMembers ?? (isSameContent ? existing.archiveMembers : null),
      isVerified: true,
    );
  }

  /// Removes an entry from the cache.
  void remove(String relativePath) {
    _entries.remove(relativePath);
  }

  /// Prunes all cached paths that are not present in [validPaths].
  void pruneAbsent(Set<String> validPaths) {
    _entries.removeWhere((k, _) => !validPaths.contains(k));
  }

  /// Preloads entries into the cache from a [ReleaseManifest].
  ///
  /// Pass `includeChunkCoords: false` when [manifest] was chunked with a
  /// different FastCDC config than the upgrade target, so its `cdc` chunk
  /// coordinates are not mistaken for target-config coordinates.
  void preloadFromManifest(
    ReleaseManifest manifest, {
    bool includeChunkCoords = true,
  }) {
    for (final artifact in manifest.artifacts) {
      if (isArchivePath(artifact.path)) continue;
      final existing = _entries[artifact.path];
      if (existing == null) {
        _entries[artifact.path] = _entryFromManifestArtifact(
          artifact,
          includeChunkCoords: includeChunkCoords,
        );
      } else if (existing.size == artifact.finalSize) {
        _entries[artifact.path] = _mergeManifestArtifact(
          existing,
          artifact,
          includeChunkCoords: includeChunkCoords,
        );
      }
    }
  }

  /// Whole-file XXH3 implied by a single-chunk [artifact], or `''`.
  static String _manifestXxh3(ManifestArtifact artifact) {
    final chunks = artifact.chunks;
    if (chunks == null || chunks.length != 1) return '';
    return cleanHashPrefix(chunks.first.hash);
  }

  static String? _manifestSha256(ManifestArtifact artifact) =>
      artifact.finalHash.isNotEmpty ? artifact.finalHash : null;

  /// Contiguous chunk coordinates for a `cdc` [artifact], or null.
  static List<FastPathChunkCoord>? _manifestChunkCoords(
    ManifestArtifact artifact,
  ) {
    final chunks = artifact.chunks;
    if (artifact.routingType != 'cdc' || chunks == null || chunks.isEmpty) {
      return null;
    }
    int off = 0;
    final coords = <FastPathChunkCoord>[];
    for (final c in chunks) {
      coords.add(FastPathChunkCoord(hash: c.hash, offset: off, length: c.size));
      off += c.size;
    }
    return coords;
  }

  /// Builds an unverified entry (no `mtimeUs`) from manifest metadata.
  static FastPathEntry _entryFromManifestArtifact(
    ManifestArtifact artifact, {
    required bool includeChunkCoords,
  }) => FastPathEntry(
    path: artifact.path,
    size: artifact.finalSize,
    xxh3Hex: _manifestXxh3(artifact),
    sha256: _manifestSha256(artifact),
    mode: artifact.mode,
    chunkCoords: includeChunkCoords ? _manifestChunkCoords(artifact) : null,
    refsHash: artifact.normalization?.refsHash,
    isVerified: false,
  );

  /// Fills metadata gaps in [existing] from [artifact].
  ///
  /// Manifest hashes are grafted only onto unverified entries: grafting them
  /// onto a verified entry while keeping `isVerified: true` would let the
  /// stat-only fast path vouch for content that was never hashed locally.
  static FastPathEntry _mergeManifestArtifact(
    FastPathEntry existing,
    ManifestArtifact artifact, {
    required bool includeChunkCoords,
  }) {
    final graftHashes = !existing.isVerified;
    final xxh3Hex = graftHashes && existing.xxh3Hex.isEmpty
        ? _manifestXxh3(artifact)
        : existing.xxh3Hex;
    final sha256 = graftHashes
        ? existing.sha256 ?? _manifestSha256(artifact)
        : existing.sha256;
    return FastPathEntry(
      path: existing.path,
      size: existing.size,
      xxh3Hex: xxh3Hex,
      sha256: sha256,
      mode: existing.mode ?? artifact.mode,
      mtimeUs: existing.mtimeUs,
      chunkCoords:
          existing.chunkCoords ??
          (includeChunkCoords ? _manifestChunkCoords(artifact) : null),
      cachedChunks: existing.cachedChunks,
      refsHash: existing.refsHash ?? artifact.normalization?.refsHash,
      compressedRefs: existing.compressedRefs,
      archiveMembers: existing.archiveMembers,
      isVerified: existing.isVerified,
    );
  }

  /// Checks if [file] exists, matches [expectedSize], and matches [expectedHash].
  /// Utilizes cached (size, xxh3_128, sha256) data for $O(1)$ fast check where possible.
  bool isFileUnchanged({
    required String relativePath,
    required int expectedSize,
    required String expectedHash,
    required File file,
    bool trustManifestPreload = false,
  }) {
    if (!file.existsSync()) return false;
    final stat = file.statSync();
    if (stat.size != expectedSize) return false;

    final expected = _ExpectedHash(expectedHash);
    final entry = _entries[relativePath];
    final cached = (entry != null && entry.size == expectedSize) ? entry : null;
    final currentMtimeUs = stat.modified.microsecondsSinceEpoch;

    // O(1) fast check before reading file bytes when cache entry is verified
    // (or when trustManifestPreload is enabled) and a recorded mtime matches.
    if (cached != null &&
        _canUseStatFastPath(cached, currentMtimeUs, trustManifestPreload)) {
      final fastMatch = _matchCachedHashes(cached, expected);
      if (fastMatch != null) return fastMatch;
    }

    // Read bytes once and compute ultra-fast XXH3-128
    final bytes = file.readAsBytesSync();
    if (bytes.length != expectedSize) return false;
    final xxh3Digest = xxh3_128(bytes).toHex();
    final mode = Platform.isWindows ? null : stat.mode;

    // Check fast cache: if a verified cached XXH3 matches disk XXH3, the disk
    // file is untampered and its cached hashes can be trusted.
    final cachedMatch = _matchVerifiedDigest(cached, xxh3Digest, expected);
    if (cachedMatch != null) {
      if (cachedMatch) {
        updateEntry(
          path: relativePath,
          size: expectedSize,
          xxh3Hex: xxh3Digest,
          sha256: cached!.sha256,
          mode: mode,
          mtimeUs: currentMtimeUs,
        );
      }
      return cachedMatch;
    }

    return _verifyAndAnchor(
      relativePath: relativePath,
      bytes: bytes,
      xxh3Digest: xxh3Digest,
      expected: expected,
      mode: mode,
      mtimeUs: currentMtimeUs,
    );
  }

  /// Whether [cached] may answer from `stat` alone: a recorded mtime must match
  /// (a preloaded entry with `mtimeUs == null` never qualifies) and the entry
  /// must be verified unless [trustManifestPreload] is set.
  static bool _canUseStatFastPath(
    FastPathEntry cached,
    int currentMtimeUs,
    bool trustManifestPreload,
  ) {
    final mtimeMatches =
        cached.mtimeUs != null && currentMtimeUs == cached.mtimeUs;
    return mtimeMatches && (cached.isVerified || trustManifestPreload);
  }

  /// Compares the cached hash matching [expected]'s algorithm, returning null
  /// when [cached] holds no hash of that algorithm.
  static bool? _matchCachedHashes(
    FastPathEntry cached,
    _ExpectedHash expected,
  ) {
    if (expected.isXxh3) {
      if (cached.xxh3Hex.isEmpty) return null;
      return expected.matchesXxh3(cached.xxh3Hex);
    }
    final sha256 = cached.sha256;
    if (sha256 == null || sha256.isEmpty) return null;
    return expected.matchesSha256(sha256);
  }

  /// Answers from a verified [cached] entry whose XXH3 equals the freshly
  /// computed [xxh3Digest]; returns null when the full hash must be computed.
  static bool? _matchVerifiedDigest(
    FastPathEntry? cached,
    String xxh3Digest,
    _ExpectedHash expected,
  ) {
    if (cached == null || !cached.isVerified) return null;
    if (cached.xxh3Hex.isEmpty || cached.xxh3Hex != xxh3Digest) return null;
    return _matchCachedHashes(cached, expected);
  }

  /// Verifies [bytes] against [expected] and, on a match, anchors a verified
  /// entry with the observed [mtimeUs].
  bool _verifyAndAnchor({
    required String relativePath,
    required Uint8List bytes,
    required String xxh3Digest,
    required _ExpectedHash expected,
    required int? mode,
    required int mtimeUs,
  }) {
    String? sha256Hex;
    final bool isMatch;
    if (expected.isXxh3) {
      isMatch = expected.matchesXxh3(xxh3Digest);
    } else {
      sha256Hex = CryptoFfi.computeSha256(bytes);
      isMatch = expected.matchesSha256(sha256Hex);
    }
    if (!isMatch) return false;

    updateEntry(
      path: relativePath,
      size: bytes.length,
      xxh3Hex: xxh3Digest,
      sha256: sha256Hex,
      mode: mode,
      mtimeUs: mtimeUs,
    );
    return true;
  }
}

/// An expected artifact hash normalized for [FastPathCache.isFileUnchanged].
final class _ExpectedHash {
  final String raw;
  final String clean;
  final bool isXxh3;

  _ExpectedHash(this.raw)
    : clean = cleanHashPrefix(raw),
      isXxh3 =
          raw.startsWith('xxh128:') ||
          raw.startsWith('xxh3:') ||
          (raw.length == 32 && !raw.startsWith('sha256:'));

  bool matchesXxh3(String hex) =>
      hex == clean || 'xxh128:$hex' == raw || 'xxh3:$hex' == raw;

  bool matchesSha256(String sha256) =>
      sha256 == raw || cleanHashPrefix(sha256) == clean;
}
