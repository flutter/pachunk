import 'dart:typed_data';

import 'package:flat_buffers/flat_buffers.dart' as fb;

import '../manifest_model.dart';
import 'flatbuffer_reader.dart';
import 'schema.dart';

/// FlatBuffer encoder and decoder for [ReleaseManifest].
/// Conforms to `manifest.fbs` schema definition with magic identifier 'FPM2'.
/// Supports composite matrix uniqueness: UNIQUE(version, path, host_os, host_arch, target_abi, is_debug_symbol).
class ManifestFlatBuffer {
  static const String fileIdentifier = 'FPM2';

  /// Magic identifier 'FPS1' for 5-tuple sharded multi-frame manifest shard slices.
  static const String shardFileIdentifier = 'FPS1';

  static int? _writeNonEmptyString(fb.Builder builder, String? value) =>
      (value != null && value.isNotEmpty) ? builder.writeString(value) : null;

  static int? _writeHashBlob(fb.Builder builder, String? hash) =>
      (hash != null && hash.isNotEmpty)
      ? builder.writeListUint8(hashStringToBlob(hash))
      : null;

  static ({List<ManifestChunk> pool, Map<String, int> indexMap})
  _buildChunkPool(
    List<ManifestArtifact> artifacts, {
    bool sortByPackOffset = true,
  }) {
    final uniqueChunks = <String, ManifestChunk>{};
    final chunkIndicesMap = <String, int>{};
    final chunkPoolList = <ManifestChunk>[];

    void addChunk(ManifestChunk c) {
      final key = cleanHashPrefix(c.hash);
      final existing = uniqueChunks[key];
      if (existing == null) {
        uniqueChunks[key] = c;
        chunkIndicesMap[key] = chunkPoolList.length;
        chunkPoolList.add(c);
      } else if (existing.packOffset == 0 && c.packOffset > 0) {
        uniqueChunks[key] = c;
        chunkPoolList[chunkIndicesMap[key]!] = c;
      }
    }

    for (final artifact in artifacts) {
      artifact.chunks?.forEach(addChunk);
      artifact.normalization?.refsChunks?.forEach(addChunk);
    }

    if (sortByPackOffset && chunkPoolList.length > 1) {
      chunkPoolList.sort(_compareChunksByOffset);
      for (int i = 0; i < chunkPoolList.length; i++) {
        chunkIndicesMap[cleanHashPrefix(chunkPoolList[i].hash)] = i;
      }
    }
    return (pool: chunkPoolList, indexMap: chunkIndicesMap);
  }

  static int _compareChunksByOffset(ManifestChunk a, ManifestChunk b) {
    final offsetCmp = a.packOffset.compareTo(b.packOffset);
    if (offsetCmp != 0) return offsetCmp;
    return cleanHashPrefix(a.hash).compareTo(cleanHashPrefix(b.hash));
  }

  static bool _canEncodeColumnarChunkPool(List<ManifestChunk> chunkPoolList) {
    for (final c in chunkPoolList) {
      if (hashStringToBlob(c.hash).length != 16) return false;
    }
    return true;
  }

  static int? _writeChunkPoolColumns(
    fb.Builder builder,
    List<ManifestChunk> chunkPoolList,
  ) {
    if (chunkPoolList.isEmpty) return null;
    final n = chunkPoolList.length;
    final hashes = Uint8List(n * 16);
    final sizes = Uint32List(n);
    final packLengths = Uint32List(n);
    var hasNonZeroPackLength = false;
    final baseOffset = _checkNonNegative(
      chunkPoolList[0].packOffset,
      'chunk.packOffset',
    );
    final excIndices = <int>[];
    final excGaps = <int>[];

    for (int i = 0; i < n; i++) {
      final c = chunkPoolList[i];
      FlatBufferTableReader.checkUint32(c.size, 'chunk.size');
      FlatBufferTableReader.checkUint32(c.packLength, 'chunk.packLength');
      final offset = _checkNonNegative(c.packOffset, 'chunk.packOffset');
      hashes.setRange(i * 16, i * 16 + 16, hashStringToBlob(c.hash));
      sizes[i] = c.size;
      packLengths[i] = c.packLength;
      if (c.packLength != 0) hasNonZeroPackLength = true;
      if (i > 0) {
        final prev = chunkPoolList[i - 1];
        final gap = offset - (prev.packOffset + prev.packLength);
        if (gap != 0) {
          excIndices.add(i);
          excGaps.add(gap);
        }
      }
    }

    final hashesOffset = builder.writeListUint8(hashes);
    final sizesOffset = builder.writeListUint32(sizes);
    final packLengthsOffset = hasNonZeroPackLength
        ? builder.writeListUint32(packLengths)
        : null;
    final excIndexOffset = excIndices.isNotEmpty
        ? builder.writeListUint32(excIndices)
        : null;
    final excGapOffset = excGaps.isNotEmpty
        ? builder.writeListInt64(excGaps)
        : null;

    builder.startTable(6);
    builder.addOffset(0, hashesOffset);
    builder.addOffset(1, sizesOffset);
    if (packLengthsOffset != null) builder.addOffset(2, packLengthsOffset);
    if (baseOffset != 0) builder.addUint64(3, baseOffset);
    if (excIndexOffset != null) builder.addOffset(4, excIndexOffset);
    if (excGapOffset != null) builder.addOffset(5, excGapOffset);
    return builder.endTable();
  }

  static int? _writeChunkPoolVector(
    fb.Builder builder,
    List<ManifestChunk> chunkPoolList,
  ) {
    if (chunkPoolList.isEmpty) return null;
    final chunkDefOffsets = <int>[];
    for (final c in chunkPoolList) {
      FlatBufferTableReader.checkUint32(c.size, 'chunk.size');
      FlatBufferTableReader.checkUint32(c.packLength, 'chunk.packLength');
      final hashOffset = builder.writeListUint8(hashStringToBlob(c.hash));
      builder.startTable(4);
      builder.addOffset(0, hashOffset);
      builder.addUint32(1, c.size);
      builder.addUint64(2, c.packOffset);
      builder.addUint32(3, c.packLength);
      chunkDefOffsets.add(builder.endTable());
    }
    return builder.writeList(chunkDefOffsets);
  }

  static int? _writeChunkIndicesVector(
    fb.Builder builder,
    List<ManifestChunk>? chunks,
    Map<String, int> chunkIndicesMap,
  ) {
    if (chunks == null || chunks.isEmpty) return null;
    final indices = <int>[];
    for (final c in chunks) {
      final idx = chunkIndicesMap[cleanHashPrefix(c.hash)];
      if (idx == null) {
        throw StateError('Chunk ${c.hash} missing from serialized chunk pool');
      }
      indices.add(idx);
    }
    return builder.writeListUint32(indices);
  }

  static int? _writeNormalizationTable(
    fb.Builder builder,
    NormalizationMetadata? norm,
    Map<String, int> chunkIndicesMap,
  ) {
    if (norm == null) return null;
    FlatBufferTableReader.checkUint32(norm.refsSize, 'normalization.refsSize');
    FlatBufferTableReader.checkUint32(
      norm.refsPackLength,
      'normalization.refsPackLength',
    );
    final engineOffset = builder.writeString(norm.engine);
    final skelHashOffset = _writeHashBlob(builder, norm.skeletonHash);
    final refsHashOffset = _writeHashBlob(builder, norm.refsHash);
    final refsUrlOffset = builder.writeString(norm.refsUrl);
    final refsChunkIndicesOffset = _writeChunkIndicesVector(
      builder,
      norm.refsChunks,
      chunkIndicesMap,
    );

    builder.startTable(9);
    builder.addOffset(0, engineOffset);
    builder.addUint64(1, norm.skeletonSize);
    if (skelHashOffset != null) builder.addOffset(2, skelHashOffset);
    builder.addUint32(3, norm.refsSize);
    if (refsHashOffset != null) builder.addOffset(4, refsHashOffset);
    builder.addOffset(5, refsUrlOffset);
    builder.addUint64(6, norm.refsPackOffset);
    builder.addUint32(7, norm.refsPackLength);
    if (refsChunkIndicesOffset != null) {
      builder.addOffset(8, refsChunkIndicesOffset);
    }
    return builder.endTable();
  }

  static int? _writeBlobTable(fb.Builder builder, BlobMetadata? b) {
    if (b == null) return null;
    FlatBufferTableReader.checkUint32(b.blobPackLength, 'blob.blobPackLength');
    final algoOffset = builder.writeString(b.compressionAlgorithm);
    final encodedBlobHash =
        (b.compressionAlgorithm == 'symlink' &&
            b.blobHash.isNotEmpty &&
            !b.blobHash.startsWith('symlink:'))
        ? 'symlink:${b.blobHash}'
        : b.blobHash;
    final bHashOffset = _writeHashBlob(builder, encodedBlobHash);
    final bUrlOffset = builder.writeString(b.blobUrl);

    builder.startTable(6);
    builder.addUint64(0, b.compressedSize);
    builder.addOffset(1, algoOffset);
    if (bHashOffset != null) builder.addOffset(2, bHashOffset);
    builder.addOffset(3, bUrlOffset);
    builder.addUint64(4, b.blobPackOffset);
    builder.addUint32(5, b.blobPackLength);
    return builder.endTable();
  }

  static int _writeArtifactTable(
    fb.Builder builder,
    ManifestArtifact artifact,
    Map<String, int> chunkIndicesMap,
  ) {
    final normOffset = _writeNormalizationTable(
      builder,
      artifact.normalization,
      chunkIndicesMap,
    );
    final chunkIndicesOffset = _writeChunkIndicesVector(
      builder,
      artifact.chunks,
      chunkIndicesMap,
    );
    final blobOffset = _writeBlobTable(builder, artifact.blob);

    final pathOffset = builder.writeString(artifact.path);
    final routingOffset = builder.writeString(artifact.routingType);
    final hashOffset = _writeHashBlob(builder, artifact.finalHash);
    final compOffset = builder.writeString(artifact.component);
    final subCompOffset = artifact.subComponent != null
        ? builder.writeString(artifact.subComponent!)
        : null;
    final hostOsOffset = builder.writeString(artifact.hostOs);
    final hostArchOffset = builder.writeString(artifact.hostArch);
    final targetAbiOffset = builder.writeString(artifact.targetAbi);
    final buildModeOffset = builder.writeString(artifact.buildMode);

    builder.startTable(17);
    builder.addOffset(0, pathOffset);
    builder.addOffset(1, routingOffset);
    builder.addUint64(2, artifact.finalSize);
    if (hashOffset != null) builder.addOffset(3, hashOffset);
    if (artifact.mode != null) {
      FlatBufferTableReader.checkUint32(artifact.mode!, 'artifact.mode');
      builder.addUint32(4, artifact.mode!);
    }
    if (normOffset != null) builder.addOffset(5, normOffset);
    if (chunkIndicesOffset != null) builder.addOffset(6, chunkIndicesOffset);
    if (blobOffset != null) builder.addOffset(7, blobOffset);
    builder.addOffset(8, compOffset);
    if (subCompOffset != null) builder.addOffset(9, subCompOffset);
    builder.addOffset(10, hostOsOffset);
    builder.addOffset(11, hostArchOffset);
    builder.addOffset(12, targetAbiOffset);
    builder.addOffset(13, buildModeOffset);
    builder.addBool(14, artifact.isRequired);
    builder.addBool(15, artifact.isDebugSymbol);
    final pkgIdx = artifact.sourcePackageIndex;
    if (pkgIdx != null && pkgIdx >= 0 && pkgIdx < 0xFFFF) {
      builder.addUint16(16, pkgIdx);
    }
    return builder.endTable();
  }

  static int? _writeUpstreamArtifactsVector(
    fb.Builder builder,
    List<UpstreamDownloadArtifact>? upstreamArtifacts,
  ) {
    if (upstreamArtifacts == null || upstreamArtifacts.isEmpty) return null;
    final uOffsets = <int>[
      for (final u in upstreamArtifacts)
        _writeUpstreamArtifactTable(builder, u),
    ];
    return builder.writeList(uOffsets);
  }

  static int _writeUpstreamArtifactTable(
    fb.Builder builder,
    UpstreamDownloadArtifact u,
  ) {
    final catOff = builder.writeString(u.category);
    final nameOff = builder.writeString(u.name);
    final urlPathOff = builder.writeString(u.urlPath);
    final compOff = builder.writeString(u.component);
    final subCompOff = builder.writeString(u.subComponent);
    final hostOsOff = builder.writeString(u.hostOs);
    final hostArchOff = builder.writeString(u.hostArch);
    final targetAbiOff = builder.writeString(u.targetAbi);
    final buildModeOff = builder.writeString(u.buildMode);

    builder.startTable(11);
    builder.addOffset(0, catOff);
    builder.addOffset(1, nameOff);
    builder.addOffset(2, urlPathOff);
    builder.addOffset(3, compOff);
    builder.addOffset(4, subCompOff);
    builder.addOffset(5, hostOsOff);
    builder.addOffset(6, hostArchOff);
    builder.addOffset(7, targetAbiOff);
    builder.addOffset(8, buildModeOff);
    builder.addBool(9, u.isPrecacheArtifact);
    builder.addUint64(10, u.wireBytes);
    return builder.endTable();
  }

  /// Serializes a [ReleaseManifest] into FlatBuffer binary format bytes (.fb).
  ///
  /// When [useColumnarChunkPool] is `true` (the default) and every chunk hash
  /// is a 16-byte digest, the chunk pool is sorted by `packOffset` and encoded
  /// into `ChunkPoolColumnsFb` (field 13) with sparse gap exceptions.
  static Uint8List serialize(
    ReleaseManifest manifest, {
    bool useColumnarChunkPool = true,
    String fileIdentifier = fileIdentifier,
  }) {
    if (manifest.dictSize != null) {
      FlatBufferTableReader.checkUint32(
        manifest.dictSize!,
        'manifest.dictSize',
      );
    }
    if (manifest.dictLength != null) {
      FlatBufferTableReader.checkUint32(
        manifest.dictLength!,
        'manifest.dictLength',
      );
    }

    final builder = fb.Builder(initialSize: 4096);
    final (:pool, :indexMap) = _buildChunkPool(
      manifest.artifacts,
      sortByPackOffset: useColumnarChunkPool,
    );
    final encodeColumns =
        useColumnarChunkPool && _canEncodeColumnarChunkPool(pool);
    final chunkPoolVectorOffset = encodeColumns
        ? null
        : _writeChunkPoolVector(builder, pool);
    final chunkPoolColumnsOffset = encodeColumns
        ? _writeChunkPoolColumns(builder, pool)
        : null;
    final artifactOffsets = <int>[
      for (final artifact in manifest.artifacts)
        _writeArtifactTable(builder, artifact, indexMap),
    ];
    final artifactsVectorOffset = builder.writeList(artifactOffsets);
    final upstreamVectorOffset = _writeUpstreamArtifactsVector(
      builder,
      manifest.upstreamArtifacts,
    );
    final buildMetadataOffset = BuildMetadataFlatBuffer.writeTable(
      builder,
      infoBlock: manifest.infoBlock,
      sourcePackages: manifest.sourcePackages ?? const [],
    );

    final versionOffset = builder.writeString(manifest.manifestVersion);
    final releaseIdOffset = builder.writeString(manifest.releaseId);
    final dictHashOffset = _writeHashBlob(builder, manifest.dictHash);
    final packUrlOffset = manifest.packUrl != null
        ? builder.writeString(manifest.packUrl!)
        : null;
    final engineRevOffset = _writeNonEmptyString(
      builder,
      manifest.engineRevision,
    );

    final rootOffset = _finishRootTable(
      builder,
      manifest: manifest,
      versionOffset: versionOffset,
      releaseIdOffset: releaseIdOffset,
      chunkPoolVectorOffset: chunkPoolVectorOffset,
      chunkPoolColumnsOffset: chunkPoolColumnsOffset,
      artifactsVectorOffset: artifactsVectorOffset,
      dictHashOffset: dictHashOffset,
      packUrlOffset: packUrlOffset,
      engineRevOffset: engineRevOffset,
      upstreamVectorOffset: upstreamVectorOffset,
      buildMetadataOffset: buildMetadataOffset,
    );
    builder.finish(rootOffset, fileIdentifier);
    return builder.buffer;
  }

  static int _finishRootTable(
    fb.Builder builder, {
    required ReleaseManifest manifest,
    required int versionOffset,
    required int releaseIdOffset,
    required int? chunkPoolVectorOffset,
    required int? chunkPoolColumnsOffset,
    required int artifactsVectorOffset,
    required int? dictHashOffset,
    required int? packUrlOffset,
    required int? engineRevOffset,
    required int? upstreamVectorOffset,
    required int? buildMetadataOffset,
  }) {
    builder.startTable(14);
    builder.addOffset(0, versionOffset);
    builder.addOffset(1, releaseIdOffset);
    builder.addUint64(2, manifest.totalUncompressedSize);
    if (chunkPoolVectorOffset != null) {
      builder.addOffset(3, chunkPoolVectorOffset);
    }
    builder.addOffset(4, artifactsVectorOffset);
    if (dictHashOffset != null) builder.addOffset(5, dictHashOffset);
    if (manifest.dictSize != null) builder.addUint32(6, manifest.dictSize!);
    if (packUrlOffset != null) builder.addOffset(7, packUrlOffset);
    if (manifest.dictOffset != null) builder.addUint64(8, manifest.dictOffset!);
    if (manifest.dictLength != null) builder.addUint32(9, manifest.dictLength!);
    if (engineRevOffset != null) builder.addOffset(10, engineRevOffset);
    if (upstreamVectorOffset != null) {
      builder.addOffset(11, upstreamVectorOffset);
    }
    if (buildMetadataOffset != null) builder.addOffset(12, buildMetadataOffset);
    if (chunkPoolColumnsOffset != null) {
      builder.addOffset(13, chunkPoolColumnsOffset);
    }
    return builder.endTable();
  }

  /// Deserializes FlatBuffer binary format bytes (.fb) back into a [ReleaseManifest].
  static ReleaseManifest deserialize(
    Uint8List bytes, {
    String fileIdentifier = fileIdentifier,
  }) {
    final buffer = FlatBufferTableReader.createBoundedContext(
      bytes,
      fileIdentifier,
    );
    final rootOffset = buffer.derefObject(0);

    final version = FlatBufferTableReader.readString(
      buffer,
      rootOffset,
      0,
      '2.0',
    );
    final releaseId = FlatBufferTableReader.readString(
      buffer,
      rootOffset,
      1,
      '',
    );
    final totalUncompressed = _checkNonNegative(
      FlatBufferTableReader.readUint64(buffer, rootOffset, 2, 0),
      'totalUncompressedSize',
    );
    final chunkPool = _readManifestChunkPool(buffer, rootOffset);
    final artifactsList =
        FlatBufferTableReader.readTableVector<ManifestArtifact>(
          buffer,
          rootOffset,
          4,
          (bc, off) => _readArtifact(bc, off, chunkPool),
        );
    final dictHash = FlatBufferTableReader.readHashFieldNullable(
      buffer,
      rootOffset,
      5,
    );
    final dictSize = FlatBufferTableReader.readUint32Nullable(
      buffer,
      rootOffset,
      6,
    );
    final packUrl = FlatBufferTableReader.readStringNullable(
      buffer,
      rootOffset,
      7,
    );
    final dictOffset = FlatBufferTableReader.readUint64Nullable(
      buffer,
      rootOffset,
      8,
    );
    final dictLength = FlatBufferTableReader.readUint32Nullable(
      buffer,
      rootOffset,
      9,
    );
    final engineRevision = FlatBufferTableReader.readStringNullable(
      buffer,
      rootOffset,
      10,
    );
    final upstreamList =
        FlatBufferTableReader.readTableVector<UpstreamDownloadArtifact>(
          buffer,
          rootOffset,
          11,
          _readUpstreamArtifact,
        );
    final metaOffset = FlatBufferTableReader.getTableOffset(
      buffer,
      rootOffset,
      12,
    );
    final meta = metaOffset != null
        ? BuildMetadataFlatBuffer.readTable(buffer, metaOffset)
        : (
            infoBlock: <String, String>{},
            sourcePackages: <SourcePackageEntry>[],
          );

    return ReleaseManifest(
      manifestVersion: version,
      releaseId: releaseId,
      totalUncompressedSize: totalUncompressed,
      artifacts: artifactsList,
      dictHash: dictHash,
      dictSize: dictSize,
      packUrl: packUrl,
      dictOffset: dictOffset != null
          ? _checkNonNegative(dictOffset, 'dictOffset')
          : null,
      dictLength: dictLength,
      engineRevision: engineRevision,
      upstreamArtifacts: upstreamList.isNotEmpty ? upstreamList : null,
      sourcePackages: meta.sourcePackages.isNotEmpty
          ? meta.sourcePackages
          : null,
      infoBlock: meta.infoBlock,
    );
  }

  static int _checkNonNegative(int value, String fieldName) {
    if (value < 0) {
      throw FormatException('Negative $fieldName in FlatBuffer: $value');
    }
    return value;
  }

  static List<ManifestChunk> _resolveChunksByIndex(
    List<int> indices,
    List<ManifestChunk> chunkPool,
    String context,
  ) {
    final resolved = <ManifestChunk>[];
    for (final idx in indices) {
      if (idx < 0 || idx >= chunkPool.length) {
        throw FormatException(
          'Out-of-range chunk index $idx (pool size ${chunkPool.length}) in $context',
        );
      }
      resolved.add(chunkPool[idx]);
    }
    return resolved;
  }

  static MapEntry<String, String> _readInfoEntry(
    fb.BufferContext bc,
    int tableOffset,
  ) {
    final k = FlatBufferTableReader.readString(bc, tableOffset, 0, '');
    final v = FlatBufferTableReader.readString(bc, tableOffset, 1, '');
    return MapEntry(k, v);
  }

  static UpstreamDownloadArtifact _readUpstreamArtifact(
    fb.BufferContext bc,
    int tableOffset,
  ) {
    return UpstreamDownloadArtifact(
      category: FlatBufferTableReader.readString(bc, tableOffset, 0, 'Other'),
      name: FlatBufferTableReader.readString(bc, tableOffset, 1, ''),
      urlPath: FlatBufferTableReader.readString(bc, tableOffset, 2, ''),
      component: FlatBufferTableReader.readString(
        bc,
        tableOffset,
        3,
        'universal',
      ),
      subComponent: FlatBufferTableReader.readString(
        bc,
        tableOffset,
        4,
        'core',
      ),
      hostOs: FlatBufferTableReader.readString(bc, tableOffset, 5, 'any'),
      hostArch: FlatBufferTableReader.readString(bc, tableOffset, 6, 'any'),
      targetAbi: FlatBufferTableReader.readString(bc, tableOffset, 7, 'any'),
      buildMode: FlatBufferTableReader.readString(bc, tableOffset, 8, 'any'),
      isPrecacheArtifact: FlatBufferTableReader.readBool(
        bc,
        tableOffset,
        9,
        true,
      ),
      wireBytes: _checkNonNegative(
        FlatBufferTableReader.readUint64(bc, tableOffset, 10, 0),
        'upstreamArtifact.wireBytes',
      ),
    );
  }

  static ManifestArtifact _readArtifact(
    fb.BufferContext bc,
    int offset,
    List<ManifestChunk> chunkPool,
  ) {
    final path = FlatBufferTableReader.readString(bc, offset, 0, '');
    final routingType = FlatBufferTableReader.readString(bc, offset, 1, 'cdc');
    RoutingType.fromString(routingType);
    final finalSize = _checkNonNegative(
      FlatBufferTableReader.readUint64(bc, offset, 2, 0),
      'artifact.finalSize',
    );
    final finalHash = FlatBufferTableReader.readHashField(bc, offset, 3);
    final mode = FlatBufferTableReader.readUint32Nullable(bc, offset, 4);

    final normOffset = FlatBufferTableReader.getTableOffset(bc, offset, 5);
    final norm = normOffset != null
        ? _readNormalization(bc, normOffset, chunkPool)
        : null;

    final chunkIndices = FlatBufferTableReader.readUint32Vector(bc, offset, 6);
    final List<ManifestChunk>? chunks = chunkIndices.isNotEmpty
        ? _resolveChunksByIndex(chunkIndices, chunkPool, path)
        : (routingType == RoutingType.cdc.value && finalSize == 0
              ? const <ManifestChunk>[]
              : null);

    final blobOffset = FlatBufferTableReader.getTableOffset(bc, offset, 7);
    final blob = blobOffset != null ? _readBlob(bc, blobOffset) : null;

    return ManifestArtifact(
      path: path,
      routingType: routingType,
      finalSize: finalSize,
      finalHash: finalHash,
      mode: mode,
      component: FlatBufferTableReader.readString(bc, offset, 8, 'universal'),
      subComponent: FlatBufferTableReader.readStringNullable(bc, offset, 9),
      hostOs: FlatBufferTableReader.readString(bc, offset, 10, 'any'),
      hostArch: FlatBufferTableReader.readString(bc, offset, 11, 'any'),
      targetAbi: FlatBufferTableReader.readString(bc, offset, 12, 'any'),
      buildMode: FlatBufferTableReader.readString(bc, offset, 13, 'any'),
      isRequired: FlatBufferTableReader.readBool(bc, offset, 14, false),
      isDebugSymbol: FlatBufferTableReader.readBool(bc, offset, 15, false),
      normalization: norm,
      chunks: chunks,
      blob: blob,
      sourcePackageIndex: FlatBufferTableReader.readUint16Nullable(
        bc,
        offset,
        16,
      ),
    );
  }

  static List<ManifestChunk> _readManifestChunkPool(
    fb.BufferContext bc,
    int rootOffset,
  ) {
    final colsOffset = FlatBufferTableReader.getTableOffset(bc, rootOffset, 13);
    if (colsOffset != null) {
      return _readChunkPoolColumns(bc, colsOffset);
    }
    return FlatBufferTableReader.readTableVector<ManifestChunk>(
      bc,
      rootOffset,
      3,
      _readChunkDef,
    );
  }

  static List<ManifestChunk> _readChunkPoolColumns(
    fb.BufferContext bc,
    int colsOffset,
  ) {
    final hashes =
        FlatBufferTableReader.readUint8Vector(bc, colsOffset, 0) ??
        Uint8List(0);
    final sizes = FlatBufferTableReader.readUint32Vector(bc, colsOffset, 1);
    final n = sizes.length;
    if (hashes.length != n * 16) {
      throw FormatException(
        'ChunkPoolColumnsFb.hashes length (${hashes.length}) does not match '
        'sizes.length * 16 (${n * 16})',
      );
    }
    final packLengths = FlatBufferTableReader.readUint32Vector(
      bc,
      colsOffset,
      2,
    );
    if (packLengths.isNotEmpty && packLengths.length != n) {
      throw FormatException(
        'ChunkPoolColumnsFb.pack_lengths length (${packLengths.length}) '
        'does not match sizes.length ($n)',
      );
    }
    final baseOffset = _checkNonNegative(
      FlatBufferTableReader.readUint64(bc, colsOffset, 3, 0),
      'ChunkPoolColumnsFb.base_offset',
    );
    final excIndices = FlatBufferTableReader.readUint32Vector(
      bc,
      colsOffset,
      4,
    );
    final excGaps = FlatBufferTableReader.readInt64Vector(bc, colsOffset, 5);
    final packOffsets = _reconstructPackOffsets(
      count: n,
      baseOffset: baseOffset,
      packLengths: packLengths,
      excIndices: excIndices,
      excGaps: excGaps,
    );

    final hasPackLengths = packLengths.isNotEmpty;
    return List<ManifestChunk>.generate(n, (i) {
      final hashSlice = Uint8List.sublistView(hashes, i * 16, i * 16 + 16);
      return ManifestChunk(
        hash: 'xxh128:${bytesToHex(hashSlice)}',
        size: sizes[i],
        packOffset: packOffsets[i],
        packLength: hasPackLengths ? packLengths[i] : 0,
      );
    }, growable: false);
  }

  static Int64List _reconstructPackOffsets({
    required int count,
    required int baseOffset,
    required List<int> packLengths,
    required List<int> excIndices,
    required List<int> excGaps,
  }) {
    if (excIndices.length != excGaps.length) {
      throw FormatException(
        'ChunkPoolColumnsFb.exc_index length (${excIndices.length}) '
        'does not match exc_gap length (${excGaps.length})',
      );
    }
    final packOffsets = Int64List(count);
    if (count == 0) return packOffsets;
    packOffsets[0] = baseOffset;

    var prevIdx = 0;
    for (int k = 0; k < excIndices.length; k++) {
      final idx = excIndices[k];
      if (idx <= prevIdx || idx >= count) {
        throw FormatException(
          'ChunkPoolColumnsFb.exc_index[$k] ($idx) out of strictly increasing bounds 1..${count - 1}',
        );
      }
      packOffsets[idx] = excGaps[k];
      prevIdx = idx;
    }

    final hasPackLengths = packLengths.isNotEmpty;
    for (int i = 1; i < count; i++) {
      final prevLen = hasPackLengths ? packLengths[i - 1] : 0;
      final nextOffset = packOffsets[i - 1] + prevLen + packOffsets[i];
      if (nextOffset < 0) {
        throw FormatException(
          'ChunkPoolColumnsFb reconstructed negative packOffset ($nextOffset) at index $i',
        );
      }
      packOffsets[i] = nextOffset;
    }
    return packOffsets;
  }

  static ManifestChunk _readChunkDef(fb.BufferContext bc, int offset) {
    final hash = FlatBufferTableReader.readHashField(bc, offset, 0);
    final size = FlatBufferTableReader.readUint32(bc, offset, 1, 0);
    final packOffset = _checkNonNegative(
      FlatBufferTableReader.readUint64(bc, offset, 2, 0),
      'chunk.packOffset',
    );
    final packLength = FlatBufferTableReader.readUint32(bc, offset, 3, 0);
    return ManifestChunk(
      hash: hash,
      size: size,
      packOffset: packOffset,
      packLength: packLength,
    );
  }

  static NormalizationMetadata _readNormalization(
    fb.BufferContext bc,
    int offset,
    List<ManifestChunk> chunkPool,
  ) {
    final engine = FlatBufferTableReader.readString(bc, offset, 0, '');
    final skeletonSize = _checkNonNegative(
      FlatBufferTableReader.readUint64(bc, offset, 1, 0),
      'normalization.skeletonSize',
    );
    final skeletonHash = FlatBufferTableReader.readHashField(bc, offset, 2);
    final refsSize = FlatBufferTableReader.readUint32(bc, offset, 3, 0);
    final refsHash = FlatBufferTableReader.readHashField(bc, offset, 4);
    final refsUrl = FlatBufferTableReader.readString(bc, offset, 5, '');
    final refsPackOffset = _checkNonNegative(
      FlatBufferTableReader.readUint64(bc, offset, 6, 0),
      'normalization.refsPackOffset',
    );
    final refsPackLength = FlatBufferTableReader.readUint32(bc, offset, 7, 0);
    final refsChunkIndices = FlatBufferTableReader.readUint32Vector(
      bc,
      offset,
      8,
    );
    final refsChunks = refsChunkIndices.isNotEmpty
        ? _resolveChunksByIndex(refsChunkIndices, chunkPool, 'normalization')
        : null;

    return NormalizationMetadata(
      engine: engine,
      skeletonSize: skeletonSize,
      skeletonHash: skeletonHash,
      refsSize: refsSize,
      refsHash: refsHash,
      refsUrl: refsUrl,
      refsPackOffset: refsPackOffset,
      refsPackLength: refsPackLength,
      refsChunks: refsChunks,
    );
  }

  static BlobMetadata _readBlob(fb.BufferContext bc, int offset) {
    final compressedSize = _checkNonNegative(
      FlatBufferTableReader.readUint64(bc, offset, 0, 0),
      'blob.compressedSize',
    );
    final compressionAlgorithm = FlatBufferTableReader.readString(
      bc,
      offset,
      1,
      'zstd-19',
    );
    final decodedHash = FlatBufferTableReader.readHashField(bc, offset, 2);
    final blobUrl = FlatBufferTableReader.readString(bc, offset, 3, '');
    final String blobHash;
    if (compressionAlgorithm == 'symlink') {
      final stripped = decodedHash.startsWith('symlink:')
          ? decodedHash.substring(8)
          : decodedHash;
      blobHash = stripped.isNotEmpty ? stripped : blobUrl;
    } else {
      blobHash = decodedHash;
    }
    final blobPackOffset = _checkNonNegative(
      FlatBufferTableReader.readUint64(bc, offset, 4, 0),
      'blob.blobPackOffset',
    );
    final blobPackLength = FlatBufferTableReader.readUint32(bc, offset, 5, 0);

    return BlobMetadata(
      compressedSize: compressedSize,
      compressionAlgorithm: compressionAlgorithm,
      blobHash: blobHash,
      blobUrl: blobUrl,
      blobPackOffset: blobPackOffset,
      blobPackLength: blobPackLength,
    );
  }
}

/// Shared FlatBuffer encoder/decoder for [BuildMetadataFb] ('FPMB'), used identically
/// in both the Packfile header (`0x18..0x18+metadataSize`) and `ReleaseManifestFb` field 12.
class BuildMetadataFlatBuffer {
  static const String fileIdentifier = 'FPMB';

  static void _addOptOffset(fb.Builder b, int field, int? offset) {
    if (offset != null) b.addOffset(field, offset);
  }

  static void _addOptUint32(
    fb.Builder b,
    int field,
    int? value,
    String fieldName,
  ) {
    if (value != null) {
      FlatBufferTableReader.checkUint32(value, fieldName);
      b.addUint32(field, value);
    }
  }

  static void _addOptUint64(fb.Builder b, int field, int? value) {
    if (value != null) b.addUint64(field, value);
  }

  static int? _writeFastCdcSubTable(
    fb.Builder builder,
    Map<String, String> infoBlock,
  ) {
    final fVer = infoBlock[BuildInfoBlock.kFastCdcVersion];
    final fSeed = parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcGearSeed]);
    final fMin = parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcMinSize]);
    final fAvg = parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcAvgSize]);
    final fMax = parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcMaxSize]);
    final fMaskS = parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcMaskS]);
    final fMaskL = parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcMaskL]);
    final fShift = parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcShift]);
    final fPdb = parseFlexibleInt(
      infoBlock[BuildInfoBlock.kFastCdcPdbPageSize],
    );
    final hasAny =
        (fVer, fSeed, fMin, fAvg, fMax, fMaskS, fMaskL, fShift, fPdb) !=
        (null, null, null, null, null, null, null, null, null);
    if (!hasAny) return null;

    final fVerOff = fVer != null ? builder.writeString(fVer) : null;
    builder.startTable(9);
    _addOptOffset(builder, 0, fVerOff);
    _addOptUint64(builder, 1, fSeed);
    _addOptUint32(builder, 2, fMin, BuildInfoBlock.kFastCdcMinSize);
    _addOptUint32(builder, 3, fAvg, BuildInfoBlock.kFastCdcAvgSize);
    _addOptUint32(builder, 4, fMax, BuildInfoBlock.kFastCdcMaxSize);
    _addOptUint64(builder, 5, fMaskS);
    _addOptUint64(builder, 6, fMaskL);
    _addOptUint32(builder, 7, fShift, BuildInfoBlock.kFastCdcShift);
    _addOptUint32(builder, 8, fPdb, BuildInfoBlock.kFastCdcPdbPageSize);
    return builder.endTable();
  }

  static int? _writeZucchiniSubTable(
    fb.Builder builder,
    Map<String, String> infoBlock,
  ) {
    final zFmt = infoBlock[BuildInfoBlock.kZucchiniFormatVersion];
    final zRefBlk = parseFlexibleInt(
      infoBlock[BuildInfoBlock.kZucchiniRefBlockSize],
    );
    final zRefThr = parseFlexibleInt(
      infoBlock[BuildInfoBlock.kZucchiniRefsCdcThreshold],
    );
    if ((zFmt, zRefBlk, zRefThr) == (null, null, null)) return null;

    final zFmtOff = zFmt != null ? builder.writeString(zFmt) : null;
    builder.startTable(3);
    _addOptOffset(builder, 0, zFmtOff);
    _addOptUint32(builder, 1, zRefBlk, BuildInfoBlock.kZucchiniRefBlockSize);
    _addOptUint32(
      builder,
      2,
      zRefThr,
      BuildInfoBlock.kZucchiniRefsCdcThreshold,
    );
    return builder.endTable();
  }

  static int? _writeZipSubTable(
    fb.Builder builder,
    Map<String, String> infoBlock,
  ) {
    final libdefVer = infoBlock[BuildInfoBlock.kLibdeflateVersion];
    final zipLvl = parseFlexibleInt(
      infoBlock[BuildInfoBlock.kZipCompressionLevel],
    );
    final zipSpec = infoBlock[BuildInfoBlock.kZipCanonicalSpec];
    if ((libdefVer, zipLvl, zipSpec) == (null, null, null)) return null;

    final libdefOff = libdefVer != null ? builder.writeString(libdefVer) : null;
    final zipSpecOff = zipSpec != null ? builder.writeString(zipSpec) : null;
    builder.startTable(3);
    _addOptOffset(builder, 0, libdefOff);
    _addOptUint32(builder, 1, zipLvl, BuildInfoBlock.kZipCompressionLevel);
    _addOptOffset(builder, 2, zipSpecOff);
    return builder.endTable();
  }

  static int? _writeZstdSubTable(
    fb.Builder builder,
    Map<String, String> infoBlock,
  ) {
    final zstdVer = infoBlock[BuildInfoBlock.kZstdVersion];
    final zstdLvl = parseFlexibleInt(infoBlock[BuildInfoBlock.kZstdChunkLevel]);
    final zstdDict = parseFlexibleInt(infoBlock[BuildInfoBlock.kZstdDictSize]);
    if ((zstdVer, zstdLvl, zstdDict) == (null, null, null)) return null;

    final zstdVerOff = zstdVer != null ? builder.writeString(zstdVer) : null;
    builder.startTable(3);
    _addOptOffset(builder, 0, zstdVerOff);
    if (zstdLvl != null) builder.addInt32(1, zstdLvl);
    _addOptUint32(builder, 2, zstdDict, BuildInfoBlock.kZstdDictSize);
    return builder.endTable();
  }

  static int? _writePartitionSubTable(
    fb.Builder builder,
    Map<String, String> infoBlock,
  ) {
    final pThr = parseFlexibleInt(
      infoBlock[BuildInfoBlock.kPartitionThresholdBytes],
    );
    final pTarget = parseFlexibleInt(
      infoBlock[BuildInfoBlock.kPartitionTargetSliceBytes],
    );
    if ((pThr, pTarget) == (null, null)) return null;

    builder.startTable(2);
    _addOptUint64(builder, 0, pThr);
    _addOptUint64(builder, 1, pTarget);
    return builder.endTable();
  }

  static int? _writeSourcePackagesVector(
    fb.Builder builder,
    List<SourcePackageEntry> sourcePackages,
  ) {
    if (sourcePackages.isEmpty) return null;
    final pkgOffsets = <int>[];
    for (final pkg in sourcePackages) {
      final nameOff = builder.writeString(pkg.name);
      builder.startTable(2);
      builder.addOffset(0, nameOff);
      builder.addUint64(1, pkg.wireBytes);
      pkgOffsets.add(builder.endTable());
    }
    return builder.writeList(pkgOffsets);
  }

  static int? _writeInfoEntriesVector(
    fb.Builder builder,
    Map<String, String> infoBlock,
  ) {
    if (infoBlock.isEmpty) return null;
    final sortedKeys = infoBlock.keys.toList()..sort();
    final eOffsets = <int>[];
    for (final k in sortedKeys) {
      final kOff = builder.writeString(k);
      final vOff = builder.writeString(infoBlock[k] ?? '');
      builder.startTable(2);
      builder.addOffset(0, kOff);
      builder.addOffset(1, vOff);
      eOffsets.add(builder.endTable());
    }
    return builder.writeList(eOffsets);
  }

  /// Writes a `BuildMetadataFb` table into [builder] and returns its offset.
  /// Returns `null` if both [infoBlock] and [sourcePackages] are empty.
  static int? writeTable(
    fb.Builder builder, {
    required Map<String, String> infoBlock,
    List<SourcePackageEntry> sourcePackages = const [],
  }) {
    if (infoBlock.isEmpty && sourcePackages.isEmpty) return null;

    final fastcdcOffset = _writeFastCdcSubTable(builder, infoBlock);
    final zucchiniOffset = _writeZucchiniSubTable(builder, infoBlock);
    final zipOffset = _writeZipSubTable(builder, infoBlock);
    final zstdOffset = _writeZstdSubTable(builder, infoBlock);
    final partitionOffset = _writePartitionSubTable(builder, infoBlock);
    final chunkHashVal = infoBlock[BuildInfoBlock.kHashChunk];
    final chunkHashOff = chunkHashVal != null
        ? builder.writeString(chunkHashVal)
        : null;
    final fileHashVal = infoBlock[BuildInfoBlock.kHashFile];
    final fileHashOff = fileHashVal != null
        ? builder.writeString(fileHashVal)
        : null;
    final sourcePkgsVectorOffset = _writeSourcePackagesVector(
      builder,
      sourcePackages,
    );
    final entriesVectorOffset = _writeInfoEntriesVector(builder, infoBlock);

    builder.startTable(9);
    _addOptOffset(builder, 0, fastcdcOffset);
    _addOptOffset(builder, 1, zucchiniOffset);
    _addOptOffset(builder, 2, zipOffset);
    _addOptOffset(builder, 3, zstdOffset);
    _addOptOffset(builder, 4, partitionOffset);
    _addOptOffset(builder, 5, chunkHashOff);
    _addOptOffset(builder, 6, fileHashOff);
    _addOptOffset(builder, 7, sourcePkgsVectorOffset);
    _addOptOffset(builder, 8, entriesVectorOffset);
    return builder.endTable();
  }

  static void _putIfPresent(
    Map<String, String> infoBlock,
    String key,
    String? value,
  ) {
    if (value != null) infoBlock[key] = value;
  }

  static void _putIntIfPresent(
    Map<String, String> infoBlock,
    String key,
    int? value, {
    bool hex = false,
  }) {
    if (value != null) {
      infoBlock[key] = hex
          ? '0x${BigInt.from(value).toUnsigned(64).toRadixString(16)}'
          : '$value';
    }
  }

  static void _readFastCdcSubTable(
    fb.BufferContext bc,
    int? off,
    Map<String, String> infoBlock,
  ) {
    if (off == null) return;
    _putIfPresent(
      infoBlock,
      BuildInfoBlock.kFastCdcVersion,
      FlatBufferTableReader.readStringNullable(bc, off, 0),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kFastCdcGearSeed,
      FlatBufferTableReader.readUint64Nullable(bc, off, 1),
      hex: true,
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kFastCdcMinSize,
      FlatBufferTableReader.readUint32Nullable(bc, off, 2),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kFastCdcAvgSize,
      FlatBufferTableReader.readUint32Nullable(bc, off, 3),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kFastCdcMaxSize,
      FlatBufferTableReader.readUint32Nullable(bc, off, 4),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kFastCdcMaskS,
      FlatBufferTableReader.readUint64Nullable(bc, off, 5),
      hex: true,
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kFastCdcMaskL,
      FlatBufferTableReader.readUint64Nullable(bc, off, 6),
      hex: true,
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kFastCdcShift,
      FlatBufferTableReader.readUint32Nullable(bc, off, 7),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kFastCdcPdbPageSize,
      FlatBufferTableReader.readUint32Nullable(bc, off, 8),
    );
  }

  static void _readZucchiniSubTable(
    fb.BufferContext bc,
    int? off,
    Map<String, String> infoBlock,
  ) {
    if (off == null) return;
    _putIfPresent(
      infoBlock,
      BuildInfoBlock.kZucchiniFormatVersion,
      FlatBufferTableReader.readStringNullable(bc, off, 0),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kZucchiniRefBlockSize,
      FlatBufferTableReader.readUint32Nullable(bc, off, 1),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kZucchiniRefsCdcThreshold,
      FlatBufferTableReader.readUint32Nullable(bc, off, 2),
    );
  }

  static void _readZipSubTable(
    fb.BufferContext bc,
    int? off,
    Map<String, String> infoBlock,
  ) {
    if (off == null) return;
    _putIfPresent(
      infoBlock,
      BuildInfoBlock.kLibdeflateVersion,
      FlatBufferTableReader.readStringNullable(bc, off, 0),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kZipCompressionLevel,
      FlatBufferTableReader.readUint32Nullable(bc, off, 1),
    );
    _putIfPresent(
      infoBlock,
      BuildInfoBlock.kZipCanonicalSpec,
      FlatBufferTableReader.readStringNullable(bc, off, 2),
    );
  }

  static void _readZstdSubTable(
    fb.BufferContext bc,
    int? off,
    Map<String, String> infoBlock,
  ) {
    if (off == null) return;
    _putIfPresent(
      infoBlock,
      BuildInfoBlock.kZstdVersion,
      FlatBufferTableReader.readStringNullable(bc, off, 0),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kZstdChunkLevel,
      FlatBufferTableReader.readInt32Nullable(bc, off, 1),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kZstdDictSize,
      FlatBufferTableReader.readUint32Nullable(bc, off, 2),
    );
  }

  static void _readPartitionSubTable(
    fb.BufferContext bc,
    int? off,
    Map<String, String> infoBlock,
  ) {
    if (off == null) return;
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kPartitionThresholdBytes,
      FlatBufferTableReader.readUint64Nullable(bc, off, 0),
    );
    _putIntIfPresent(
      infoBlock,
      BuildInfoBlock.kPartitionTargetSliceBytes,
      FlatBufferTableReader.readUint64Nullable(bc, off, 1),
    );
  }

  /// Reads a `BuildMetadataFb` table at [tableOffset] from [bc].
  static ({
    Map<String, String> infoBlock,
    List<SourcePackageEntry> sourcePackages,
  })
  readTable(fb.BufferContext bc, int tableOffset) {
    final infoBlock = <String, String>{};
    _readFastCdcSubTable(
      bc,
      FlatBufferTableReader.getTableOffset(bc, tableOffset, 0),
      infoBlock,
    );
    _readZucchiniSubTable(
      bc,
      FlatBufferTableReader.getTableOffset(bc, tableOffset, 1),
      infoBlock,
    );
    _readZipSubTable(
      bc,
      FlatBufferTableReader.getTableOffset(bc, tableOffset, 2),
      infoBlock,
    );
    _readZstdSubTable(
      bc,
      FlatBufferTableReader.getTableOffset(bc, tableOffset, 3),
      infoBlock,
    );
    _readPartitionSubTable(
      bc,
      FlatBufferTableReader.getTableOffset(bc, tableOffset, 4),
      infoBlock,
    );
    _putIfPresent(
      infoBlock,
      BuildInfoBlock.kHashChunk,
      FlatBufferTableReader.readStringNullable(bc, tableOffset, 5),
    );
    _putIfPresent(
      infoBlock,
      BuildInfoBlock.kHashFile,
      FlatBufferTableReader.readStringNullable(bc, tableOffset, 6),
    );

    final sourcePackages =
        FlatBufferTableReader.readTableVector<SourcePackageEntry>(
          bc,
          tableOffset,
          7,
          _readSourcePackage,
        );
    final entries =
        FlatBufferTableReader.readTableVector<MapEntry<String, String>>(
          bc,
          tableOffset,
          8,
          ManifestFlatBuffer._readInfoEntry,
        );
    for (final e in entries) {
      if (e.key.isNotEmpty) {
        infoBlock[e.key] = e.value;
      }
    }

    return (infoBlock: infoBlock, sourcePackages: sourcePackages);
  }

  static SourcePackageEntry _readSourcePackage(
    fb.BufferContext bc,
    int tableOffset,
  ) {
    final name = FlatBufferTableReader.readString(bc, tableOffset, 0, '');
    final wireBytes = ManifestFlatBuffer._checkNonNegative(
      FlatBufferTableReader.readUint64(bc, tableOffset, 1, 0),
      'sourcePackage.wireBytes',
    );
    return SourcePackageEntry(name: name, wireBytes: wireBytes);
  }

  /// Serializes standalone BuildMetadataFb bytes with 'FPMB' identifier for FPAC header.
  static Uint8List serialize({
    required Map<String, String> infoBlock,
    List<SourcePackageEntry> sourcePackages = const [],
  }) {
    if (infoBlock.isEmpty && sourcePackages.isEmpty) return Uint8List(0);
    final builder = fb.Builder(initialSize: 512);
    final rootOffset = writeTable(
      builder,
      infoBlock: infoBlock,
      sourcePackages: sourcePackages,
    );
    if (rootOffset == null) return Uint8List(0);
    builder.finish(rootOffset, fileIdentifier);
    return builder.buffer;
  }

  /// Deserializes standalone BuildMetadataFb bytes from FPAC header.
  static ({
    Map<String, String> infoBlock,
    List<SourcePackageEntry> sourcePackages,
  })
  deserialize(Uint8List bytes) {
    if (bytes.isEmpty) {
      return (
        infoBlock: <String, String>{},
        sourcePackages: <SourcePackageEntry>[],
      );
    }
    final buffer = FlatBufferTableReader.createBoundedContext(
      bytes,
      fileIdentifier,
    );
    final rootOffset = buffer.derefObject(0);
    return readTable(buffer, rootOffset);
  }
}
