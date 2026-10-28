import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../manifest_model.dart';
import '../src/ffi/zstd_ffi.dart';
import '../tri_path_dispatcher.dart';
import 'component_filter.dart';
import 'manifest_flatbuffer.dart';
import 'project_profile.dart';
import 'schema.dart';

/// Zstandard Frame Magic Number (`0xFD2FB528`, `28 B5 2F FD` in little-endian).
const int zstdFrameMagic = 0xFD2FB528;

/// Zstandard Skippable Frame Magic Base (`0x184D2A50`, `50 2A 4D 18` in little-endian).
const int zstdSkippableMagic0 = 0x184D2A50;

/// Mask for matching any Zstandard skippable frame magic (`0x184D2A50` .. `0x184D2A5F`).
const int zstdSkippableMagicMask = 0xFFFFFFF0;

/// Pachunk Manifest Shard Index Magic Tag (`0x49534D50`, `'PMSI'` in ASCII / little-endian).
const int pmsiMagicTag = 0x49534D50;

/// Format version for the PMSI index frame.
const int pmsiFormatVersion = 1;

/// Default 4 KiB size for the PMSI skippable index frame.
const int defaultPmsiIndexBytes = 4096;

/// 5-tuple shard classification key used for component sharding and range fetching.
typedef ManifestShardKey = ({
  String component,
  String hostOs,
  String hostArch,
  String targetAbi,
  bool isDebugSymbol,
});

/// Canonical shard key for Shard 0 (release metadata and always-included files).
const ManifestShardKey headerShardKey = (
  component: 'universal',
  hostOs: 'any',
  hostArch: 'any',
  targetAbi: 'any',
  isDebugSymbol: false,
);

/// A coalesced contiguous byte range covering one or more shard frames.
typedef CoalescedByteRange = ({
  int start,
  int endInclusive,
  List<PmsiShardEntry> shards,
});

/// A single shard entry stored within the 4 KiB PMSI directory.
final class PmsiShardEntry {
  final int index;
  final ManifestShardKey key;
  final int entryFlags;
  final int artifactCount;
  final int byteOffset;
  final int byteLength;
  final int uncompressedLength;
  final Uint8List frameSha256;

  const PmsiShardEntry({
    required this.index,
    required this.key,
    required this.entryFlags,
    required this.artifactCount,
    required this.byteOffset,
    required this.byteLength,
    required this.uncompressedLength,
    required this.frameSha256,
  });

  bool get isDebugSymbol => (entryFlags & 0x01) != 0;
  bool get isHeaderShard => (entryFlags & 0x02) != 0;
  bool get hasRequiredArtifacts => (entryFlags & 0x04) != 0;
  bool get hasAlwaysInclude => (entryFlags & 0x08) != 0;
}

/// The parsed directory of a 4 KiB PMSI skippable index frame.
final class PmsiDirectory {
  final int version;
  final int flags;
  final int indexFrameBytes;
  final int totalFileBytes;
  final int totalUncompressedBytes;
  final Uint8List headerSelfSha256;
  final Uint8List merkleRootSha256;
  final List<PmsiShardEntry> shards;

  const PmsiDirectory({
    required this.version,
    required this.flags,
    required this.indexFrameBytes,
    required this.totalFileBytes,
    required this.totalUncompressedBytes,
    required this.headerSelfSha256,
    required this.merkleRootSha256,
    required this.shards,
  });

  /// Selects shards satisfying [filter]. Always includes the header shard (Shard 0)
  /// and any shards marked with `hasAlwaysInclude`.
  List<PmsiShardEntry> selectShards(ComponentFilter? filter) {
    if (filter == null) return [...shards];
    final result = <PmsiShardEntry>[];
    for (final s in shards) {
      if (s.isHeaderShard || s.hasAlwaysInclude) {
        result.add(s);
        continue;
      }
      if (s.isDebugSymbol && !_allowsDebugSymbol(s.key, filter)) {
        continue;
      }
      if (_matchesShardKey(
        s.key,
        filter,
        hasRequiredArtifacts: s.hasRequiredArtifacts,
      )) {
        result.add(s);
      }
    }
    return result;
  }

  static bool _allowsDebugSymbol(ManifestShardKey key, ComponentFilter filter) {
    if (filter.includeDebugSymbols) return true;
    if (key.component == 'ios') return filter.includeIosDsym;
    if (key.component == 'windows' || key.hostOs == 'windows') {
      return filter.includeWindowsPdbs;
    }
    if (key.component == 'macos' || key.hostOs == 'macos') {
      return filter.includeMacosDsym;
    }
    return false;
  }

  static bool _matchesShardKey(
    ManifestShardKey key,
    ComponentFilter filter, {
    bool hasRequiredArtifacts = false,
  }) {
    final compMatch =
        hasRequiredArtifacts ||
        key.component == 'universal' ||
        key.component == 'host_sdk' ||
        filter.components.contains(key.component);
    if (!compMatch) return false;

    final hostOsMatch =
        key.hostOs == 'any' ||
        filter.hostOs == 'any' ||
        key.hostOs == filter.hostOs;
    if (!hostOsMatch) return false;

    final hostArchMatch =
        key.hostArch == 'any' ||
        filter.hostArch == 'any' ||
        key.hostArch == filter.hostArch;
    if (!hostArchMatch) return false;

    if (key.component == 'android' || key.hostOs == 'android') {
      final abiMatch =
          key.targetAbi == 'any' ||
          key.targetAbi.isEmpty ||
          filter.targetAbis.isEmpty ||
          filter.targetAbis.contains(key.targetAbi);
      if (!abiMatch) return false;
    }
    return true;
  }

  /// Coalesces sorted [selected] shard byte ranges into contiguous HTTP range spans.
  List<CoalescedByteRange> coalesceRanges(
    List<PmsiShardEntry> selected, {
    int maxGapBytes = 0,
  }) {
    if (selected.isEmpty) return const [];
    final sorted = [...selected]
      ..sort((a, b) => a.byteOffset.compareTo(b.byteOffset));

    var curStart = sorted.first.byteOffset;
    var curEnd = curStart + sorted.first.byteLength - 1;
    var curShards = <PmsiShardEntry>[sorted.first];
    final result = <CoalescedByteRange>[];

    for (var i = 1; i < sorted.length; i++) {
      final s = sorted[i];
      final gap = s.byteOffset - (curEnd + 1);
      if (gap <= maxGapBytes) {
        curEnd = s.byteOffset + s.byteLength - 1;
        curShards.add(s);
      } else {
        result.add((start: curStart, endInclusive: curEnd, shards: curShards));
        curStart = s.byteOffset;
        curEnd = curStart + s.byteLength - 1;
        curShards = <PmsiShardEntry>[s];
      }
    }
    result.add((start: curStart, endInclusive: curEnd, shards: curShards));
    return result;
  }
}

/// Codec to encode and decode 5-tuple sharded multi-frame `.fb.zst` manifests
/// with a 4 KiB Zstandard skippable index frame (`0x184D2A50`, `PMSI` v1).
final class ShardedManifestCodec {
  ShardedManifestCodec._();

  /// Whether [bytes] starts with a Zstandard skippable frame (`0x184D2A50`)
  /// containing the Pachunk Manifest Shard Index (`PMSI`) tag.
  static bool isSkippablePmsiFrame(Uint8List bytes) {
    if (bytes.length < 12) return false;
    final b = ByteData.sublistView(bytes);
    final magic = b.getUint32(0, Endian.little);
    if ((magic & zstdSkippableMagicMask) != zstdSkippableMagic0) return false;
    final tag = b.getUint32(8, Endian.little);
    return tag == pmsiMagicTag;
  }

  /// Parses and cryptographically validates the [PmsiDirectory] from [bytes].
  static PmsiDirectory parseDirectory(Uint8List bytes) {
    if (bytes.length < 104) {
      throw const FormatException(
        'Payload too small for PMSI directory header',
      );
    }
    final b = ByteData.sublistView(bytes);
    _validateHeaderMagic(b);

    final payloadSize = b.getUint32(4, Endian.little);
    final indexFrameBytes = 8 + payloadSize;
    if (bytes.length < indexFrameBytes) {
      throw FormatException(
        'Incomplete PMSI directory: expected $indexFrameBytes bytes, got ${bytes.length}',
      );
    }

    _validateHeaderSha256(bytes, indexFrameBytes);

    final flags = b.getUint16(14, Endian.little);
    final totalFileBytes = b.getUint64(16, Endian.little);
    if (totalFileBytes > 128 * 1024 * 1024) {
      throw const FormatException('Total file bytes exceeds limit');
    }
    final totalUncompBytes = b.getUint64(24, Endian.little);
    final shardCount = b.getUint32(32, Endian.little);
    final stringTableOff = b.getUint32(36, Endian.little);
    final headerSha = Uint8List.fromList(bytes.sublist(40, 72));
    final merkleSha = Uint8List.fromList(bytes.sublist(72, 104));

    final strings = _parseStringTable(
      bytes,
      b,
      stringTableOff,
      indexFrameBytes,
    );
    final shards = _parseShardEntries(
      bytes: bytes,
      bd: b,
      shardCount: shardCount,
      stringTableOff: stringTableOff,
      indexFrameBytes: indexFrameBytes,
      totalFileBytes: totalFileBytes,
      strings: strings,
    );

    return PmsiDirectory(
      version: pmsiFormatVersion,
      flags: flags,
      indexFrameBytes: indexFrameBytes,
      totalFileBytes: totalFileBytes,
      totalUncompressedBytes: totalUncompBytes,
      headerSelfSha256: headerSha,
      merkleRootSha256: merkleSha,
      shards: shards,
    );
  }

  static void _validateHeaderMagic(ByteData b) {
    final magic = b.getUint32(0, Endian.little);
    if ((magic & zstdSkippableMagicMask) != zstdSkippableMagic0) {
      throw const FormatException('Not a Zstandard skippable frame');
    }
    final tag = b.getUint32(8, Endian.little);
    if (tag != pmsiMagicTag) {
      throw const FormatException('Not a PMSI shard index');
    }
    final ver = b.getUint16(12, Endian.little);
    if (ver != pmsiFormatVersion) {
      throw FormatException('Unsupported PMSI version: $ver');
    }
  }

  static void _validateHeaderSha256(Uint8List bytes, int indexFrameBytes) {
    final headerSha = bytes.sublist(40, 72);
    var allZero = true;
    for (var i = 0; i < 32; i++) {
      if (headerSha[i] != 0) {
        allZero = false;
        break;
      }
    }
    if (allZero) {
      throw const FormatException(
        'Corrupted PMSI shard index: all-zero SHA-256',
      );
    }

    final copy = Uint8List.fromList(bytes.sublist(0, indexFrameBytes));
    copy.fillRange(40, 72, 0);
    final computed = sha256.convert(copy).bytes;
    for (var i = 0; i < 32; i++) {
      if (computed[i] != headerSha[i]) {
        throw const FormatException(
          'Corrupted PMSI shard index header SHA-256',
        );
      }
    }
  }

  static List<String> _parseStringTable(
    Uint8List bytes,
    ByteData bd,
    int offset,
    int maxOffset,
  ) {
    if (offset + 2 > maxOffset) {
      throw const FormatException('Truncated PMSI string table');
    }
    final stringCount = bd.getUint16(offset, Endian.little);
    var cur = offset + 2;
    final strings = <String>[];
    for (var i = 0; i < stringCount; i++) {
      if (cur + 2 > maxOffset) {
        throw const FormatException('Truncated PMSI string table');
      }
      final len = bd.getUint16(cur, Endian.little);
      cur += 2;
      if (cur + len > maxOffset) {
        throw const FormatException('Truncated PMSI string table');
      }
      strings.add(utf8.decode(bytes.sublist(cur, cur + len)));
      cur += len;
    }
    return strings;
  }

  static List<PmsiShardEntry> _parseShardEntries({
    required Uint8List bytes,
    required ByteData bd,
    required int shardCount,
    required int stringTableOff,
    required int indexFrameBytes,
    required int totalFileBytes,
    required List<String> strings,
  }) {
    if (104 + shardCount * 64 > stringTableOff ||
        stringTableOff > indexFrameBytes) {
      throw const FormatException('Invalid PMSI shard entry table bounds');
    }
    final shards = <PmsiShardEntry>[];
    for (var i = 0; i < shardCount; i++) {
      shards.add(
        _readShardEntry(
          bytes: bytes,
          bd: bd,
          index: i,
          offset: 104 + i * 64,
          indexFrameBytes: indexFrameBytes,
          totalFileBytes: totalFileBytes,
          strings: strings,
        ),
      );
    }
    return shards;
  }

  static PmsiShardEntry _readShardEntry({
    required Uint8List bytes,
    required ByteData bd,
    required int index,
    required int offset,
    required int indexFrameBytes,
    required int totalFileBytes,
    required List<String> strings,
  }) {
    final compIdx = bd.getUint16(offset, Endian.little);
    final hostOsIdx = bd.getUint16(offset + 2, Endian.little);
    final hostArchIdx = bd.getUint16(offset + 4, Endian.little);
    final targetAbiIdx = bd.getUint16(offset + 6, Endian.little);
    if (compIdx >= strings.length ||
        hostOsIdx >= strings.length ||
        hostArchIdx >= strings.length ||
        targetAbiIdx >= strings.length) {
      throw const FormatException('Shard entry string index out of bounds');
    }
    final entryFlags = bytes[offset + 8];
    final artCount = bd.getUint32(offset + 12, Endian.little);
    final byteOffset = bd.getUint64(offset + 16, Endian.little);
    final byteLength = bd.getUint32(offset + 24, Endian.little);
    final uncompLength = bd.getUint32(offset + 28, Endian.little);
    final frameSha = Uint8List.fromList(
      bytes.sublist(offset + 32, offset + 64),
    );

    if (byteOffset < indexFrameBytes || byteLength == 0) {
      throw const FormatException('Invalid shard frame offset or length');
    }
    if (totalFileBytes > 0 && byteOffset + byteLength > totalFileBytes) {
      throw const FormatException('Shard frame exceeds total file byte length');
    }

    final key = (
      component: compIdx < strings.length ? strings[compIdx] : 'universal',
      hostOs: hostOsIdx < strings.length ? strings[hostOsIdx] : 'any',
      hostArch: hostArchIdx < strings.length ? strings[hostArchIdx] : 'any',
      targetAbi: targetAbiIdx < strings.length ? strings[targetAbiIdx] : 'any',
      isDebugSymbol: (entryFlags & 0x01) != 0,
    );

    return PmsiShardEntry(
      index: index,
      key: key,
      entryFlags: entryFlags,
      artifactCount: artCount,
      byteOffset: byteOffset,
      byteLength: byteLength,
      uncompressedLength: uncompLength,
      frameSha256: frameSha,
    );
  }

  /// Encodes [manifest] into a 5-tuple sharded multi-frame `.fb.zst` payload
  /// starting with the 4 KiB `PMSI` directory frame.
  static Uint8List encode(
    ReleaseManifest manifest, {
    int compressionLevel = 9,
    ProjectProfile? profile,
  }) {
    final effectiveProfile =
        profile ?? ProjectProfile.detectForManifest(manifest);
    final (:shardsByOrder, :artifactsByKey, :flagsByKey) = _partitionManifest(
      manifest,
      effectiveProfile,
    );

    final encodedFrames = <_EncodedShardFrame>[];
    for (var i = 0; i < shardsByOrder.length; i++) {
      final key = shardsByOrder[i];
      final isHeader = i == 0;
      final shardArtifacts = artifactsByKey[key] ?? const [];
      final shardManifest = _createShardManifest(
        manifest: manifest,
        shardArtifacts: shardArtifacts,
        isHeader: isHeader,
      );
      final fbBytes = ManifestFlatBuffer.serialize(
        shardManifest,
        fileIdentifier: ManifestFlatBuffer.shardFileIdentifier,
      );
      final compressed = TriPathDispatcher.compressZstd(
        fbBytes,
        level: compressionLevel,
      );
      final frameSha = sha256.convert(compressed).bytes;
      encodedFrames.add((
        key: key,
        flags: flagsByKey[key] ?? 0,
        artifactCount: shardArtifacts.length,
        uncompressedLength: fbBytes.length,
        compressedBytes: compressed,
        frameSha256: Uint8List.fromList(frameSha),
      ));
    }

    return _assembleShardedPayload(encodedFrames);
  }

  static ({
    List<ManifestShardKey> shardsByOrder,
    Map<ManifestShardKey, List<ManifestArtifact>> artifactsByKey,
    Map<ManifestShardKey, int> flagsByKey,
  })
  _partitionManifest(ReleaseManifest manifest, ProjectProfile? profile) {
    final alwaysIncludeCache = <String, bool>{};
    final parentKeyByPath = <String, ManifestShardKey>{};
    for (final art in manifest.artifacts) {
      if (!isArchivePath(art.path)) {
        parentKeyByPath[art.path] = _classifyArtifactKey(
          art,
          profile,
          alwaysIncludeCache: alwaysIncludeCache,
        );
      }
    }

    final artifactsByKey = <ManifestShardKey, List<ManifestArtifact>>{
      headerShardKey: <ManifestArtifact>[],
    };
    final flagsByKey = <ManifestShardKey, int>{
      headerShardKey: 0x02, // isHeaderShard
    };

    for (final art in manifest.artifacts) {
      final key = _resolveShardKeyForArtifact(
        art,
        parentKeyByPath,
        profile,
        alwaysIncludeCache: alwaysIncludeCache,
      );
      (artifactsByKey[key] ??= <ManifestArtifact>[]).add(art);

      var flags = flagsByKey[key] ?? 0;
      if (key == headerShardKey) flags |= 0x02;
      if (art.isDebugSymbol) flags |= 0x01;
      if (art.isRequired) flags |= 0x04;
      final isAlways = alwaysIncludeCache.putIfAbsent(
        art.path,
        () => _isAlwaysIncludePath(art.path, profile),
      );
      if (isAlways) flags |= 0x08;
      flagsByKey[key] = flags;
    }

    final shardsByOrder = [...artifactsByKey.keys]..sort(_compareShardKeys);

    return (
      shardsByOrder: shardsByOrder,
      artifactsByKey: artifactsByKey,
      flagsByKey: flagsByKey,
    );
  }

  static bool _hasExplicitTaxonomy(ManifestArtifact art) {
    if (art.isDebugSymbol) return true;
    if (art.component != 'universal' && art.component.isNotEmpty) return true;
    if (art.hostOs != 'any' && art.hostOs.isNotEmpty) return true;
    if (art.hostArch != 'any' && art.hostArch.isNotEmpty) return true;
    return art.targetAbi != 'any' && art.targetAbi.isNotEmpty;
  }

  static ManifestShardKey _classifyWithProfile(
    String path,
    ProjectProfile profile,
  ) {
    final c = profile.classifier.classifyArtifact(path);
    return (
      component: c.component.isNotEmpty ? c.component : 'universal',
      hostOs: c.hostOs.isNotEmpty ? c.hostOs : 'any',
      hostArch: c.hostArch.isNotEmpty ? c.hostArch : 'any',
      targetAbi: c.targetAbi.isNotEmpty ? c.targetAbi : 'any',
      isDebugSymbol: c.isDebugSymbol,
    );
  }

  static ManifestShardKey _classifyArtifactKey(
    ManifestArtifact art,
    ProjectProfile? profile, {
    Map<String, bool>? alwaysIncludeCache,
  }) {
    final isAlways = alwaysIncludeCache != null
        ? alwaysIncludeCache.putIfAbsent(
            art.path,
            () => _isAlwaysIncludePath(art.path, profile),
          )
        : _isAlwaysIncludePath(art.path, profile);
    if (isAlways) {
      return headerShardKey;
    }
    if (_hasExplicitTaxonomy(art)) {
      return (
        component: art.component.isNotEmpty ? art.component : 'universal',
        hostOs: art.hostOs.isNotEmpty ? art.hostOs : 'any',
        hostArch: art.hostArch.isNotEmpty ? art.hostArch : 'any',
        targetAbi: art.targetAbi.isNotEmpty ? art.targetAbi : 'any',
        isDebugSymbol: art.isDebugSymbol,
      );
    }
    if (profile != null) {
      return _classifyWithProfile(art.path, profile);
    }
    return headerShardKey;
  }

  static ManifestShardKey _resolveShardKeyForArtifact(
    ManifestArtifact art,
    Map<String, ManifestShardKey> parentKeyByPath,
    ProjectProfile? profile, {
    Map<String, bool>? alwaysIncludeCache,
  }) {
    if (!isArchivePath(art.path)) {
      return parentKeyByPath[art.path] ??
          _classifyArtifactKey(
            art,
            profile,
            alwaysIncludeCache: alwaysIncludeCache,
          );
    }
    final outerPath = decodeArchivePath(art.path).archivePath;
    final parentKey = parentKeyByPath[outerPath];
    if (parentKey != null) return parentKey;

    final synth = ManifestArtifact(
      path: outerPath,
      routingType: RoutingType.archive.value,
      finalSize: 0,
      finalHash: '',
      mode: art.mode,
      hostOs: art.hostOs,
      hostArch: art.hostArch,
      targetAbi: art.targetAbi,
      component: art.component,
      subComponent: art.subComponent,
      buildMode: art.buildMode,
      isRequired: art.isRequired,
      isDebugSymbol: art.isDebugSymbol,
    );
    return parentKeyByPath[outerPath] = _classifyArtifactKey(
      synth,
      profile,
      alwaysIncludeCache: alwaysIncludeCache,
    );
  }

  static bool _isAlwaysIncludePath(String path, ProjectProfile? profile) {
    if (profile == null) return false;
    final outer = isArchivePath(path)
        ? decodeArchivePath(path).archivePath
        : path;
    final synth = ManifestArtifact(
      path: outer,
      routingType: RoutingType.blob.value,
      finalSize: 0,
      finalHash: '',
      mode: 420,
    );
    return profile.classifier.checkPathFilterOverride(
          synth,
          const ComponentFilter(components: {'universal'}),
        ) ==
        true;
  }

  static int _compareShardKeys(ManifestShardKey a, ManifestShardKey b) {
    if (a == headerShardKey) return -1;
    if (b == headerShardKey) return 1;

    if (a.isDebugSymbol != b.isDebugSymbol) {
      return a.isDebugSymbol ? 1 : -1;
    }

    final compRankA = _componentRank(a.component);
    final compRankB = _componentRank(b.component);
    if (compRankA != compRankB) return compRankA.compareTo(compRankB);

    final compCmp = a.component.compareTo(b.component);
    if (compCmp != 0) return compCmp;

    final osCmp = _compareAnyFirst(a.hostOs, b.hostOs);
    if (osCmp != 0) return osCmp;

    final archCmp = _compareAnyFirst(a.hostArch, b.hostArch);
    if (archCmp != 0) return archCmp;

    return _compareAnyFirst(a.targetAbi, b.targetAbi);
  }

  static int _compareAnyFirst(String a, String b) {
    if (a == b) return 0;
    if (a == 'any') return -1;
    if (b == 'any') return 1;
    return a.compareTo(b);
  }

  static int _componentRank(String comp) => switch (comp) {
    'universal' => 0,
    'host_sdk' => 1,
    'web' => 2,
    'android' => 3,
    'linux' => 4,
    'macos' => 5,
    'ios' => 6,
    'windows' => 7,
    'fuchsia' => 8,
    _ => 9,
  };

  static ReleaseManifest _createShardManifest({
    required ReleaseManifest manifest,
    required List<ManifestArtifact> shardArtifacts,
    required bool isHeader,
  }) {
    return ReleaseManifest(
      manifestVersion: manifest.manifestVersion,
      releaseId: manifest.releaseId,
      totalUncompressedSize: manifest.totalUncompressedSize,
      dictHash: manifest.dictHash,
      dictSize: manifest.dictSize,
      dictOffset: manifest.dictOffset,
      dictLength: manifest.dictLength,
      packUrl: manifest.packUrl,
      engineRevision: manifest.engineRevision,
      upstreamArtifacts: isHeader ? manifest.upstreamArtifacts : const [],
      sourcePackages: isHeader ? manifest.sourcePackages : const [],
      infoBlock: isHeader
          ? manifest.infoBlock
          : _lightInfoBlock(manifest.infoBlock),
      artifacts: shardArtifacts,
    );
  }

  static Map<String, String> _lightInfoBlock(Map<String, String> infoBlock) {
    final light = <String, String>{};
    for (final entry in infoBlock.entries) {
      if (entry.key.startsWith('fastcdc.') ||
          entry.key.startsWith('build.cdc_') ||
          entry.key.startsWith('build.compression_')) {
        light[entry.key] = entry.value;
      }
    }
    return light;
  }

  static Uint8List _assembleShardedPayload(List<_EncodedShardFrame> frames) {
    final strings = <String>[];
    final strMap = <String, int>{};
    int intern(String s) => strMap.putIfAbsent(s, () {
      strings.add(s);
      return strings.length - 1;
    });

    for (final f in frames) {
      intern(f.key.component);
      intern(f.key.hostOs);
      intern(f.key.hostArch);
      intern(f.key.targetAbi);
    }

    final strTable = _encodeStringTable(strings);
    final neededIndexBytes = 104 + frames.length * 64 + strTable.length;
    final indexFrameBytes = neededIndexBytes <= defaultPmsiIndexBytes
        ? defaultPmsiIndexBytes
        : ((neededIndexBytes + 4095) ~/ 4096) * 4096;

    var curOffset = indexFrameBytes;
    var totalUncomp = 0;
    final shardOffsets = <int>[];
    for (final f in frames) {
      shardOffsets.add(curOffset);
      curOffset += f.compressedBytes.length;
      totalUncomp += f.uncompressedLength;
    }
    final totalFileBytes = curOffset;

    final indexBytes = _buildIndexFrame(
      indexFrameBytes: indexFrameBytes,
      totalFileBytes: totalFileBytes,
      totalUncompBytes: totalUncomp,
      frames: frames,
      shardOffsets: shardOffsets,
      strings: strings,
      strMap: strMap,
      encodedStringTable: strTable,
    );

    final result = Uint8List(totalFileBytes);
    result.setRange(0, indexFrameBytes, indexBytes);
    for (var i = 0; i < frames.length; i++) {
      final f = frames[i];
      final off = shardOffsets[i];
      result.setRange(off, off + f.compressedBytes.length, f.compressedBytes);
    }
    return result;
  }

  static Uint8List _encodeStringTable(List<String> strings) {
    var size = 2;
    final encodedStrings = <Uint8List>[];
    for (final s in strings) {
      final enc = Uint8List.fromList(utf8.encode(s));
      encodedStrings.add(enc);
      size += 2 + enc.length;
    }
    final out = Uint8List(size);
    final bd = ByteData.sublistView(out);
    bd.setUint16(0, strings.length, Endian.little);
    var cur = 2;
    for (final enc in encodedStrings) {
      bd.setUint16(cur, enc.length, Endian.little);
      cur += 2;
      out.setRange(cur, cur + enc.length, enc);
      cur += enc.length;
    }
    return out;
  }

  static Uint8List _buildIndexFrame({
    required int indexFrameBytes,
    required int totalFileBytes,
    required int totalUncompBytes,
    required List<_EncodedShardFrame> frames,
    required List<int> shardOffsets,
    required List<String> strings,
    required Map<String, int> strMap,
    required Uint8List encodedStringTable,
  }) {
    final frame = Uint8List(indexFrameBytes);
    final bd = ByteData.sublistView(frame);

    bd.setUint32(0, zstdSkippableMagic0, Endian.little);
    bd.setUint32(4, indexFrameBytes - 8, Endian.little);
    bd.setUint32(8, pmsiMagicTag, Endian.little);
    bd.setUint16(12, pmsiFormatVersion, Endian.little);
    bd.setUint16(14, 0x0001, Endian.little);
    bd.setUint64(16, totalFileBytes, Endian.little);
    bd.setUint64(24, totalUncompBytes, Endian.little);
    bd.setUint32(32, frames.length, Endian.little);

    final stringTableOff = 104 + frames.length * 64;
    bd.setUint32(36, stringTableOff, Endian.little);

    final merkleConcat = Uint8List(frames.length * 32);
    for (var i = 0; i < frames.length; i++) {
      merkleConcat.setRange(i * 32, (i + 1) * 32, frames[i].frameSha256);
    }
    final merkleRoot = sha256.convert(merkleConcat).bytes;
    frame.setRange(72, 104, merkleRoot);

    for (var i = 0; i < frames.length; i++) {
      final f = frames[i];
      final off = 104 + i * 64;
      bd.setUint16(off, strMap[f.key.component]!, Endian.little);
      bd.setUint16(off + 2, strMap[f.key.hostOs]!, Endian.little);
      bd.setUint16(off + 4, strMap[f.key.hostArch]!, Endian.little);
      bd.setUint16(off + 6, strMap[f.key.targetAbi]!, Endian.little);
      frame[off + 8] = f.flags;
      bd.setUint32(off + 12, f.artifactCount, Endian.little);
      bd.setUint64(off + 16, shardOffsets[i], Endian.little);
      bd.setUint32(off + 24, f.compressedBytes.length, Endian.little);
      bd.setUint32(off + 28, f.uncompressedLength, Endian.little);
      frame.setRange(off + 32, off + 64, f.frameSha256);
    }

    frame.setRange(
      stringTableOff,
      stringTableOff + encodedStringTable.length,
      encodedStringTable,
    );

    frame.fillRange(40, 72, 0);
    final headerSha = sha256.convert(frame).bytes;
    frame.setRange(40, 72, headerSha);

    return frame;
  }

  /// Decodes [bytes] (either full sharded file or reconstructed subset) into a [ReleaseManifest],
  /// applying [filter] to select matching shard frames.
  static ReleaseManifest decode(
    Uint8List bytes, {
    ComponentFilter? filter,
    ProjectProfile? profile,
  }) {
    final dir = parseDirectory(bytes);
    final selected = dir.selectShards(filter);

    if (filter == null && selected.length == dir.shards.length) {
      _verifyMerkleRoot(dir);
    }

    final decodedManifests = <ReleaseManifest>[];
    for (final s in selected) {
      final end = s.byteOffset + s.byteLength;
      if (end > bytes.length) {
        throw FormatException(
          'Shard ${s.index} frame exceeds buffer: offset=${s.byteOffset}, length=${s.byteLength}, buffer=${bytes.length}',
        );
      }
      final frameBytes = Uint8List.sublistView(bytes, s.byteOffset, end);
      final computedSha = sha256.convert(frameBytes).bytes;
      for (var i = 0; i < 32; i++) {
        if (computedSha[i] != s.frameSha256[i]) {
          throw FormatException('Shard ${s.index} frame SHA-256 mismatch');
        }
      }
      final decompressed = ZstdFfi.isAvailable
          ? ZstdFfi.decompress(frameBytes)
          : TriPathDispatcher.decompressZstd(frameBytes);
      decodedManifests.add(
        ManifestFlatBuffer.deserialize(
          decompressed,
          fileIdentifier: ManifestFlatBuffer.shardFileIdentifier,
        ),
      );
    }

    if (decodedManifests.isEmpty) {
      throw const FormatException('No shard frames were decoded');
    }

    final headerManifest = decodedManifests.firstWhere(
      (m) =>
          m.infoBlock.isNotEmpty || (m.upstreamArtifacts?.isNotEmpty ?? false),
      orElse: () => decodedManifests.first,
    );

    final mergedArtifacts = _mergeDecodedArtifacts(
      decodedManifests: decodedManifests,
      filter: filter,
      profile: profile,
    );

    final assembled = ReleaseManifest(
      manifestVersion: headerManifest.manifestVersion,
      releaseId: headerManifest.releaseId,
      totalUncompressedSize: headerManifest.totalUncompressedSize,
      artifacts: mergedArtifacts,
      dictHash: headerManifest.dictHash,
      dictSize: headerManifest.dictSize,
      dictOffset: headerManifest.dictOffset,
      dictLength: headerManifest.dictLength,
      packUrl: headerManifest.packUrl,
      engineRevision: headerManifest.engineRevision,
      upstreamArtifacts: headerManifest.upstreamArtifacts,
      sourcePackages: headerManifest.sourcePackages,
      infoBlock: headerManifest.infoBlock,
    );

    if (filter != null) {
      final effectiveProfile =
          profile ?? ProjectProfile.detectForManifest(assembled);
      return effectiveProfile.clientHooks.normalizeManifestForFilter(
        assembled,
        filter,
      );
    }
    return assembled;
  }

  static void _verifyMerkleRoot(PmsiDirectory dir) {
    final concat = Uint8List(dir.shards.length * 32);
    for (var i = 0; i < dir.shards.length; i++) {
      concat.setRange(i * 32, (i + 1) * 32, dir.shards[i].frameSha256);
    }
    final computed = sha256.convert(concat).bytes;
    for (var i = 0; i < 32; i++) {
      if (computed[i] != dir.merkleRootSha256[i]) {
        throw const FormatException('Merkle root SHA-256 mismatch');
      }
    }
  }

  static List<ManifestArtifact> _mergeDecodedArtifacts({
    required List<ReleaseManifest> decodedManifests,
    required ComponentFilter? filter,
    required ProjectProfile? profile,
  }) {
    if (decodedManifests.length == 1 && filter == null) {
      return decodedManifests.first.artifacts;
    }

    final merged = <ManifestArtifact>[];
    for (final m in decodedManifests) {
      _collectFilteredArtifacts(m, filter, profile?.classifier, merged);
    }

    if (decodedManifests.length > 1) {
      merged.sort(compareCanonicalArtifactOrder);
    }
    return merged;
  }

  static void _collectFilteredArtifacts(
    ReleaseManifest m,
    ComponentFilter? filter,
    ArtifactClassifier? classifier,
    List<ManifestArtifact> out,
  ) {
    if (filter == null) {
      out.addAll(m.artifacts);
      return;
    }
    for (final art in m.artifacts) {
      if (filter.matches(art, classifier: classifier)) {
        out.add(art);
      }
    }
  }

  /// Canonical sort comparator for manifest artifacts, keeping parent archives
  /// immediately followed by their inner `archive!member` entries.
  static int compareCanonicalArtifactOrder(
    ManifestArtifact a,
    ManifestArtifact b,
  ) {
    final aArch = isArchivePath(a.path);
    final bArch = isArchivePath(b.path);
    final aOuter = aArch ? decodeArchivePath(a.path).archivePath : a.path;
    final bOuter = bArch ? decodeArchivePath(b.path).archivePath : b.path;
    final outerCmp = aOuter.compareTo(bOuter);
    if (outerCmp != 0) return outerCmp;
    if (aArch != bArch) return aArch ? 1 : -1;
    return a.path.compareTo(b.path);
  }

  /// Reconstructs a valid, self-contained sharded `.fb.zst` payload containing
  /// only the [selectedShards] and their [compressedFramesByShardIndex] without
  /// performing any re-compression.
  static Uint8List reconstructSubsetFile({
    required List<PmsiShardEntry> selectedShards,
    required Map<int, Uint8List> compressedFramesByShardIndex,
    PmsiDirectory? originalDirectory,
  }) {
    final frames = <_EncodedShardFrame>[
      for (final s in selectedShards)
        (
          key: s.key,
          flags: s.entryFlags,
          artifactCount: s.artifactCount,
          uncompressedLength: s.uncompressedLength,
          compressedBytes: compressedFramesByShardIndex[s.index]!,
          frameSha256: s.frameSha256,
        ),
    ];
    return _assembleShardedPayload(frames);
  }

  /// Estimates the exact active shard count and sharded wire bytes for [manifest]
  /// when filtered with [filter].
  static ({int activeShardCount, int shardedWireSize})
  estimateFilteredWireStats(
    ReleaseManifest manifest,
    ComponentFilter? filter, {
    ProjectProfile? profile,
  }) {
    final encoded = encode(manifest, profile: profile);
    final dir = parseDirectory(encoded);
    if (filter == null) {
      return (
        activeShardCount: dir.shards.length,
        shardedWireSize: encoded.length,
      );
    }
    final selected = dir.selectShards(filter);
    var shardBytes = 0;
    for (final s in selected) {
      shardBytes += s.byteLength;
    }
    return (
      activeShardCount: selected.length,
      shardedWireSize: dir.indexFrameBytes + shardBytes,
    );
  }
}

typedef _EncodedShardFrame = ({
  ManifestShardKey key,
  int flags,
  int artifactCount,
  int uncompressedLength,
  Uint8List compressedBytes,
  Uint8List frameSha256,
});
