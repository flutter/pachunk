import 'dart:convert';

import 'common/off_heap_arena.dart';
import 'common/packfile.dart';
import 'common/schema.dart';
import 'common/upstream_artifact_sizer.dart';

export 'common/schema.dart'
    show BuildInfoBlock, FastCdcConfig, SourcePackageEntry;
export 'common/upstream_artifact_sizer.dart' show UpstreamDownloadArtifact;

/// Zero-cost extension type over `Map<String, V>` that normalizes chunk hash
/// lookups and insertions across raw hex, `xxh128:<hex>`, and `xxh3:<hex>`
/// keys while remaining a plain `Map<String, V>` at runtime.
extension type CanonicalHashMap<V>(Map<String, V> _map)
    implements Map<String, V> {
  /// Creates an empty [CanonicalHashMap].
  factory CanonicalHashMap.empty() => CanonicalHashMap<V>(<String, V>{});

  /// Creates a [CanonicalHashMap] populated from [source], normalizing every
  /// entry across canonical hash key variants.
  factory CanonicalHashMap.from(Map<String, V>? source) {
    final map = CanonicalHashMap<V>(<String, V>{});
    if (source != null) {
      for (final entry in source.entries) {
        map.putCanonical(entry.key, entry.value);
      }
    }
    return map;
  }

  /// Looks up [hash] by raw key, stripped hex, `xxh128:<hex>`, or `xxh3:<hex>`.
  V? getCanonical(String hash) {
    final direct = _map[hash];
    if (direct != null) return direct;
    final clean = cleanHashPrefix(hash);
    return _map[clean] ?? _map['xxh128:$clean'] ?? _map['xxh3:$clean'];
  }

  /// Inserts [value] under [hash], stripped hex, `xxh128:<hex>`, and `xxh3:<hex>`.
  void putCanonical(String hash, V value) {
    if (hash.isEmpty) return;
    final clean = cleanHashPrefix(hash);
    _map[hash] = value;
    _map[clean] = value;
    _map['xxh128:$clean'] = value;
    _map['xxh3:$clean'] = value;
  }

  /// Returns `true` if any canonical representation of [hash] is present.
  bool containsCanonical(String hash) => getCanonical(hash) != null;

  /// Removes all canonical key representations for [hash].
  void removeCanonical(String hash) {
    final clean = cleanHashPrefix(hash);
    _map.remove(hash);
    _map.remove(clean);
    _map.remove('xxh128:$clean');
    _map.remove('xxh3:$clean');
  }
}

/// Off-heap reference deduplication helpers on [CanonicalHashMap].
extension CanonicalOffHeapChunkMap on CanonicalHashMap<OffHeapChunkRef> {
  /// Inserts [ref] under all canonical keys of [hash], freeing [ref] if a
  /// distinct non-zero allocation is already registered for [hash].
  ///
  /// Returns `true` if [ref] was newly inserted, or `false` if an existing
  /// allocation was retained.
  bool putOffHeap(
    String hash,
    OffHeapChunkRef ref, {
    Set<int>? freedAddresses,
  }) {
    final existing = getCanonical(hash);
    if (existing != null && existing.address != 0) {
      if (existing.address != ref.address &&
          ref.address != 0 &&
          (freedAddresses == null || freedAddresses.add(ref.address))) {
        ref.free();
      }
      putCanonical(hash, existing);
      return false;
    }
    putCanonical(hash, ref);
    return true;
  }
}

int _requireNonNegative(int value, String fieldName) {
  if (value < 0) {
    throw FormatException('Negative $fieldName is not allowed: $value');
  }
  return value;
}

int? _requireNonNegativeNullable(int? value, String fieldName) {
  if (value != null && value < 0) {
    throw FormatException('Negative $fieldName is not allowed: $value');
  }
  return value;
}

class ManifestChunk {
  final String hash;
  final int size;
  final int packOffset;
  final int packLength;

  const ManifestChunk({
    required this.hash,
    required this.size,
    this.packOffset = 0,
    this.packLength = 0,
  });

  factory ManifestChunk.fromJson(Map<String, dynamic> json) {
    return ManifestChunk(
      hash: json['hash'] as String,
      size: _requireNonNegative((json['size'] as num).toInt(), 'chunk.size'),
      packOffset: _requireNonNegative(
        (json['pack_offset'] as num?)?.toInt() ?? 0,
        'chunk.pack_offset',
      ),
      packLength: _requireNonNegative(
        (json['pack_length'] as num?)?.toInt() ?? 0,
        'chunk.pack_length',
      ),
    );
  }

  Map<String, dynamic> toJson() => {
    'hash': hash,
    'size': size,
    if (packOffset > 0) 'pack_offset': packOffset,
    if (packLength > 0) 'pack_length': packLength,
  };
}

class NormalizationMetadata {
  final String engine;
  final int skeletonSize;
  final String skeletonHash;
  final int refsSize;
  final String refsHash;
  final String refsUrl;
  final int refsPackOffset;
  final int refsPackLength;
  final List<ManifestChunk>? refsChunks;

  NormalizationMetadata({
    required this.engine,
    required this.skeletonSize,
    required this.skeletonHash,
    required this.refsSize,
    required this.refsHash,
    required this.refsUrl,
    this.refsPackOffset = 0,
    this.refsPackLength = 0,
    this.refsChunks,
  });

  factory NormalizationMetadata.fromJson(Map<String, dynamic> json) {
    return NormalizationMetadata(
      engine: json['engine'] as String,
      skeletonSize: _requireNonNegative(
        (json['skeleton_size'] as num).toInt(),
        'normalization.skeleton_size',
      ),
      skeletonHash: json['skeleton_hash'] as String,
      refsSize: _requireNonNegative(
        (json['refs_size'] as num).toInt(),
        'normalization.refs_size',
      ),
      refsHash: json['refs_hash'] as String,
      refsUrl: json['refs_url'] as String,
      refsPackOffset: _requireNonNegative(
        (json['refs_pack_offset'] as num?)?.toInt() ?? 0,
        'normalization.refs_pack_offset',
      ),
      refsPackLength: _requireNonNegative(
        (json['refs_pack_length'] as num?)?.toInt() ?? 0,
        'normalization.refs_pack_length',
      ),
      refsChunks: json['refs_chunks'] != null
          ? (json['refs_chunks'] as List)
                .map((c) => ManifestChunk.fromJson(c as Map<String, dynamic>))
                .toList()
          : null,
    );
  }

  Map<String, dynamic> toJson() => {
    'engine': engine,
    'skeleton_size': skeletonSize,
    'skeleton_hash': skeletonHash,
    'refs_size': refsSize,
    'refs_hash': refsHash,
    'refs_url': refsUrl,
    if (refsPackOffset > 0) 'refs_pack_offset': refsPackOffset,
    if (refsPackLength > 0) 'refs_pack_length': refsPackLength,
    if (refsChunks != null && refsChunks!.isNotEmpty)
      'refs_chunks': refsChunks!.map((c) => c.toJson()).toList(),
  };
}

class BlobMetadata {
  final int compressedSize;
  final String compressionAlgorithm;
  final String blobHash;
  final String blobUrl;
  final int blobPackOffset;
  final int blobPackLength;

  const BlobMetadata({
    required this.compressedSize,
    required this.compressionAlgorithm,
    required this.blobHash,
    required this.blobUrl,
    this.blobPackOffset = 0,
    this.blobPackLength = 0,
  });

  factory BlobMetadata.fromJson(Map<String, dynamic> json) {
    return BlobMetadata(
      compressedSize: _requireNonNegative(
        (json['compressed_size'] as num).toInt(),
        'blob.compressed_size',
      ),
      compressionAlgorithm: json['compression_algorithm'] as String,
      blobHash: json['blob_hash'] as String,
      blobUrl: json['blob_url'] as String,
      blobPackOffset: _requireNonNegative(
        (json['blob_pack_offset'] as num?)?.toInt() ?? 0,
        'blob.blob_pack_offset',
      ),
      blobPackLength: _requireNonNegative(
        (json['blob_pack_length'] as num?)?.toInt() ?? 0,
        'blob.blob_pack_length',
      ),
    );
  }

  Map<String, dynamic> toJson() => {
    'compressed_size': compressedSize,
    'compression_algorithm': compressionAlgorithm,
    'blob_hash': blobHash,
    'blob_url': blobUrl,
    if (blobPackOffset > 0) 'blob_pack_offset': blobPackOffset,
    if (blobPackLength > 0) 'blob_pack_length': blobPackLength,
  };
}

/// Exhaustive Dart 3 routing classification for manifest artifacts.
enum RoutingType {
  cdc('cdc'),
  normalizedCdc('normalized_cdc'),
  blob('blob'),
  archive('archive'),
  dir('dir'),
  symlink('symlink');

  final String value;
  const RoutingType(this.value);

  static RoutingType? tryParse(String value) => switch (value) {
    'cdc' => RoutingType.cdc,
    'normalized_cdc' => RoutingType.normalizedCdc,
    'blob' => RoutingType.blob,
    'archive' => RoutingType.archive,
    'dir' => RoutingType.dir,
    'symlink' => RoutingType.symlink,
    _ => null,
  };

  static RoutingType fromString(String value) {
    final parsed = tryParse(value);
    if (parsed == null) {
      throw UnsupportedError('Unknown routing type: $value');
    }
    return parsed;
  }

  @override
  String toString() => value;
}

class ManifestArtifact {
  final String path;
  final String routingType; // "normalized_cdc" | "cdc" | "blob" | "archive" | "dir" | "symlink"
  final int finalSize;
  final String finalHash;
  final int? mode;
  final String component; // 'universal', 'web', 'android', 'ios', 'windows', 'linux', 'macos'
  final String?
  subComponent; // 'core', 'gen_snapshot', 'maven', 'framework', etc.
  final String hostOs; // 'linux', 'windows', 'macos', 'any'
  final String hostArch; // 'x64', 'arm64', 'riscv64', 'any'
  final String targetAbi; // 'arm64', 'arm', 'x64', 'x86', 'any'
  final String buildMode; // 'debug', 'profile', 'release', 'any'
  final bool isRequired; // true for core universal
  final bool isDebugSymbol; // true for .pdb, .dSYM
  final NormalizationMetadata? normalization;
  final List<ManifestChunk>? chunks;
  final BlobMetadata? blob;
  final int? sourcePackageIndex;

  /// Strongly-typed [RoutingType] enum representation for exhaustive `switch` expressions.
  RoutingType get route => RoutingType.fromString(routingType);

  ManifestArtifact({
    required this.path,
    required this.routingType,
    required this.finalSize,
    required this.finalHash,
    this.mode,
    this.component = 'universal',
    this.subComponent,
    this.hostOs = 'any',
    this.hostArch = 'any',
    this.targetAbi = 'any',
    this.buildMode = 'any',
    this.isRequired = false,
    this.isDebugSymbol = false,
    this.normalization,
    this.chunks,
    this.blob,
    this.sourcePackageIndex,
  });

  /// Constructs a [ManifestArtifact] forwarding the 8-dimensional taxonomy
  /// fields from [classification].
  factory ManifestArtifact.fromClassification({
    required String path,
    required String routingType,
    required int finalSize,
    required String finalHash,
    required ({
      String component,
      String? subComponent,
      String hostOs,
      String hostArch,
      String targetAbi,
      String buildMode,
      bool isRequired,
      bool isDebugSymbol,
    })
    classification,
    int? mode,
    NormalizationMetadata? normalization,
    List<ManifestChunk>? chunks,
    BlobMetadata? blob,
    int? sourcePackageIndex,
  }) {
    return ManifestArtifact(
      path: path,
      routingType: routingType,
      finalSize: finalSize,
      finalHash: finalHash,
      mode: mode,
      component: classification.component,
      subComponent: classification.subComponent,
      hostOs: classification.hostOs,
      hostArch: classification.hostArch,
      targetAbi: classification.targetAbi,
      buildMode: classification.buildMode,
      isRequired: classification.isRequired,
      isDebugSymbol: classification.isDebugSymbol,
      normalization: normalization,
      chunks: chunks,
      blob: blob,
      sourcePackageIndex: sourcePackageIndex,
    );
  }

  ManifestArtifact copyWith({
    String? path,
    String? routingType,
    int? finalSize,
    String? finalHash,
    int? mode,
    String? component,
    String? subComponent,
    String? hostOs,
    String? hostArch,
    String? targetAbi,
    String? buildMode,
    bool? isRequired,
    bool? isDebugSymbol,
    NormalizationMetadata? normalization,
    List<ManifestChunk>? chunks,
    BlobMetadata? blob,
    int? sourcePackageIndex,
  }) {
    return ManifestArtifact(
      path: path ?? this.path,
      routingType: routingType ?? this.routingType,
      finalSize: finalSize ?? this.finalSize,
      finalHash: finalHash ?? this.finalHash,
      mode: mode ?? this.mode,
      component: component ?? this.component,
      subComponent: subComponent ?? this.subComponent,
      hostOs: hostOs ?? this.hostOs,
      hostArch: hostArch ?? this.hostArch,
      targetAbi: targetAbi ?? this.targetAbi,
      buildMode: buildMode ?? this.buildMode,
      isRequired: isRequired ?? this.isRequired,
      isDebugSymbol: isDebugSymbol ?? this.isDebugSymbol,
      normalization: normalization ?? this.normalization,
      chunks: chunks ?? this.chunks,
      blob: blob ?? this.blob,
      sourcePackageIndex: sourcePackageIndex ?? this.sourcePackageIndex,
    );
  }

  factory ManifestArtifact.fromJson(Map<String, dynamic> json) {
    final routingType = json['routing_type'] as String;
    RoutingType.fromString(routingType);
    return ManifestArtifact(
      path: json['path'] as String,
      routingType: routingType,
      finalSize: _requireNonNegative(
        (json['final_size'] as num).toInt(),
        'artifact.final_size',
      ),
      finalHash: json['final_hash'] as String,
      mode: json['mode'] != null ? (json['mode'] as num).toInt() : null,
      component: json['component'] as String? ?? 'universal',
      subComponent: json['sub_component'] as String?,
      hostOs: json['host_os'] as String? ?? 'any',
      hostArch: json['host_arch'] as String? ?? 'any',
      targetAbi: json['target_abi'] as String? ?? 'any',
      buildMode: json['build_mode'] as String? ?? 'any',
      isRequired: _parseJsonBool(json['is_required']),
      isDebugSymbol: _parseJsonBool(json['is_debug_symbol']),
      normalization: json['normalization'] != null
          ? NormalizationMetadata.fromJson(
              json['normalization'] as Map<String, dynamic>,
            )
          : null,
      chunks: json['chunks'] != null
          ? (json['chunks'] as List)
                .map((c) => ManifestChunk.fromJson(c as Map<String, dynamic>))
                .toList()
          : null,
      blob: json['blob'] != null
          ? BlobMetadata.fromJson(json['blob'] as Map<String, dynamic>)
          : null,
      sourcePackageIndex: json['source_package_index'] != null
          ? _requireNonNegative(
              (json['source_package_index'] as num).toInt(),
              'artifact.source_package_index',
            )
          : null,
    );
  }

  static bool _parseJsonBool(Object? raw) => switch (raw) {
    true || 1 => true,
    _ => false,
  };

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{
      'path': path,
      'routing_type': routingType,
      'final_size': finalSize,
      'final_hash': finalHash,
      'component': component,
      if (subComponent != null) 'sub_component': subComponent,
      'host_os': hostOs,
      'host_arch': hostArch,
      'target_abi': targetAbi,
      'build_mode': buildMode,
      'is_required': isRequired,
      'is_debug_symbol': isDebugSymbol,
    };
    if (mode != null) {
      map['mode'] = mode;
    }
    if (normalization != null) {
      map['normalization'] = normalization!.toJson();
    }
    if (chunks != null) {
      map['chunks'] = chunks!.map((c) => c.toJson()).toList();
    }
    if (blob != null) {
      map['blob'] = blob!.toJson();
    }
    if (sourcePackageIndex != null) {
      map['source_package_index'] = sourcePackageIndex;
    }
    return map;
  }
}

class ReleaseManifest {
  final String manifestVersion;
  final String releaseId;
  final int totalUncompressedSize;
  final List<ManifestArtifact> artifacts;
  final String? dictHash;
  final int? dictSize;
  final String? packUrl;
  final int? dictOffset;
  final int? dictLength;
  final String? engineRevision;
  final List<UpstreamDownloadArtifact>? upstreamArtifacts;
  final List<SourcePackageEntry>? sourcePackages;
  final Map<String, String> infoBlock;

  ReleaseManifest({
    this.manifestVersion = '2.0',
    required this.releaseId,
    required this.totalUncompressedSize,
    required this.artifacts,
    this.dictHash,
    this.dictSize,
    this.packUrl,
    this.dictOffset,
    this.dictLength,
    this.engineRevision,
    this.upstreamArtifacts,
    this.sourcePackages,
    Map<String, String> infoBlock = const {},
  }) : infoBlock = Map<String, String>.unmodifiable(infoBlock);

  factory ReleaseManifest.fromJson(Map<String, dynamic> json) {
    final parsedInfo = _parseInfoBlock(json['info_block']);
    return ReleaseManifest(
      manifestVersion: json['manifest_version'] as String? ?? '2.0',
      releaseId: json['release_id'] as String,
      totalUncompressedSize: _requireNonNegative(
        (json['total_uncompressed_size'] as num).toInt(),
        'total_uncompressed_size',
      ),
      artifacts: (json['artifacts'] as List)
          .map((a) => ManifestArtifact.fromJson(a as Map<String, dynamic>))
          .toList(),
      dictHash: json['dict_hash'] as String?,
      dictSize: _requireNonNegativeNullable(
        (json['dict_size'] as num?)?.toInt(),
        'dict_size',
      ),
      packUrl: json['pack_url'] as String?,
      dictOffset: _requireNonNegativeNullable(
        (json['dict_offset'] as num?)?.toInt(),
        'dict_offset',
      ),
      dictLength: _requireNonNegativeNullable(
        (json['dict_length'] as num?)?.toInt(),
        'dict_length',
      ),
      engineRevision: json['engine_revision'] as String?,
      upstreamArtifacts: json['upstream_artifacts'] != null
          ? (json['upstream_artifacts'] as List)
                .map(
                  (u) => UpstreamDownloadArtifact.fromJson(
                    u as Map<String, dynamic>,
                  ),
                )
                .toList()
          : null,
      sourcePackages: json['source_packages'] != null
          ? (json['source_packages'] as List)
                .map(
                  (s) => SourcePackageEntry.fromJson(s as Map<String, dynamic>),
                )
                .toList()
          : null,
      infoBlock: parsedInfo,
    );
  }

  static Map<String, String> _parseInfoBlock(Object? rawInfo) {
    final parsedInfo = <String, String>{};
    if (rawInfo is Map) {
      for (final entry in rawInfo.entries) {
        if (entry.key != null && entry.value != null) {
          parsedInfo[entry.key.toString()] = entry.value.toString();
        }
      }
    }
    return parsedInfo;
  }

  factory ReleaseManifest.fromJsonString(String source) =>
      ReleaseManifest.fromJson(jsonDecode(source) as Map<String, dynamic>);

  Map<String, dynamic> toJson() => {
    'manifest_version': manifestVersion,
    'release_id': releaseId,
    'total_uncompressed_size': totalUncompressedSize,
    'artifacts': artifacts.map((a) => a.toJson()).toList(),
    if (dictHash != null) 'dict_hash': dictHash,
    if (dictSize != null) 'dict_size': dictSize,
    if (packUrl != null) 'pack_url': packUrl,
    if (dictOffset != null) 'dict_offset': dictOffset,
    if (dictLength != null) 'dict_length': dictLength,
    if (engineRevision != null) 'engine_revision': engineRevision,
    if (upstreamArtifacts != null && upstreamArtifacts!.isNotEmpty)
      'upstream_artifacts': upstreamArtifacts!.map((u) => u.toJson()).toList(),
    if (sourcePackages != null && sourcePackages!.isNotEmpty)
      'source_packages': sourcePackages!.map((s) => s.toJson()).toList(),
    if (infoBlock.isNotEmpty) 'info_block': infoBlock,
  };

  String toPrettyJson() => const JsonEncoder.withIndent('  ').convert(toJson());

  /// Builds a canonical Zero-TOC lookup map from chunk, refs, blob, and
  /// dictionary hashes to their [PackEntry] coordinates when embedded in this
  /// manifest.
  Map<String, PackEntry> buildPackEntryIndex() {
    final index = CanonicalHashMap<PackEntry>.empty();
    if (dictHash != null &&
        dictOffset != null &&
        dictLength != null &&
        dictOffset! >= 0 &&
        dictLength! > 0) {
      _registerPackEntry(index, dictHash!, dictOffset!, dictLength!);
    }
    for (final art in artifacts) {
      _registerChunkListEntries(index, art.chunks);
      _registerNormalizationEntries(index, art.normalization);
      _registerBlobEntry(index, art.blob);
    }
    return index;
  }

  static void _registerChunkListEntries(
    CanonicalHashMap<PackEntry> index,
    List<ManifestChunk>? chunks,
  ) {
    if (chunks == null) return;
    for (final c in chunks) {
      if (c.packOffset > 0 && c.packLength > 0) {
        _registerPackEntry(index, c.hash, c.packOffset, c.packLength);
      }
    }
  }

  static void _registerNormalizationEntries(
    CanonicalHashMap<PackEntry> index,
    NormalizationMetadata? norm,
  ) {
    if (norm == null) return;
    _registerChunkListEntries(index, norm.refsChunks);
    if (norm.refsHash.isNotEmpty &&
        norm.refsPackOffset > 0 &&
        norm.refsPackLength > 0) {
      _registerPackEntry(
        index,
        norm.refsHash,
        norm.refsPackOffset,
        norm.refsPackLength,
      );
    }
  }

  static void _registerBlobEntry(
    CanonicalHashMap<PackEntry> index,
    BlobMetadata? blob,
  ) {
    if (blob == null) return;
    if (blob.blobHash.isNotEmpty &&
        blob.blobPackOffset > 0 &&
        blob.blobPackLength > 0) {
      _registerPackEntry(
        index,
        blob.blobHash,
        blob.blobPackOffset,
        blob.blobPackLength,
      );
    }
  }

  static void _registerPackEntry(
    CanonicalHashMap<PackEntry> index,
    String rawHash,
    int offset,
    int length,
  ) {
    final clean = cleanHashPrefix(rawHash);
    final bytes = hexToBytes(clean);
    if (bytes.length != 16) return;
    index.putCanonical(
      rawHash,
      PackEntry(hashBlob: bytes, offset: offset, length: length),
    );
  }
}
