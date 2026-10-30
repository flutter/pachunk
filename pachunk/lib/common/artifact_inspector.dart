// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../client/pack_downloader.dart';
import '../fastcdc.dart';
import '../manifest_model.dart';
import '../tri_path_dispatcher.dart';
import 'component_filter.dart';
import 'manifest_converter.dart';
import 'manifest_flatbuffer.dart';
import 'packfile.dart';
import 'project_profile.dart';
import 'schema.dart';
import 'sharded_manifest_codec.dart';

// =============================================================================
// Formatter Utilities
// =============================================================================

/// Formats byte counts into human-readable strings (B, KiB, MiB, GiB).
String formatByteSize(int bytes) {
  if (bytes < 0) return '-${formatByteSize(-bytes)}';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(2)} KiB';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MiB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GiB';
}

/// Formats byte counts in decimal MB/GB (for wire transfer headers).
String formatDecimalByteSize(int bytes) {
  if (bytes < 0) return '-${formatDecimalByteSize(-bytes)}';
  if (bytes < 1000) return '$bytes B';
  if (bytes < 1000 * 1000) {
    return '${(bytes / 1000).toStringAsFixed(2)} KB';
  }
  if (bytes < 1000 * 1000 * 1000) {
    return '${(bytes / (1000 * 1000)).toStringAsFixed(2)} MB';
  }
  return '${(bytes / (1000 * 1000 * 1000)).toStringAsFixed(2)} GB';
}

/// Formats integer with thousands commas (e.g. 12,345).
String formatIntWithCommas(int value) {
  final str = '$value';
  final len = str.length;
  if (len <= 3) return str;
  final buffer = StringBuffer();
  final firstGroupLen = len % 3 == 0 ? 3 : len % 3;
  buffer.write(str.substring(0, firstGroupLen));
  for (var i = firstGroupLen; i < len; i += 3) {
    buffer.write(',');
    buffer.write(str.substring(i, i + 3));
  }
  return buffer.toString();
}

// =============================================================================
// Mode 1: Developer Diagnostics Models
// =============================================================================

/// Chunking and normalization parameters from BuildMetadata and info_block.
final class ChunkingNormParameters {
  final String profileName;
  final int minSize;
  final int avgSize;
  final int maxSize;
  final int maskS;
  final int maskL;
  final int shift;
  final int gearSeed;
  final int pdbPageSize;
  final String disassembler;
  final String wasmNormalizer;
  final String archivePolicy;
  final int inlineRefsThreshold;

  const ChunkingNormParameters({
    required this.profileName,
    required this.minSize,
    required this.avgSize,
    required this.maxSize,
    required this.maskS,
    required this.maskL,
    required this.shift,
    required this.gearSeed,
    required this.pdbPageSize,
    required this.disassembler,
    required this.wasmNormalizer,
    required this.archivePolicy,
    required this.inlineRefsThreshold,
  });

  Map<String, dynamic> toJson() => {
    'profile_name': profileName,
    'raw_min_size': minSize,
    'raw_avg_size': avgSize,
    'raw_max_size': maxSize,
    'mask_s': FastCdcConfig.formatMaskHex(maskS),
    'mask_l': FastCdcConfig.formatMaskHex(maskL),
    'shift': shift,
    'gear_seed': FastCdcConfig.formatGearSeedHex(gearSeed),
    'pdb_page_size': pdbPageSize,
    'disassembler': disassembler,
    'wasm_normalizer': wasmNormalizer,
    'archive_policy': archivePolicy,
    'inline_refs_threshold': inlineRefsThreshold,
  };
}

/// Compression and container parameters from packfile/manifest headers.
final class CompressionContainerParameters {
  final String compressionPreset;
  final int zstdChunkLevel;
  final String zstdVersion;
  final String windowLog;
  final bool hasZdict;
  final String? dictHash;
  final int dictLength;
  final int dictOffset;
  final String manifestEncoding;
  final int totalChunks;
  final int contiguousChunks;
  final int gapExceptions;
  final double contiguityRatio;

  const CompressionContainerParameters({
    required this.compressionPreset,
    required this.zstdChunkLevel,
    required this.zstdVersion,
    required this.windowLog,
    required this.hasZdict,
    this.dictHash,
    required this.dictLength,
    required this.dictOffset,
    required this.manifestEncoding,
    required this.totalChunks,
    required this.contiguousChunks,
    required this.gapExceptions,
    required this.contiguityRatio,
  });

  Map<String, dynamic> toJson() => {
    'compression_preset': compressionPreset,
    'zstd_chunk_level': zstdChunkLevel,
    'zstd_version': zstdVersion,
    'window_log': windowLog,
    'has_zdict': hasZdict,
    if (dictHash != null) 'dict_hash': dictHash,
    'dict_length': dictLength,
    'dict_offset': dictOffset,
    'manifest_encoding': manifestEncoding,
    'total_chunks': totalChunks,
    'contiguous_chunks': contiguousChunks,
    'gap_exceptions': gapExceptions,
    'contiguity_ratio': contiguityRatio,
  };
}

/// Individual row in the stream and routing breakdown.
final class StreamRoutingRow {
  final String name;
  final int files;
  final int logicalSize;
  final int uniqueChunks;
  final int packWireBytes;
  final double compressionRatio;
  final double sharePercent;
  final List<StreamRoutingRow> subRows;

  const StreamRoutingRow({
    required this.name,
    required this.files,
    required this.logicalSize,
    required this.uniqueChunks,
    required this.packWireBytes,
    required this.compressionRatio,
    required this.sharePercent,
    this.subRows = const [],
  });

  Map<String, dynamic> toJson() => {
    'name': name,
    'files': files,
    'logical_size': logicalSize,
    'unique_chunks': uniqueChunks,
    'pack_wire_bytes': packWireBytes,
    'compression_ratio': compressionRatio,
    'share_percent': sharePercent,
    if (subRows.isNotEmpty) 'sub_rows': [for (final r in subRows) r.toJson()],
  };
}

/// Stream and routing breakdown table metrics.
final class StreamRoutingBreakdown {
  final int totalFiles;
  final int totalLogicalSize;
  final int totalUniqueChunks;
  final int totalPackWireBytes;
  final double overallCompressionRatio;
  final List<StreamRoutingRow> rows;

  const StreamRoutingBreakdown({
    required this.totalFiles,
    required this.totalLogicalSize,
    required this.totalUniqueChunks,
    required this.totalPackWireBytes,
    required this.overallCompressionRatio,
    required this.rows,
  });

  Map<String, dynamic> toJson() => {
    'total_files': totalFiles,
    'total_logical_size': totalLogicalSize,
    'total_unique_chunks': totalUniqueChunks,
    'total_pack_wire_bytes': totalPackWireBytes,
    'overall_compression_ratio': overallCompressionRatio,
    'rows': [for (final r in rows) r.toJson()],
  };
}

/// Synthesized reproduction CLI commands.
final class SynthesizedReproduction {
  final String pachunkPackCommand;
  final String? ingestFlutterSdkCommand;

  const SynthesizedReproduction({
    required this.pachunkPackCommand,
    this.ingestFlutterSdkCommand,
  });

  Map<String, dynamic> toJson() => {
    'pachunk_pack_command': pachunkPackCommand,
    if (ingestFlutterSdkCommand != null)
      'ingest_flutter_sdk_command': ingestFlutterSdkCommand,
  };
}

/// Comprehensive Mode 1 Developer Diagnostics Report.
final class ArtifactDiagnosticReport {
  final String targetPath;
  final String targetKind; // 'manifest' or 'packfile'
  final int targetFileBytes;
  final int? manifestWireBytes;
  final int? manifestRawBytes;
  final int? packFileBytes;
  final int packPayloadSpanBytes;
  final String releaseVersion;
  final String targetEngineSha;
  final String channel;
  final String gitRevision;
  final String createdAtUtc;
  final int sourcePackagesCount;
  final List<String> sourcePackages;
  final ChunkingNormParameters chunking;
  final CompressionContainerParameters compression;
  final StreamRoutingBreakdown routing;
  final SynthesizedReproduction reproduction;

  const ArtifactDiagnosticReport({
    required this.targetPath,
    required this.targetKind,
    required this.targetFileBytes,
    this.manifestWireBytes,
    this.manifestRawBytes,
    this.packFileBytes,
    required this.packPayloadSpanBytes,
    required this.releaseVersion,
    required this.targetEngineSha,
    required this.channel,
    required this.gitRevision,
    required this.createdAtUtc,
    required this.sourcePackagesCount,
    required this.sourcePackages,
    required this.chunking,
    required this.compression,
    required this.routing,
    required this.reproduction,
  });

  Map<String, dynamic> toJson() => {
    'target_path': targetPath,
    'target_kind': targetKind,
    'target_file_bytes': targetFileBytes,
    if (manifestWireBytes != null) 'manifest_wire_bytes': manifestWireBytes,
    if (manifestRawBytes != null) 'manifest_raw_bytes': manifestRawBytes,
    if (packFileBytes != null) 'pack_file_bytes': packFileBytes,
    'pack_payload_span_bytes': packPayloadSpanBytes,
    'release_version': releaseVersion,
    'target_engine_sha': targetEngineSha,
    'channel': channel,
    'git_revision': gitRevision,
    'created_at_utc': createdAtUtc,
    'source_packages_count': sourcePackagesCount,
    'source_packages': sourcePackages,
    'chunking': chunking.toJson(),
    'compression': compression.toJson(),
    'routing': routing.toJson(),
    'reproduction': reproduction.toJson(),
  };
}

// =============================================================================
// Mode 2: Client Cost Estimator Models
// =============================================================================

/// Summary of local disk reuse vs newly downloaded workload.
final class LocalReuseSummary {
  final int preservedFiles;
  final int preservedLogicalBytes;
  final int modifiedOrNewFiles;
  final int modifiedOrNewLogicalBytes;
  final int totalTargetChunks;
  final int reusedChunks;
  final int reusedWireBytes;
  final int reusedLogicalBytes;
  final double chunkHitRate;

  const LocalReuseSummary({
    required this.preservedFiles,
    required this.preservedLogicalBytes,
    required this.modifiedOrNewFiles,
    required this.modifiedOrNewLogicalBytes,
    required this.totalTargetChunks,
    required this.reusedChunks,
    required this.reusedWireBytes,
    required this.reusedLogicalBytes,
    required this.chunkHitRate,
  });

  Map<String, dynamic> toJson() => {
    'preserved_files': preservedFiles,
    'preserved_logical_bytes': preservedLogicalBytes,
    'modified_or_new_files': modifiedOrNewFiles,
    'modified_or_new_logical_bytes': modifiedOrNewLogicalBytes,
    'total_target_chunks': totalTargetChunks,
    'reused_chunks': reusedChunks,
    'reused_wire_bytes': reusedWireBytes,
    'reused_logical_bytes': reusedLogicalBytes,
    'chunk_hit_rate': chunkHitRate,
  };
}

/// Download item breakdown row.
final class NetworkDownloadItem {
  final String category;
  final int count;
  final String unit;
  final int uncompressedBytes;
  final int wireBytes;
  final double sharePercent;

  const NetworkDownloadItem({
    required this.category,
    required this.count,
    required this.unit,
    required this.uncompressedBytes,
    required this.wireBytes,
    required this.sharePercent,
  });

  Map<String, dynamic> toJson() => {
    'category': category,
    'count': count,
    'unit': unit,
    'uncompressed_bytes': uncompressedBytes,
    'wire_bytes': wireBytes,
    'share_percent': sharePercent,
  };
}

/// Complete network download breakdown including HTTP range coalescing.
final class NetworkDownloadBreakdown {
  final int totalMissingChunks;
  final int totalUncompressedBytes;
  final int totalWireBytes;
  final int httpRangeCount;
  final int coalescedGapBytes;
  final double savingsPercent;
  final List<NetworkDownloadItem> items;

  const NetworkDownloadBreakdown({
    required this.totalMissingChunks,
    required this.totalUncompressedBytes,
    required this.totalWireBytes,
    required this.httpRangeCount,
    required this.coalescedGapBytes,
    required this.savingsPercent,
    required this.items,
  });

  Map<String, dynamic> toJson() => {
    'total_missing_chunks': totalMissingChunks,
    'total_uncompressed_bytes': totalUncompressedBytes,
    'total_wire_bytes': totalWireBytes,
    'http_range_count': httpRangeCount,
    'coalesced_gap_bytes': coalescedGapBytes,
    'savings_percent': savingsPercent,
    'items': [for (final item in items) item.toJson()],
  };
}

/// Component slice matrix row.
final class ComponentSliceEstimate {
  final String component;
  final int files;
  final int logicalBytes;
  final int wireBytes;
  final int? deltaWireBytes;
  final bool included;

  const ComponentSliceEstimate({
    required this.component,
    required this.files,
    required this.logicalBytes,
    required this.wireBytes,
    this.deltaWireBytes,
    required this.included,
  });

  Map<String, dynamic> toJson() => {
    'component': component,
    'files': files,
    'logical_bytes': logicalBytes,
    'wire_bytes': wireBytes,
    if (deltaWireBytes != null) 'delta_wire_bytes': deltaWireBytes,
    'included': included,
  };
}

/// What-if delta comparison entry.
final class WhatIfDelta {
  final String description;
  final int deltaWireBytes;
  final String extraInfo;

  const WhatIfDelta({
    required this.description,
    required this.deltaWireBytes,
    required this.extraInfo,
  });

  Map<String, dynamic> toJson() => {
    'description': description,
    'delta_wire_bytes': deltaWireBytes,
    'extra_info': extraInfo,
  };
}

/// Comprehensive Mode 2 Client Upgrade / Downgrade Cost Estimate Report.
final class ClientCostEstimateReport {
  final String targetRelease;
  final String targetEngineSha;
  final String? fromRelease;
  final String? fromEngineSha;
  final String transitionType; // UPGRADE, DOWNGRADE, REINSTALL, COLD_INSTALL
  final String activeFilterDescription;
  final int activeTargetFiles;
  final int activeTargetLogicalBytes;
  final bool hasCdcConfigMismatch;
  final String? cdcMismatchWarning;
  final LocalReuseSummary localReuse;
  final NetworkDownloadBreakdown networkDownload;
  final List<ComponentSliceEstimate> componentMatrix;
  final List<WhatIfDelta> whatIfDeltas;

  const ClientCostEstimateReport({
    required this.targetRelease,
    required this.targetEngineSha,
    this.fromRelease,
    this.fromEngineSha,
    required this.transitionType,
    required this.activeFilterDescription,
    required this.activeTargetFiles,
    required this.activeTargetLogicalBytes,
    required this.hasCdcConfigMismatch,
    this.cdcMismatchWarning,
    required this.localReuse,
    required this.networkDownload,
    required this.componentMatrix,
    required this.whatIfDeltas,
  });

  Map<String, dynamic> toJson() => {
    'target_release': targetRelease,
    'target_engine_sha': targetEngineSha,
    if (fromRelease != null) 'from_release': fromRelease,
    if (fromEngineSha != null) 'from_engine_sha': fromEngineSha,
    'transition_type': transitionType,
    'active_filter_description': activeFilterDescription,
    'active_target_files': activeTargetFiles,
    'active_target_logical_bytes': activeTargetLogicalBytes,
    'has_cdc_config_mismatch': hasCdcConfigMismatch,
    if (cdcMismatchWarning != null) 'cdc_mismatch_warning': cdcMismatchWarning,
    'local_reuse': localReuse.toJson(),
    'network_download': networkDownload.toJson(),
    'component_matrix': [for (final c in componentMatrix) c.toJson()],
    'what_if_deltas': [for (final d in whatIfDeltas) d.toJson()],
  };
}

// =============================================================================
// Helper Internal Classes for Decomposition
// =============================================================================

final class _RoutingArtifactGroups {
  final List<ManifestArtifact> skeletons = [];
  final List<ManifestArtifact> refsChunks = [];
  final List<ManifestArtifact> refsInline = [];
  final List<ManifestArtifact> archives = [];
  final List<ManifestArtifact> archiveMembers = [];
  final List<ManifestArtifact> cdc = [];
  final List<ManifestArtifact> raw = [];
  final List<ManifestArtifact> debug = [];

  void classify(ManifestArtifact art, FastCdcConfig cdcConfig) {
    if (isArchivePath(art.path)) {
      archiveMembers.add(art);
      return;
    }
    if (art.isDebugSymbol) {
      debug.add(art);
      return;
    }
    if (art.route == RoutingType.archive) {
      archives.add(art);
      return;
    }
    if (art.normalization != null || art.route == RoutingType.normalizedCdc) {
      _classifyNormalized(art);
      return;
    }
    if (art.chunks != null &&
        art.chunks!.isNotEmpty &&
        art.finalSize > cdcConfig.minSize) {
      cdc.add(art);
      return;
    }
    raw.add(art);
  }

  void _classifyNormalized(ManifestArtifact art) {
    skeletons.add(art);
    final norm = art.normalization;
    if (norm == null) return;
    if (norm.refsChunks != null && norm.refsChunks!.isNotEmpty) {
      refsChunks.add(art);
    } else if (norm.refsPackLength > 0) {
      refsInline.add(art);
    }
  }
}

final class _MissingWorkloadTracker {
  final Set<String> seenHashes = {};
  final List<({int offset, int length})> missingSpans = [];

  int deltaCount = 0;
  int deltaUncompressed = 0;
  int deltaWire = 0;

  int pointerCount = 0;
  int pointerUncompressed = 0;
  int pointerWire = 0;

  int debugCount = 0;
  int debugUncompressed = 0;
  int debugWire = 0;

  int get totalMissingWire => deltaWire + pointerWire + debugWire;

  void processArtifact(ManifestArtifact art, Set<String> fromChunkHashes) {
    if (art.isDebugSymbol) {
      _processDebugArtifact(art, fromChunkHashes);
      return;
    }
    _processBlob(art, fromChunkHashes);
    _processChunks(art, fromChunkHashes);
    _processNormalization(art, fromChunkHashes);
  }

  void _processBlob(ManifestArtifact art, Set<String> fromChunkHashes) {
    final blob = art.blob;
    if (blob == null || blob.blobPackLength <= 0) return;
    final blobKey = 'blob:${blob.blobPackOffset}:${blob.blobPackLength}';
    final hashKey = art.finalHash.isNotEmpty ? art.finalHash : blobKey;
    if (!fromChunkHashes.contains(hashKey) && seenHashes.add(blobKey)) {
      deltaCount++;
      deltaUncompressed += art.finalSize;
      deltaWire += blob.blobPackLength;
      missingSpans.add((
        offset: blob.blobPackOffset,
        length: blob.blobPackLength,
      ));
    }
  }

  void _addMissingChunk({
    required String hash,
    required int size,
    required int packOffset,
    required int packLength,
    required bool isDebug,
  }) {
    if (seenHashes.add(hash)) {
      if (isDebug) {
        debugCount++;
        debugUncompressed += size;
        debugWire += packLength;
      } else {
        deltaCount++;
        deltaUncompressed += size;
        deltaWire += packLength;
      }
      if (packLength > 0) {
        missingSpans.add((offset: packOffset, length: packLength));
      }
    }
  }

  void _addMissingRefs({
    required String refKey,
    required int uncompressed,
    required int packOffset,
    required int packLength,
    required bool isDebug,
  }) {
    if (seenHashes.add(refKey)) {
      if (isDebug) {
        debugCount++;
        debugUncompressed += uncompressed;
        debugWire += packLength;
      } else {
        pointerCount++;
        pointerUncompressed += uncompressed;
        pointerWire += packLength;
      }
      if (packLength > 0) {
        missingSpans.add((offset: packOffset, length: packLength));
      }
    }
  }

  void _processDebugArtifact(
    ManifestArtifact art,
    Set<String> fromChunkHashes,
  ) {
    final blob = art.blob;
    if (blob != null && blob.blobPackLength > 0) {
      final blobKey = 'blob:${blob.blobPackOffset}:${blob.blobPackLength}';
      final hashKey = art.finalHash.isNotEmpty ? art.finalHash : blobKey;
      if (!fromChunkHashes.contains(hashKey) && seenHashes.add(blobKey)) {
        debugCount++;
        debugUncompressed += art.finalSize;
        debugWire += blob.blobPackLength;
        missingSpans.add((
          offset: blob.blobPackOffset,
          length: blob.blobPackLength,
        ));
      }
      return;
    }
    _processChunkList(art.chunks, fromChunkHashes, isDebug: true);
    _processNormRefs(art.normalization, fromChunkHashes, isDebug: true);
  }

  void _processChunkList(
    List<ManifestChunk>? chunks,
    Set<String> fromChunkHashes, {
    required bool isDebug,
  }) {
    if (chunks == null) return;
    for (final c in chunks) {
      if (!fromChunkHashes.contains(c.hash)) {
        _addMissingChunk(
          hash: c.hash,
          size: c.size,
          packOffset: c.packOffset,
          packLength: c.packLength,
          isDebug: isDebug,
        );
      }
    }
  }

  void _processNormRefs(
    NormalizationMetadata? norm,
    Set<String> fromChunkHashes, {
    required bool isDebug,
  }) {
    if (norm == null) return;
    if (norm.refsChunks != null && norm.refsChunks!.isNotEmpty) {
      for (final c in norm.refsChunks!) {
        if (!fromChunkHashes.contains(c.hash)) {
          _addMissingRefs(
            refKey: c.hash,
            uncompressed: c.size,
            packOffset: c.packOffset,
            packLength: c.packLength,
            isDebug: isDebug,
          );
        }
      }
      return;
    }
    if (norm.refsPackLength > 0) {
      final refKey = norm.refsHash.isNotEmpty
          ? norm.refsHash
          : 'refsb:${norm.refsPackOffset}:${norm.refsPackLength}';
      if (!fromChunkHashes.contains(refKey)) {
        _addMissingRefs(
          refKey: refKey,
          uncompressed: norm.refsSize,
          packOffset: norm.refsPackOffset,
          packLength: norm.refsPackLength,
          isDebug: isDebug,
        );
      }
    }
  }

  void _processChunks(ManifestArtifact art, Set<String> fromChunkHashes) {
    _processChunkList(art.chunks, fromChunkHashes, isDebug: false);
  }

  void _processNormalization(
    ManifestArtifact art,
    Set<String> fromChunkHashes,
  ) {
    _processNormRefs(art.normalization, fromChunkHashes, isDebug: false);
  }
}

// =============================================================================
// Inspector Engine Core
// =============================================================================

/// Deep-module inspector implementing Developer Diagnostics and Client Cost Estimation.
final class ArtifactInspector {
  /// Computes Developer Diagnostics (Mode 1) on either a standalone manifest or packfile.
  static ArtifactDiagnosticReport inspectDiagnostic(
    File targetFile, {
    File? companionManifestFile,
  }) {
    if (!targetFile.existsSync()) {
      throw FileSystemException('Target file not found', targetFile.path);
    }
    final fileBytes = targetFile.lengthSync();
    final lowerPath = targetFile.path.toLowerCase();
    final isPack = lowerPath.endsWith('.pack') || _isPackMagic(targetFile);

    if (isPack) {
      return _inspectPackfile(
        packFile: targetFile,
        companionManifestFile: companionManifestFile,
        fileBytes: fileBytes,
      );
    }
    return _inspectManifestFile(manifestFile: targetFile, fileBytes: fileBytes);
  }

  static bool _isPackMagic(File file) {
    if (file.lengthSync() < 4) return false;
    final raf = file.openSync(mode: FileMode.read);
    try {
      final header = raf.readSync(4);
      return header.length >= 4 &&
          header[0] == kPackMagic[0] &&
          header[1] == kPackMagic[1] &&
          header[2] == kPackMagic[2] &&
          header[3] == kPackMagic[3];
    } finally {
      raf.closeSync();
    }
  }

  static ArtifactDiagnosticReport _inspectManifestFile({
    required File manifestFile,
    required int fileBytes,
  }) {
    final rawBytes = manifestFile.readAsBytesSync();
    final isSharded = ShardedManifestCodec.isSkippablePmsiFrame(rawBytes);
    final ReleaseManifest manifest;
    final int rawBytesLength;
    final String encoding;

    if (isSharded) {
      final dir = ShardedManifestCodec.parseDirectory(rawBytes);
      manifest = ShardedManifestCodec.decode(rawBytes);
      encoding =
          'FPM2 Sharded Multi-Frame .fb.zst (${dir.shards.length} shards)';
      rawBytesLength = dir.totalUncompressedBytes;
    } else {
      final isZstd = _isZstdStream(rawBytes);
      final Uint8List uncompressedBytes = isZstd
          ? TriPathDispatcher.decompressZstd(rawBytes)
          : rawBytes;
      manifest = isZstd
          ? ManifestFlatBuffer.deserialize(uncompressedBytes)
          : ManifestConverter.load(manifestFile.path);
      encoding = isZstd
          ? 'FPM2 FlatBuffer + Zstd'
          : (lowerEndsWith(manifestFile.path, '.json')
                ? 'JSON'
                : 'FPM2 FlatBuffer');
      rawBytesLength = uncompressedBytes.length;
    }

    final infoBlock = manifest.infoBlock;
    final cdcConfig = FastCdcConfig.fromInfoBlock(infoBlock);
    final cdcProfileName =
        infoBlock[BuildInfoBlock.kBuildCdcProfile] ?? cdcConfig.profileName;
    final zstdLevel =
        int.tryParse(infoBlock[BuildInfoBlock.kZstdChunkLevel] ?? '') ?? 19;
    final compressionPreset =
        infoBlock[BuildInfoBlock.kBuildCompressionPreset] ??
        BuildInfoBlock.inferCompressionPreset(zstdLevel);

    final contiguity = computeContiguity(manifest: manifest);
    final payloadSpan = _computeManifestPayloadSpan(manifest);
    final routing = computeRoutingBreakdown(manifest, cdcConfig);
    final reproduction = synthesizeReproduction(
      version: manifest.releaseId,
      channel: infoBlock['build.channel'] ?? 'stable',
      projectProfile:
          infoBlock[BuildInfoBlock.kBuildProjectProfile] ?? 'flutter',
      cdcConfig: cdcConfig,
      cdcProfileName: cdcProfileName,
      compressionPreset: compressionPreset,
    );

    final sourcePackages = <String>[
      if (manifest.sourcePackages != null)
        for (final pkg in manifest.sourcePackages!)
          '${pkg.name} (${formatDecimalByteSize(pkg.wireBytes)})',
    ];

    return ArtifactDiagnosticReport(
      targetPath: manifestFile.path,
      targetKind: 'manifest',
      targetFileBytes: fileBytes,
      manifestWireBytes: fileBytes,
      manifestRawBytes: rawBytesLength,
      packFileBytes: null,
      packPayloadSpanBytes: payloadSpan,
      releaseVersion: manifest.releaseId,
      targetEngineSha: manifest.engineRevision ?? 'unknown',
      channel: infoBlock['build.channel'] ?? 'stable',
      gitRevision:
          infoBlock[BuildInfoBlock.kBuildGitRevision] ??
          manifest.engineRevision ??
          'unknown',
      createdAtUtc: infoBlock[BuildInfoBlock.kBuildCreatedAtUtc] ?? 'unknown',
      sourcePackagesCount: sourcePackages.length,
      sourcePackages: sourcePackages,
      chunking: _buildChunkingParams(infoBlock, cdcConfig, cdcProfileName),
      compression: CompressionContainerParameters(
        compressionPreset: compressionPreset,
        zstdChunkLevel: zstdLevel,
        zstdVersion: infoBlock[BuildInfoBlock.kZstdVersion] ?? '1.5.5',
        windowLog: infoBlock['zstd.window_log'] ?? 'default',
        hasZdict: (manifest.dictLength ?? 0) > 0,
        dictHash: manifest.dictHash,
        dictLength: manifest.dictLength ?? 0,
        dictOffset: manifest.dictOffset ?? 0,
        manifestEncoding: encoding,
        totalChunks: contiguity.totalChunks,
        contiguousChunks: contiguity.contiguousChunks,
        gapExceptions: contiguity.gapExceptions,
        contiguityRatio: contiguity.ratio,
      ),
      routing: routing,
      reproduction: reproduction,
    );
  }

  static ArtifactDiagnosticReport _inspectPackfile({
    required File packFile,
    File? companionManifestFile,
    required int fileBytes,
  }) {
    final header = PackfileReader.readHeaderFromFileSync(packFile);
    final companion = companionManifestFile ?? findCompanionManifest(packFile);
    ReleaseManifest? manifest;
    if (companion != null && companion.existsSync()) {
      if (companionManifestFile != null) {
        manifest = ManifestConverter.load(companion.path);
      } else {
        try {
          manifest = ManifestConverter.load(companion.path);
        } catch (_) {
          manifest = null;
        }
      }
    }

    final infoBlock = manifest?.infoBlock ?? header.infoBlock;
    final cdcConfig = FastCdcConfig.fromInfoBlock(infoBlock);
    final cdcProfileName =
        infoBlock[BuildInfoBlock.kBuildCdcProfile] ?? cdcConfig.profileName;
    final zstdLevel =
        int.tryParse(infoBlock[BuildInfoBlock.kZstdChunkLevel] ?? '') ?? 19;
    final compressionPreset =
        infoBlock[BuildInfoBlock.kBuildCompressionPreset] ??
        BuildInfoBlock.inferCompressionPreset(zstdLevel);

    final contiguity = computeContiguity(manifest: manifest, header: header);
    final payloadSpan = _computePackPayloadSpan(header);
    final routing = manifest != null
        ? computeRoutingBreakdown(manifest, cdcConfig)
        : _buildStandalonePackRouting(header);

    final releaseVer = manifest?.releaseId ?? _extractVersionFromPack(packFile);
    final gitRev =
        infoBlock[BuildInfoBlock.kBuildGitRevision] ??
        manifest?.engineRevision ??
        'unknown';
    final reproduction = synthesizeReproduction(
      version: releaseVer,
      channel: infoBlock['build.channel'] ?? 'stable',
      projectProfile:
          infoBlock[BuildInfoBlock.kBuildProjectProfile] ?? 'flutter',
      cdcConfig: cdcConfig,
      cdcProfileName: cdcProfileName,
      compressionPreset: compressionPreset,
    );

    final sourcePackages = <String>[
      for (final pkg in (manifest?.sourcePackages ?? header.sourcePackages))
        '${pkg.name} (${formatDecimalByteSize(pkg.wireBytes)})',
    ];

    final resolvedDict = _resolveDictOffsetAndLength(header, manifest);

    return ArtifactDiagnosticReport(
      targetPath: packFile.path,
      targetKind: 'packfile',
      targetFileBytes: fileBytes,
      manifestWireBytes: companion?.existsSync() == true
          ? companion!.lengthSync()
          : null,
      manifestRawBytes: null,
      packFileBytes: fileBytes,
      packPayloadSpanBytes: payloadSpan,
      releaseVersion: releaseVer,
      targetEngineSha: manifest?.engineRevision ?? 'unknown',
      channel: infoBlock['build.channel'] ?? 'stable',
      gitRevision: gitRev,
      createdAtUtc: infoBlock[BuildInfoBlock.kBuildCreatedAtUtc] ?? 'unknown',
      sourcePackagesCount: sourcePackages.length,
      sourcePackages: sourcePackages,
      chunking: _buildChunkingParams(infoBlock, cdcConfig, cdcProfileName),
      compression: CompressionContainerParameters(
        compressionPreset: compressionPreset,
        zstdChunkLevel: zstdLevel,
        zstdVersion: infoBlock[BuildInfoBlock.kZstdVersion] ?? '1.5.5',
        windowLog: infoBlock['zstd.window_log'] ?? 'default',
        hasZdict: header.hasZdict,
        dictHash: manifest?.dictHash,
        dictLength: resolvedDict.dictLen,
        dictOffset: resolvedDict.dictOff,
        manifestEncoding: 'FPAC v1 (FPMB + Zstd TOC)',
        totalChunks: contiguity.totalChunks,
        contiguousChunks: contiguity.contiguousChunks,
        gapExceptions: contiguity.gapExceptions,
        contiguityRatio: contiguity.ratio,
      ),
      routing: routing,
      reproduction: reproduction,
    );
  }

  static ({int dictLen, int dictOff}) _resolveDictOffsetAndLength(
    PackfileHeader header,
    ReleaseManifest? manifest,
  ) {
    if (manifest?.dictLength != null && manifest?.dictOffset != null) {
      return (dictLen: manifest!.dictLength!, dictOff: manifest.dictOffset!);
    }
    if (header.hasZdict && header.entries.isNotEmpty) {
      final dictEntry = header.entries.first;
      return (dictLen: dictEntry.length, dictOff: dictEntry.offset);
    }
    return (dictLen: 0, dictOff: 0);
  }

  static bool _isZstdStream(Uint8List bytes) {
    if (bytes.length < 4) return false;
    final isStandard =
        bytes[0] == 0x28 &&
        bytes[1] == 0xB5 &&
        bytes[2] == 0x2F &&
        bytes[3] == 0xFD;
    if (isStandard) return true;
    return ShardedManifestCodec.isSkippablePmsiFrame(bytes);
  }

  static bool lowerEndsWith(String path, String suffix) {
    return path.toLowerCase().endsWith(suffix.toLowerCase());
  }

  /// Searches for a companion manifest file adjacent to [packFile] or in standard directories.
  static File? findCompanionManifest(File packFile) {
    final parent = packFile.parent;
    final baseName = p.basenameWithoutExtension(packFile.path);
    final ver = baseName.replaceFirst(RegExp(r'^pack_'), '');
    final candidates = <String>[
      p.setExtension(packFile.path, '.manifest.fb.zst'),
      p.setExtension(packFile.path, '.fb.zst'),
      p.setExtension(packFile.path, '.manifest.fb'),
      p.setExtension(packFile.path, '.fb'),
      p.setExtension(packFile.path, '.manifest.json'),
      p.setExtension(packFile.path, '.json'),
      p.join(parent.path, 'manifest_$ver.fb.zst'),
      p.join(parent.path, 'manifest_$ver.fb'),
      p.join(parent.path, 'manifest_$ver.json'),
      p.join(parent.path, 'manifest_$baseName.fb.zst'),
      p.join(parent.path, 'manifest_$baseName.fb'),
      p.join(parent.path, 'manifest_$baseName.json'),
      p.join(parent.path, '..', 'manifests', 'manifest_$ver.fb.zst'),
      p.join(parent.path, '..', 'manifests', 'manifest_$ver.fb'),
      p.join(parent.path, '..', 'manifests', 'manifest_$ver.json'),
    ];
    for (final c in candidates) {
      final f = File(c);
      if (f.existsSync()) return f;
    }
    return null;
  }

  static String _extractVersionFromPack(File packFile) {
    final baseName = p.basenameWithoutExtension(packFile.path);
    final stripped = baseName.replaceFirst(RegExp(r'^pack_'), '');
    return stripped.isNotEmpty ? stripped : 'unknown';
  }

  static ChunkingNormParameters _buildChunkingParams(
    Map<String, String> info,
    FastCdcConfig cdc,
    String profileName,
  ) {
    final disasm = info['zucchini.format_version'] ?? 'zucchini-lite-v1';
    final wasm = info['wasm.version'] ?? 'zucchini-wasm-v2';
    final archive = info['zip.canonical_spec'] != null
        ? 'Zip-Unroll (stored Level-0 inner CDC)'
        : 'standard';
    final refsThreshold =
        int.tryParse(info[BuildInfoBlock.kZucchiniRefsCdcThreshold] ?? '') ??
        262144;

    return ChunkingNormParameters(
      profileName: profileName,
      minSize: cdc.minSize,
      avgSize: cdc.avgSize,
      maxSize: cdc.maxSize,
      maskS: cdc.maskS,
      maskL: cdc.maskL,
      shift: cdc.shift,
      gearSeed: cdc.gearSeed,
      pdbPageSize: cdc.pdbPageSize,
      disassembler: disasm,
      wasmNormalizer: wasm,
      archivePolicy: archive,
      inlineRefsThreshold: refsThreshold,
    );
  }

  static int _computeManifestPayloadSpan(ReleaseManifest manifest) {
    var maxSpan = _dictSpan(manifest);
    for (final art in manifest.artifacts) {
      final s = _maxArtifactSpan(art);
      if (s > maxSpan) maxSpan = s;
    }
    return maxSpan;
  }

  static int _dictSpan(ReleaseManifest manifest) {
    if (manifest.dictOffset != null && manifest.dictLength != null) {
      return manifest.dictOffset! + manifest.dictLength!;
    }
    return 0;
  }

  static int _maxArtifactSpan(ManifestArtifact art) {
    final chunkSpan = _maxChunkListSpan(art.chunks);
    final normSpan = _maxNormSpan(art.normalization);
    final blobSpan = _maxBlobSpan(art.blob);
    var span = chunkSpan > normSpan ? chunkSpan : normSpan;
    if (blobSpan > span) span = blobSpan;
    return span;
  }

  static int _maxChunkListSpan(List<ManifestChunk>? chunks) {
    if (chunks == null) return 0;
    var maxSpan = 0;
    for (final c in chunks) {
      final end = c.packOffset + c.packLength;
      if (end > maxSpan) maxSpan = end;
    }
    return maxSpan;
  }

  static int _maxNormSpan(NormalizationMetadata? norm) {
    if (norm == null) return 0;
    final refsSpan = _maxChunkListSpan(norm.refsChunks);
    final inlineSpan = norm.refsPackOffset + norm.refsPackLength;
    return refsSpan > inlineSpan ? refsSpan : inlineSpan;
  }

  static int _maxBlobSpan(BlobMetadata? blob) {
    if (blob == null) return 0;
    return blob.blobPackOffset + blob.blobPackLength;
  }

  static int _computePackPayloadSpan(PackfileHeader header) {
    var maxSpan = 0;
    for (final e in header.entries) {
      final end = e.offset + e.length;
      if (end > maxSpan) maxSpan = end;
    }
    return maxSpan;
  }

  /// Calculates pack contiguity ratio on chunk pool.
  static ({
    int totalChunks,
    int contiguousChunks,
    int gapExceptions,
    double ratio,
  })
  computeContiguity({ReleaseManifest? manifest, PackfileHeader? header}) {
    final spans = manifest != null
        ? _extractManifestSpans(manifest)
        : (header != null
              ? _extractHeaderSpans(header)
              : const <({int offset, int length})>[]);

    if (spans.isEmpty) {
      return (
        totalChunks: 0,
        contiguousChunks: 0,
        gapExceptions: 0,
        ratio: 1.0,
      );
    }

    final sorted = [...spans]..sort((a, b) => a.offset.compareTo(b.offset));
    final gaps = _countContiguityGaps(sorted);
    final total = sorted.length;
    final contiguous = total - gaps;
    return (
      totalChunks: total,
      contiguousChunks: contiguous,
      gapExceptions: gaps,
      ratio: total == 0 ? 1.0 : contiguous / total,
    );
  }

  static List<({int offset, int length})> _extractManifestSpans(
    ReleaseManifest manifest,
  ) {
    final spans = <({int offset, int length})>[];
    final seen = <String>{};
    for (final art in manifest.artifacts) {
      _addChunksToSpans(art.chunks, seen, spans);
      _addNormalizationSpans(art.normalization, seen, spans);
      _addBlobSpans(art.blob, seen, spans);
    }
    return spans;
  }

  static void _addNormalizationSpans(
    NormalizationMetadata? norm,
    Set<String> seen,
    List<({int offset, int length})> spans,
  ) {
    if (norm == null) return;
    if (norm.refsChunks != null && norm.refsChunks!.isNotEmpty) {
      _addChunksToSpans(norm.refsChunks, seen, spans);
    } else if (norm.refsPackLength > 0) {
      final spanKey = 'span:${norm.refsPackOffset}:${norm.refsPackLength}';
      if (seen.add(spanKey)) {
        spans.add((offset: norm.refsPackOffset, length: norm.refsPackLength));
      }
    }
  }

  static void _addBlobSpans(
    BlobMetadata? blob,
    Set<String> seen,
    List<({int offset, int length})> spans,
  ) {
    if (blob != null && blob.blobPackLength > 0) {
      final spanKey = 'span:${blob.blobPackOffset}:${blob.blobPackLength}';
      if (seen.add(spanKey)) {
        spans.add((offset: blob.blobPackOffset, length: blob.blobPackLength));
      }
    }
  }

  static void _addChunksToSpans(
    List<ManifestChunk>? chunks,
    Set<String> seen,
    List<({int offset, int length})> spans,
  ) {
    if (chunks == null) return;
    for (final c in chunks) {
      if (c.packLength > 0 && seen.add(c.hash)) {
        spans.add((offset: c.packOffset, length: c.packLength));
      }
    }
  }

  static List<({int offset, int length})> _extractHeaderSpans(
    PackfileHeader header,
  ) {
    final spans = <({int offset, int length})>[];
    final startIndex = header.hasZdict ? 1 : 0;
    for (var i = startIndex; i < header.entries.length; i++) {
      final e = header.entries[i];
      spans.add((offset: e.offset, length: e.length));
    }
    return spans;
  }

  static int _countContiguityGaps(List<({int offset, int length})> sorted) {
    var gaps = 0;
    for (var i = 1; i < sorted.length; i++) {
      final prev = sorted[i - 1];
      final curr = sorted[i];
      if (curr.offset != prev.offset + prev.length) {
        gaps++;
      }
    }
    return gaps;
  }

  /// Calculates Section 3 Stream and Routing Breakdown table.
  static StreamRoutingBreakdown computeRoutingBreakdown(
    ReleaseManifest manifest,
    FastCdcConfig cdcConfig,
  ) {
    final groups = _RoutingArtifactGroups();
    var totalFiles = 0;
    var globalLogicalBytes = 0;

    for (final art in manifest.artifacts) {
      if (!isArchivePath(art.path)) {
        totalFiles++;
        globalLogicalBytes += art.finalSize;
      }
      groups.classify(art, cdcConfig);
    }

    final seen = <String>{};

    final rawNormRow = _buildNormalizedRow(
      skeletons: groups.skeletons,
      refsChunksArts: groups.refsChunks,
      refsInlineArts: groups.refsInline,
      seen: seen,
    );
    final rawArchiveRow = _buildArchiveRow(
      topArchives: groups.archives,
      members: groups.archiveMembers,
      seen: seen,
    );
    final rawCdcRow = _buildStandardRouteRow(
      name: 'cdc (raw/dill/icu)',
      artifacts: groups.cdc,
      seen: seen,
    );
    final rawRawRow = _buildStandardRouteRow(
      name: 'raw (<= min_size)',
      artifacts: groups.raw,
      seen: seen,
    );
    final rawDebugRow = _buildStandardRouteRow(
      name: 'debug_symbol (.pdb)',
      artifacts: groups.debug,
      seen: seen,
    );

    final rawRows = [
      rawNormRow,
      rawArchiveRow,
      rawCdcRow,
      rawRawRow,
      rawDebugRow,
    ];

    var totalPackWire = 0;
    var totalUniqueChunks = 0;
    for (final r in rawRows) {
      totalPackWire += r.packWireBytes;
      totalUniqueChunks += r.uniqueChunks;
    }

    final overallRatio = totalPackWire > 0
        ? globalLogicalBytes / totalPackWire
        : 1.0;

    final rows = [for (final r in rawRows) _withSharePercent(r, totalPackWire)];

    return StreamRoutingBreakdown(
      totalFiles: totalFiles,
      totalLogicalSize: globalLogicalBytes,
      totalUniqueChunks: totalUniqueChunks,
      totalPackWireBytes: totalPackWire,
      overallCompressionRatio: overallRatio,
      rows: rows,
    );
  }

  static ({int logical, int wire, int uniqueChunks}) _accumulateArtifactPayload(
    Iterable<ManifestArtifact> artifacts,
    Set<String> seen,
  ) {
    var logical = 0;
    var wire = 0;
    var chunksCount = 0;

    for (final a in artifacts) {
      logical += a.finalSize;
      final payload = _accumulateSingleArtifactPayload(a, seen);
      wire += payload.wire;
      chunksCount += payload.chunksCount;
    }
    return (logical: logical, wire: wire, uniqueChunks: chunksCount);
  }

  static ({int wire, int chunksCount}) _accumulateSingleArtifactPayload(
    ManifestArtifact a,
    Set<String> seen,
  ) {
    var wire = 0;
    var count = 0;
    final chunks = _accumulateChunksWire(a.chunks, seen);
    wire += chunks.wire;
    count += chunks.count;
    final norm = _accumulateNormWire(a.normalization, seen);
    wire += norm.wire;
    count += norm.count;
    final blob = _accumulateBlobWire(a.blob, seen);
    wire += blob.wire;
    count += blob.count;
    return (wire: wire, chunksCount: count);
  }

  static ({int wire, int count}) _accumulateChunksWire(
    List<ManifestChunk>? chunks,
    Set<String> seen,
  ) {
    if (chunks == null) return (wire: 0, count: 0);
    var wire = 0;
    var count = 0;
    for (final c in chunks) {
      if (c.packLength > 0 && seen.add(c.hash)) {
        wire += c.packLength;
        count++;
      }
    }
    return (wire: wire, count: count);
  }

  static ({int wire, int count}) _accumulateNormWire(
    NormalizationMetadata? norm,
    Set<String> seen,
  ) {
    if (norm == null) return (wire: 0, count: 0);
    if (norm.refsChunks != null && norm.refsChunks!.isNotEmpty) {
      return _accumulateChunksWire(norm.refsChunks, seen);
    }
    if (norm.refsPackLength > 0) {
      final key = norm.refsHash.isNotEmpty
          ? norm.refsHash
          : 'refsb:${norm.refsPackOffset}:${norm.refsPackLength}';
      if (seen.add(key)) {
        return (wire: norm.refsPackLength, count: 1);
      }
    }
    return (wire: 0, count: 0);
  }

  static ({int wire, int count}) _accumulateBlobWire(
    BlobMetadata? blob,
    Set<String> seen,
  ) {
    if (blob == null || blob.blobPackLength <= 0) {
      return (wire: 0, count: 0);
    }
    final key = 'blob:${blob.blobPackOffset}:${blob.blobPackLength}';
    if (seen.add(key)) {
      return (wire: blob.blobPackLength, count: 1);
    }
    return (wire: 0, count: 0);
  }

  static StreamRoutingRow _buildStandardRouteRow({
    required String name,
    required List<ManifestArtifact> artifacts,
    required Set<String> seen,
  }) {
    final payload = _accumulateArtifactPayload(artifacts, seen);
    final ratio = payload.wire > 0 ? payload.logical / payload.wire : 1.0;
    return StreamRoutingRow(
      name: name,
      files: artifacts.length,
      logicalSize: payload.logical,
      uniqueChunks: payload.uniqueChunks,
      packWireBytes: payload.wire,
      compressionRatio: ratio,
      sharePercent: 0.0,
    );
  }

  static StreamRoutingRow _buildArchiveRow({
    required List<ManifestArtifact> topArchives,
    required List<ManifestArtifact> members,
    required Set<String> seen,
  }) {
    final logical = _computeArchiveLogical(topArchives, members);
    final archiveStats = _accumulateArtifactPayload([
      ...topArchives,
      ...members,
    ], seen);
    final ratio = archiveStats.wire > 0 ? logical / archiveStats.wire : 1.0;

    return StreamRoutingRow(
      name: 'archive (.jar/.zip)',
      files: topArchives.length,
      logicalSize: logical,
      uniqueChunks: archiveStats.uniqueChunks,
      packWireBytes: archiveStats.wire,
      compressionRatio: ratio,
      sharePercent: 0.0,
    );
  }

  static int _computeArchiveLogical(
    List<ManifestArtifact> topArchives,
    List<ManifestArtifact> members,
  ) {
    var logical = 0;
    for (final a in topArchives) {
      logical += a.finalSize;
    }
    if (logical == 0) {
      for (final a in members) {
        logical += a.finalSize;
      }
    }
    return logical;
  }

  static StreamRoutingRow _buildNormalizedRow({
    required List<ManifestArtifact> skeletons,
    required List<ManifestArtifact> refsChunksArts,
    required List<ManifestArtifact> refsInlineArts,
    required Set<String> seen,
  }) {
    final skel = _computeSkeletonStats(skeletons, seen);
    final refsC = _computeRefsChunksStats(refsChunksArts, seen);
    final refsI = _computeRefsInlineStats(refsInlineArts, seen);

    final totalNormLog = skel.logical + refsC.logical + refsI.logical;
    final totalNormWire = skel.wire + refsC.wire + refsI.wire;
    final totalNormChunks =
        skel.uniqueChunks + refsC.uniqueChunks + refsI.uniqueChunks;
    final normRatio = totalNormWire > 0 ? totalNormLog / totalNormWire : 1.0;

    return StreamRoutingRow(
      name: 'normalized_cdc',
      files: skeletons.length,
      logicalSize: totalNormLog,
      uniqueChunks: totalNormChunks,
      packWireBytes: totalNormWire,
      compressionRatio: normRatio,
      sharePercent: 0.0,
      subRows: [
        _buildSubRoutingRow(
          'skeletons',
          skeletons.length,
          skel.logical,
          skel.wire,
          skel.uniqueChunks,
        ),
        _buildSubRoutingRow(
          'refs (>256K)',
          refsChunksArts.length,
          refsC.logical,
          refsC.wire,
          refsC.uniqueChunks,
        ),
        _buildSubRoutingRow(
          'refsb (<=256K)',
          refsInlineArts.length,
          refsI.logical,
          refsI.wire,
          refsI.uniqueChunks,
        ),
      ],
    );
  }

  static ({int logical, int wire, int uniqueChunks}) _computeSkeletonStats(
    List<ManifestArtifact> skeletons,
    Set<String> seen,
  ) {
    var logical = 0;
    var wire = 0;
    var chunksCount = 0;
    for (final a in skeletons) {
      logical += a.normalization?.skeletonSize ?? a.finalSize;
      if (a.chunks != null) {
        for (final c in a.chunks!) {
          if (c.packLength > 0 && seen.add(c.hash)) {
            wire += c.packLength;
            chunksCount++;
          }
        }
      }
    }
    return (logical: logical, wire: wire, uniqueChunks: chunksCount);
  }

  static ({int logical, int wire, int uniqueChunks}) _computeRefsChunksStats(
    List<ManifestArtifact> arts,
    Set<String> seen,
  ) {
    var logical = 0;
    var wire = 0;
    var chunksCount = 0;
    for (final a in arts) {
      logical += a.normalization?.refsSize ?? 0;
      final rc = a.normalization?.refsChunks;
      if (rc != null) {
        for (final c in rc) {
          if (c.packLength > 0 && seen.add(c.hash)) {
            wire += c.packLength;
            chunksCount++;
          }
        }
      }
    }
    return (logical: logical, wire: wire, uniqueChunks: chunksCount);
  }

  static ({int logical, int wire, int uniqueChunks}) _computeRefsInlineStats(
    List<ManifestArtifact> arts,
    Set<String> seen,
  ) {
    var logical = 0;
    var wire = 0;
    var chunksCount = 0;
    for (final a in arts) {
      final norm = a.normalization;
      if (norm != null && norm.refsPackLength > 0) {
        logical += norm.refsSize;
        final key = norm.refsHash.isNotEmpty
            ? norm.refsHash
            : 'refsb:${norm.refsPackOffset}:${norm.refsPackLength}';
        if (seen.add(key)) {
          wire += norm.refsPackLength;
          chunksCount++;
        }
      }
    }
    return (logical: logical, wire: wire, uniqueChunks: chunksCount);
  }

  static StreamRoutingRow _buildSubRoutingRow(
    String name,
    int files,
    int logical,
    int wire,
    int uniqueChunks,
  ) {
    final ratio = wire > 0 ? logical / wire : 1.0;
    return StreamRoutingRow(
      name: name,
      files: files,
      logicalSize: logical,
      uniqueChunks: uniqueChunks,
      packWireBytes: wire,
      compressionRatio: ratio,
      sharePercent: 0.0,
    );
  }

  static StreamRoutingRow _withSharePercent(
    StreamRoutingRow row,
    int totalPackWireBytes,
  ) {
    final share = totalPackWireBytes > 0
        ? (row.packWireBytes / totalPackWireBytes) * 100
        : 0.0;
    return StreamRoutingRow(
      name: row.name,
      files: row.files,
      logicalSize: row.logicalSize,
      uniqueChunks: row.uniqueChunks,
      packWireBytes: row.packWireBytes,
      compressionRatio: row.compressionRatio,
      sharePercent: share,
      subRows: [
        for (final sub in row.subRows)
          _withSharePercent(sub, totalPackWireBytes),
      ],
    );
  }

  static StreamRoutingBreakdown _buildStandalonePackRouting(
    PackfileHeader header,
  ) {
    final startIndex = header.hasZdict ? 1 : 0;
    final chunkCount = header.entries.length - startIndex;
    var totalWire = 0;
    for (var i = startIndex; i < header.entries.length; i++) {
      totalWire += header.entries[i].length;
    }
    final row = StreamRoutingRow(
      name: 'pack_entries',
      files: chunkCount,
      logicalSize: totalWire,
      uniqueChunks: chunkCount,
      packWireBytes: totalWire,
      compressionRatio: 1.0,
      sharePercent: 100.0,
    );
    return StreamRoutingBreakdown(
      totalFiles: chunkCount,
      totalLogicalSize: totalWire,
      totalUniqueChunks: chunkCount,
      totalPackWireBytes: totalWire,
      overallCompressionRatio: 1.0,
      rows: [row],
    );
  }

  /// Synthesizes exact CLI command lines to reproduce build.
  static SynthesizedReproduction synthesizeReproduction({
    required String version,
    required String channel,
    required String projectProfile,
    required FastCdcConfig cdcConfig,
    required String cdcProfileName,
    required String compressionPreset,
  }) {
    final packBuf = StringBuffer('pachunk_pack build \\\n')
      ..write('  --version $version \\\n')
      ..write('  --channel $channel \\\n')
      ..write('  --profile $projectProfile \\\n');

    if (cdcProfileName != 'custom') {
      packBuf.write('  --cdc-profile $cdcProfileName \\\n');
    } else {
      packBuf
        ..write('  --cdc-min ${cdcConfig.minSize} \\\n')
        ..write('  --cdc-avg ${cdcConfig.avgSize} \\\n')
        ..write('  --cdc-max ${cdcConfig.maxSize} \\\n')
        ..write(
          '  --cdc-mask-s ${FastCdcConfig.formatMaskHex(cdcConfig.maskS)} \\\n',
        )
        ..write(
          '  --cdc-mask-l ${FastCdcConfig.formatMaskHex(cdcConfig.maskL)} \\\n',
        )
        ..write('  --cdc-shift ${cdcConfig.shift} \\\n');
    }
    final canonicalPreset = switch (compressionPreset.toLowerCase()) {
      'fast' => 'fast',
      'ultra' => 'ultra',
      'balanced' || 'default' || _ => 'balanced',
    };
    packBuf.write('  --compression $canonicalPreset <sdk_dir>');
    if (cdcProfileName == 'custom' &&
        (cdcConfig.gearSeed != FastCDC.defaultGearSeed ||
            cdcConfig.pdbPageSize != FastCDC.msfPageSize4k)) {
      packBuf.write(
        '\n# Note: custom gear_seed=${FastCdcConfig.formatGearSeedHex(cdcConfig.gearSeed)} / pdb_page_size=${cdcConfig.pdbPageSize} requires BuildInfoBlock override',
      );
    }

    String? ingestCmd;
    if (projectProfile == 'flutter') {
      final ingestBuf =
          StringBuffer('dart run example/ingest_flutter_sdk.dart \\\n')
            ..write('  --version $version \\\n')
            ..write('  --channel $channel \\\n');
      if (cdcProfileName != 'custom') {
        ingestBuf.write('  --cdc-profile $cdcProfileName \\\n');
      } else {
        ingestBuf
          ..write('  --cdc-min ${cdcConfig.minSize} \\\n')
          ..write('  --cdc-avg ${cdcConfig.avgSize} \\\n')
          ..write('  --cdc-max ${cdcConfig.maxSize} \\\n')
          ..write(
            '  --cdc-mask-s ${FastCdcConfig.formatMaskHex(cdcConfig.maskS)} \\\n',
          )
          ..write(
            '  --cdc-mask-l ${FastCdcConfig.formatMaskHex(cdcConfig.maskL)} \\\n',
          )
          ..write('  --cdc-shift ${cdcConfig.shift} \\\n');
      }
      ingestBuf.write('  --compression $canonicalPreset');
      ingestCmd = ingestBuf.toString();
    }

    return SynthesizedReproduction(
      pachunkPackCommand: packBuf.toString(),
      ingestFlutterSdkCommand: ingestCmd,
    );
  }

  // ===========================================================================
  // Mode 2: Client Cost Estimator Implementation
  // ===========================================================================

  /// Estimates the client upgrade/downgrade or cold-install download and disk workload.
  static ClientCostEstimateReport estimateClientCost({
    required ReleaseManifest targetManifest,
    ReleaseManifest? fromManifest,
    ComponentFilter? filter,
    ProjectProfile? profile,
    int manifestWireBytes = 0,
    int manifestShardCount = 0,
    int coalesceGapThreshold = PackDownloader.kDefaultCoalesceGapThreshold,
  }) {
    final effectiveProfile =
        profile ?? ProjectProfile.detectForManifest(targetManifest);
    final effectiveFilter =
        filter ??
        ComponentFilter.all().copyWith(
          hostOs: ComponentFilter.detectHostOs(),
          hostArch: ComponentFilter.detectHostArch(),
          includeDebugSymbols: false,
          includeWindowsPdbs: false,
          includeMacosDsym: false,
          includeIosDsym: true,
        );

    final int effectiveManifestWireBytes;
    final int effectiveManifestShardCount;
    if (manifestWireBytes > 0 && manifestShardCount > 0) {
      effectiveManifestWireBytes = manifestWireBytes;
      effectiveManifestShardCount = manifestShardCount;
    } else if (manifestWireBytes > 0) {
      effectiveManifestWireBytes = manifestWireBytes;
      effectiveManifestShardCount = 1;
    } else {
      effectiveManifestWireBytes = 0;
      effectiveManifestShardCount = 0;
    }

    final filteredTarget = effectiveProfile.clientHooks
        .normalizeManifestForFilter(targetManifest, effectiveFilter);
    final ReleaseManifest? filteredFrom;
    if (fromManifest == null) {
      filteredFrom = null;
    } else if (effectiveFilter.hostOs != 'any' ||
        effectiveFilter.hostArch != 'any') {
      final hostFilter = ComponentFilter.all(cacheOnly: false).copyWith(
        hostOs: effectiveFilter.hostOs,
        hostArch: effectiveFilter.hostArch,
      );
      filteredFrom = effectiveProfile.clientHooks.normalizeManifestForFilter(
        fromManifest,
        hostFilter,
      );
    } else {
      filteredFrom = fromManifest;
    }

    final targetFastCdc = FastCdcConfig.fromInfoBlock(targetManifest.infoBlock);
    final fromFastCdc = fromManifest != null
        ? FastCdcConfig.fromInfoBlock(fromManifest.infoBlock)
        : null;

    final hasCdcMismatch = fromFastCdc != null && fromFastCdc != targetFastCdc;
    final cdcWarning = hasCdcMismatch
        ? '⚠️ Local SDK was chunked with ${fromFastCdc.profileName} while target release uses ${targetFastCdc.profileName}. Chunk-hash intersection requires re-chunking local files with the target config.'
        : null;

    final transitionType = _detectTransitionType(
      fromManifest: fromManifest,
      targetManifest: targetManifest,
    );

    var activeTargetFiles = 0;
    var activeLogicalBytes = 0;
    for (final a in filteredTarget.artifacts) {
      if (!isArchivePath(a.path)) {
        activeTargetFiles++;
        activeLogicalBytes += a.finalSize;
      }
    }

    final localReuse = _computeLocalReuse(
      filteredTarget: filteredTarget,
      filteredFrom: filteredFrom,
      activeTargetFiles: activeTargetFiles,
      activeLogicalBytes: activeLogicalBytes,
    );

    final downloadBreakdown = _computeDownloadBreakdown(
      filteredTarget: filteredTarget,
      filteredFrom: filteredFrom,
      manifestWireBytes: effectiveManifestWireBytes,
      manifestShardCount: effectiveManifestShardCount,
      coalesceGapThreshold: coalesceGapThreshold,
      activeLogicalBytes: activeLogicalBytes,
    );

    final allManifestComponents = <String>{
      ...ComponentFilter.all().components,
      for (final a in targetManifest.artifacts)
        if (a.component.isNotEmpty) a.component,
    };
    final matrixFilter = effectiveFilter.copyWith(
      components: allManifestComponents,
    );
    final hostScopedTarget = effectiveProfile.clientHooks
        .normalizeManifestForFilter(targetManifest, matrixFilter);

    final componentMatrix = _computeComponentMatrix(
      hostScopedTarget: hostScopedTarget,
      filteredFrom: filteredFrom,
      filter: effectiveFilter,
    );

    final whatIfDeltas = _computeWhatIfDeltas(
      targetManifest: targetManifest,
      filteredTarget: filteredTarget,
      filteredFrom: filteredFrom,
      filter: effectiveFilter,
      profile: effectiveProfile,
      downloadBreakdown: downloadBreakdown,
    );

    final activeFilterDesc = _describeActiveFilter(filter);

    return ClientCostEstimateReport(
      targetRelease: targetManifest.releaseId,
      targetEngineSha: targetManifest.engineRevision ?? 'unknown',
      fromRelease: fromManifest?.releaseId,
      fromEngineSha: fromManifest?.engineRevision,
      transitionType: transitionType,
      activeFilterDescription: activeFilterDesc,
      activeTargetFiles: activeTargetFiles,
      activeTargetLogicalBytes: activeLogicalBytes,
      hasCdcConfigMismatch: hasCdcMismatch,
      cdcMismatchWarning: cdcWarning,
      localReuse: localReuse,
      networkDownload: downloadBreakdown,
      componentMatrix: componentMatrix,
      whatIfDeltas: whatIfDeltas,
    );
  }

  static String _detectTransitionType({
    ReleaseManifest? fromManifest,
    required ReleaseManifest targetManifest,
  }) {
    if (fromManifest == null) return 'COLD_INSTALL';
    if (fromManifest.releaseId == targetManifest.releaseId) return 'REINSTALL';
    if (_compareReleaseVersions(
          fromManifest.releaseId,
          targetManifest.releaseId,
        ) >
        0) {
      return 'DOWNGRADE';
    }
    return 'UPGRADE';
  }

  static int _compareReleaseVersions(String v1, String v2) {
    final p1 = _parseVersionParts(v1);
    final p2 = _parseVersionParts(v2);
    final maxLen = p1.length > p2.length ? p1.length : p2.length;
    for (var i = 0; i < maxLen; i++) {
      final part1 = i < p1.length ? p1[i] : 0;
      final part2 = i < p2.length ? p2[i] : 0;
      if (part1 != part2) return part1.compareTo(part2);
    }
    return v1.compareTo(v2);
  }

  static List<int> _parseVersionParts(String version) {
    final clean = version.split('-').first;
    final parts = clean.split('.');
    return [for (final p in parts) int.tryParse(p) ?? 0];
  }

  static String _describeActiveFilter(ComponentFilter? filter) {
    if (filter == null) {
      return '--universal (all default platforms; PDB debug symbols: excluded)';
    }
    final comps = [for (final c in filter.components) '--$c'].join(' ');
    final pdbDesc = filter.includeWindowsPdbs
        ? 'PDB debug symbols: included'
        : 'PDB debug symbols: excluded';
    return '$comps ($pdbDesc)';
  }

  static LocalReuseSummary _computeLocalReuse({
    required ReleaseManifest filteredTarget,
    ReleaseManifest? filteredFrom,
    required int activeTargetFiles,
    required int activeLogicalBytes,
  }) {
    if (filteredFrom == null) {
      return LocalReuseSummary(
        preservedFiles: 0,
        preservedLogicalBytes: 0,
        modifiedOrNewFiles: activeTargetFiles,
        modifiedOrNewLogicalBytes: activeLogicalBytes,
        totalTargetChunks: _countTargetChunks(filteredTarget),
        reusedChunks: 0,
        reusedWireBytes: 0,
        reusedLogicalBytes: 0,
        chunkHitRate: 0.0,
      );
    }

    final fromFilesByPath = <String, ManifestArtifact>{
      for (final a in filteredFrom.artifacts) a.path: a,
    };
    final fromChunkHashes = _extractChunkHashes(filteredFrom);
    _populateUnchangedTargetHashes(
      target: filteredTarget,
      fromFilesByPath: fromFilesByPath,
      fromChunkHashes: fromChunkHashes,
    );

    final diff = _computePreservedAndModified(filteredTarget, fromFilesByPath);
    final chunkReuse = _computeTargetChunkReuse(
      filteredTarget,
      fromChunkHashes,
    );

    final totalChunks = chunkReuse.totalChunks;
    final hitRate = totalChunks > 0
        ? chunkReuse.reusedChunks / totalChunks
        : 0.0;

    return LocalReuseSummary(
      preservedFiles: diff.preservedCount,
      preservedLogicalBytes: diff.preservedBytes,
      modifiedOrNewFiles: diff.modifiedCount,
      modifiedOrNewLogicalBytes: diff.modifiedBytes,
      totalTargetChunks: totalChunks,
      reusedChunks: chunkReuse.reusedChunks,
      reusedWireBytes: chunkReuse.reusedWire,
      reusedLogicalBytes: chunkReuse.reusedLogical,
      chunkHitRate: hitRate,
    );
  }

  static bool _isArtifactOrOuterUnchanged(
    ManifestArtifact art,
    Map<String, ManifestArtifact> fromFilesByPath,
    Map<String, ManifestArtifact> targetFilesByPath,
  ) {
    final fromArt = fromFilesByPath[art.path];
    if (fromArt != null && fromArt.finalHash == art.finalHash) {
      return true;
    }
    if (isArchivePath(art.path)) {
      final outerPath = art.path.split(kPathSeparatorUnit).first;
      final outerFrom = fromFilesByPath[outerPath];
      final outerTarget = targetFilesByPath[outerPath];
      if (outerFrom != null &&
          outerTarget != null &&
          outerFrom.finalHash == outerTarget.finalHash) {
        return true;
      }
    }
    return false;
  }

  static void _populateUnchangedTargetHashes({
    required ReleaseManifest target,
    required Map<String, ManifestArtifact> fromFilesByPath,
    required Set<String> fromChunkHashes,
  }) {
    final targetFilesByPath = <String, ManifestArtifact>{
      for (final a in target.artifacts) a.path: a,
    };
    for (final art in target.artifacts) {
      if (_isArtifactOrOuterUnchanged(
        art,
        fromFilesByPath,
        targetFilesByPath,
      )) {
        _addArtifactHashes(art, fromChunkHashes);
      }
    }
  }

  static Set<String> _extractChunkHashes(ReleaseManifest manifest) {
    final hashes = <String>{};
    for (final a in manifest.artifacts) {
      _addArtifactHashes(a, hashes);
    }
    return hashes;
  }

  static void _addArtifactHashes(ManifestArtifact a, Set<String> hashes) {
    if (a.finalHash.isNotEmpty) hashes.add(a.finalHash);
    _addChunkHashes(a.chunks, hashes);
    _addNormHashes(a.normalization, hashes);
    _addBlobHashes(a.blob, hashes);
  }

  static void _addChunkHashes(List<ManifestChunk>? chunks, Set<String> hashes) {
    if (chunks == null) return;
    for (final c in chunks) {
      hashes.add(c.hash);
    }
  }

  static void _addNormHashes(NormalizationMetadata? norm, Set<String> hashes) {
    if (norm == null) return;
    _addChunkHashes(norm.refsChunks, hashes);
    if (norm.refsPackLength > 0 && norm.refsHash.isNotEmpty) {
      hashes.add(norm.refsHash);
    }
  }

  static void _addBlobHashes(BlobMetadata? blob, Set<String> hashes) {
    // a.finalHash already keys the blob by content SHA-256 in _addArtifactHashes.
  }

  static ({
    int preservedCount,
    int preservedBytes,
    int modifiedCount,
    int modifiedBytes,
  })
  _computePreservedAndModified(
    ReleaseManifest target,
    Map<String, ManifestArtifact> fromFilesByPath,
  ) {
    var preservedCount = 0;
    var preservedBytes = 0;
    var modifiedCount = 0;
    var modifiedBytes = 0;

    for (final art in target.artifacts) {
      if (isArchivePath(art.path)) continue;
      final fromArt = fromFilesByPath[art.path];
      if (fromArt != null && fromArt.finalHash == art.finalHash) {
        preservedCount++;
        preservedBytes += art.finalSize;
      } else {
        modifiedCount++;
        modifiedBytes += art.finalSize;
      }
    }
    return (
      preservedCount: preservedCount,
      preservedBytes: preservedBytes,
      modifiedCount: modifiedCount,
      modifiedBytes: modifiedBytes,
    );
  }

  static ({
    int totalChunks,
    int reusedChunks,
    int reusedWire,
    int reusedLogical,
  })
  _computeTargetChunkReuse(
    ReleaseManifest target,
    Set<String> fromChunkHashes,
  ) {
    final targetChunks = <String>{};
    var reusedChunks = 0;
    var reusedWire = 0;
    var reusedLogical = 0;

    for (final art in target.artifacts) {
      final r1 = _tallyChunksReuse(art.chunks, targetChunks, fromChunkHashes);
      final r2 = _tallyChunksReuse(
        art.normalization?.refsChunks,
        targetChunks,
        fromChunkHashes,
      );
      reusedChunks += r1.count + r2.count;
      reusedWire += r1.wire + r2.wire;
      reusedLogical += r1.logical + r2.logical;
    }
    return (
      totalChunks: targetChunks.length,
      reusedChunks: reusedChunks,
      reusedWire: reusedWire,
      reusedLogical: reusedLogical,
    );
  }

  static ({int count, int wire, int logical}) _tallyChunksReuse(
    List<ManifestChunk>? chunks,
    Set<String> targetChunks,
    Set<String> fromChunkHashes,
  ) {
    if (chunks == null) return (count: 0, wire: 0, logical: 0);
    var count = 0;
    var wire = 0;
    var logical = 0;
    for (final c in chunks) {
      if (targetChunks.add(c.hash) && fromChunkHashes.contains(c.hash)) {
        count++;
        wire += c.packLength;
        logical += c.size;
      }
    }
    return (count: count, wire: wire, logical: logical);
  }

  static int _countTargetChunks(ReleaseManifest manifest) {
    final seen = <String>{};
    for (final a in manifest.artifacts) {
      if (a.chunks != null) {
        for (final c in a.chunks!) {
          seen.add(c.hash);
        }
      }
      final rc = a.normalization?.refsChunks;
      if (rc != null) {
        for (final c in rc) {
          seen.add(c.hash);
        }
      }
    }
    return seen.length;
  }

  static NetworkDownloadBreakdown _computeDownloadBreakdown({
    required ReleaseManifest filteredTarget,
    ReleaseManifest? filteredFrom,
    required int manifestWireBytes,
    int manifestShardCount = 1,
    required int coalesceGapThreshold,
    required int activeLogicalBytes,
  }) {
    final fromFilesByPath = <String, ManifestArtifact>{
      if (filteredFrom != null)
        for (final a in filteredFrom.artifacts) a.path: a,
    };
    final fromChunkHashes = filteredFrom != null
        ? _extractChunkHashes(filteredFrom)
        : <String>{};
    if (filteredFrom != null) {
      _populateUnchangedTargetHashes(
        target: filteredTarget,
        fromFilesByPath: fromFilesByPath,
        fromChunkHashes: fromChunkHashes,
      );
    }

    final targetFilesByPath = <String, ManifestArtifact>{
      for (final a in filteredTarget.artifacts) a.path: a,
    };

    final tracker = _MissingWorkloadTracker();

    for (final art in filteredTarget.artifacts) {
      if (_isArtifactOrOuterUnchanged(
        art,
        fromFilesByPath,
        targetFilesByPath,
      )) {
        continue; // Unchanged file: 0 network transfer
      }
      tracker.processArtifact(art, fromChunkHashes);
    }

    final dict = _resolveDictDownload(filteredTarget, filteredFrom);
    final coalesced = simulateHttpRangeCoalescing(
      tracker.missingSpans,
      maxGap: coalesceGapThreshold,
    );

    return _buildDownloadBreakdownResult(
      tracker: tracker,
      dict: dict,
      coalesced: coalesced,
      manifestWireBytes: manifestWireBytes,
      manifestShardCount: manifestShardCount,
      logicalTotal: activeLogicalBytes,
    );
  }

  static ({bool hasMismatch, int wire, int uncompressed}) _resolveDictDownload(
    ReleaseManifest target,
    ReleaseManifest? from,
  ) {
    final hasMismatch =
        target.dictLength != null &&
        target.dictLength! > 0 &&
        target.dictHash != from?.dictHash;
    final wire = hasMismatch ? target.dictLength! : 0;
    final uncomp = hasMismatch ? (target.dictSize ?? target.dictLength!) : 0;
    return (hasMismatch: hasMismatch, wire: wire, uncompressed: uncomp);
  }

  static NetworkDownloadBreakdown _buildDownloadBreakdownResult({
    required _MissingWorkloadTracker tracker,
    required ({bool hasMismatch, int wire, int uncompressed}) dict,
    required ({int rangeCount, int bridgedGapBytes, int totalSpanBytes})
    coalesced,
    required int manifestWireBytes,
    int manifestShardCount = 1,
    required int logicalTotal,
  }) {
    final totalWire =
        tracker.deltaWire +
        tracker.pointerWire +
        tracker.debugWire +
        dict.wire +
        coalesced.bridgedGapBytes +
        manifestWireBytes;
    final totalUncomp =
        tracker.deltaUncompressed +
        tracker.pointerUncompressed +
        tracker.debugUncompressed +
        dict.uncompressed +
        manifestWireBytes;
    final totalItems =
        tracker.deltaCount +
        tracker.pointerCount +
        tracker.debugCount +
        (dict.hasMismatch ? 1 : 0);

    final items = <NetworkDownloadItem>[
      _buildDownloadItem(
        'Delta Chunks (norm/cdc)',
        tracker.deltaCount,
        'chunks',
        tracker.deltaUncompressed,
        tracker.deltaWire,
        totalWire,
      ),
      _buildDownloadItem(
        'Pointer Tables (refs)',
        tracker.pointerCount,
        'chunks',
        tracker.pointerUncompressed,
        tracker.pointerWire,
        totalWire,
      ),
      _buildDownloadItem(
        'Debug Symbols (.pdb)',
        tracker.debugCount,
        'blobs',
        tracker.debugUncompressed,
        tracker.debugWire,
        totalWire,
      ),
      _buildDownloadItem(
        'Shared Zstd Dict',
        dict.hasMismatch ? 1 : 0,
        'dict',
        dict.uncompressed,
        dict.wire,
        totalWire,
      ),
      _buildDownloadItem(
        'HTTP/2 Range Framing',
        coalesced.rangeCount,
        'ranges',
        0,
        coalesced.bridgedGapBytes,
        totalWire,
      ),
      if (manifestWireBytes > 0)
        _buildDownloadItem(
          'Manifest Shards',
          manifestShardCount,
          'shards',
          manifestWireBytes,
          manifestWireBytes,
          totalWire,
        ),
    ];

    final savings = logicalTotal > 0
        ? ((logicalTotal - totalWire) / logicalTotal) * 100
        : 0.0;

    return NetworkDownloadBreakdown(
      totalMissingChunks: totalItems,
      totalUncompressedBytes: totalUncomp,
      totalWireBytes: totalWire,
      httpRangeCount: coalesced.rangeCount,
      coalescedGapBytes: coalesced.bridgedGapBytes,
      savingsPercent: savings,
      items: items,
    );
  }

  static NetworkDownloadItem _buildDownloadItem(
    String category,
    int count,
    String unit,
    int uncompressed,
    int wire,
    int totalWire,
  ) {
    final share = totalWire > 0 ? (wire / totalWire) * 100 : 0.0;
    return NetworkDownloadItem(
      category: category,
      count: count,
      unit: unit,
      uncompressedBytes: uncompressed,
      wireBytes: wire,
      sharePercent: share,
    );
  }

  /// Simulates HTTP/2 Range Request coalescing with 64 B maximum gap bridge.
  static ({int rangeCount, int bridgedGapBytes, int totalSpanBytes})
  simulateHttpRangeCoalescing(
    List<({int offset, int length})> spans, {
    int maxGap = PackDownloader.kDefaultCoalesceGapThreshold,
  }) {
    if (spans.isEmpty) {
      return (rangeCount: 0, bridgedGapBytes: 0, totalSpanBytes: 0);
    }
    final sorted = [...spans]..sort((a, b) => a.offset.compareTo(b.offset));
    var ranges = 1;
    var bridgedGaps = 0;
    var currentEnd = sorted[0].offset + sorted[0].length;
    var rawSpanBytes = sorted[0].length;

    for (var i = 1; i < sorted.length; i++) {
      final next = sorted[i];
      rawSpanBytes += next.length;
      if (next.offset <= currentEnd) {
        if (next.offset + next.length > currentEnd) {
          currentEnd = next.offset + next.length;
        }
      } else {
        final gap = next.offset - currentEnd;
        if (gap <= maxGap) {
          bridgedGaps += gap;
          currentEnd = next.offset + next.length;
        } else {
          ranges++;
          currentEnd = next.offset + next.length;
        }
      }
    }
    return (
      rangeCount: ranges,
      bridgedGapBytes: bridgedGaps,
      totalSpanBytes: rawSpanBytes + bridgedGaps,
    );
  }

  static const List<String> _kStandardAndroidAbis = [
    'arm64',
    'arm',
    'x64',
    'x86',
  ];

  static bool _isComponentIncluded(String comp, Set<String> activeComps) =>
      comp == 'universal' || activeComps.contains(comp);

  static List<ComponentSliceEstimate> _computeComponentMatrix({
    required ReleaseManifest hostScopedTarget,
    ReleaseManifest? filteredFrom,
    required ComponentFilter filter,
  }) {
    final groups = _groupHostScopedComponents(hostScopedTarget);
    final activeComps = filter.components;
    final deltaByComp = filteredFrom != null
        ? _computeComponentDeltaWires(
            groups: groups,
            hostScopedTarget: hostScopedTarget,
            filteredFrom: filteredFrom,
            activeComps: activeComps,
          )
        : null;

    return [
      for (final entry in groups.entries)
        ComponentSliceEstimate(
          component: entry.key,
          files: entry.value.files,
          logicalBytes: entry.value.logical,
          wireBytes: entry.value.wire,
          deltaWireBytes: deltaByComp?[entry.key],
          included: _isComponentIncluded(entry.key, activeComps),
        ),
    ];
  }

  static Map<
    String,
    ({int files, int logical, int wire, List<ManifestArtifact> artifacts})
  >
  _groupHostScopedComponents(ReleaseManifest hostScopedTarget) {
    final map =
        <
          String,
          ({
            int files,
            int logical,
            int wire,
            Set<String> seen,
            List<ManifestArtifact> artifacts,
          })
        >{};
    for (final art in hostScopedTarget.artifacts) {
      final comp = art.component.isNotEmpty ? art.component : 'universal';
      final prev =
          map[comp] ??
          (
            files: 0,
            logical: 0,
            wire: 0,
            seen: <String>{},
            artifacts: <ManifestArtifact>[],
          );
      final payload = _accumulateSingleArtifactPayload(art, prev.seen);
      final isTopLevel = !isArchivePath(art.path);
      prev.artifacts.add(art);
      map[comp] = (
        files: prev.files + (isTopLevel ? 1 : 0),
        logical: prev.logical + (isTopLevel ? art.finalSize : 0),
        wire: prev.wire + payload.wire,
        seen: prev.seen,
        artifacts: prev.artifacts,
      );
    }
    return {
      for (final e in map.entries)
        e.key: (
          files: e.value.files,
          logical: e.value.logical,
          wire: e.value.wire,
          artifacts: e.value.artifacts,
        ),
    };
  }

  static Map<String, int> _computeComponentDeltaWires({
    required Map<
      String,
      ({int files, int logical, int wire, List<ManifestArtifact> artifacts})
    >
    groups,
    required ReleaseManifest hostScopedTarget,
    required ReleaseManifest filteredFrom,
    required Set<String> activeComps,
  }) {
    final fromFilesByPath = <String, ManifestArtifact>{
      for (final a in filteredFrom.artifacts) a.path: a,
    };
    final fromChunkHashes = _extractChunkHashes(filteredFrom);
    _populateUnchangedTargetHashes(
      target: hostScopedTarget,
      fromFilesByPath: fromFilesByPath,
      fromChunkHashes: fromChunkHashes,
    );
    final targetFilesByPath = <String, ManifestArtifact>{
      for (final a in hostScopedTarget.artifacts) a.path: a,
    };

    final result = <String, int>{};
    final includedTracker = _MissingWorkloadTracker();
    for (final entry in groups.entries) {
      if (!_isComponentIncluded(entry.key, activeComps)) continue;
      result[entry.key] = _accumulateChangedComponentDelta(
        artifacts: entry.value.artifacts,
        tracker: includedTracker,
        fromChunkHashes: fromChunkHashes,
        fromFilesByPath: fromFilesByPath,
        targetFilesByPath: targetFilesByPath,
      );
    }
    for (final entry in groups.entries) {
      if (_isComponentIncluded(entry.key, activeComps)) continue;
      final excludedTracker = _MissingWorkloadTracker()
        ..seenHashes.addAll(includedTracker.seenHashes);
      result[entry.key] = _accumulateChangedComponentDelta(
        artifacts: entry.value.artifacts,
        tracker: excludedTracker,
        fromChunkHashes: fromChunkHashes,
        fromFilesByPath: fromFilesByPath,
        targetFilesByPath: targetFilesByPath,
      );
    }
    return result;
  }

  static int _accumulateChangedComponentDelta({
    required List<ManifestArtifact> artifacts,
    required _MissingWorkloadTracker tracker,
    required Set<String> fromChunkHashes,
    required Map<String, ManifestArtifact> fromFilesByPath,
    required Map<String, ManifestArtifact> targetFilesByPath,
  }) {
    final before = tracker.totalMissingWire;
    for (final art in artifacts) {
      if (!_isArtifactOrOuterUnchanged(
        art,
        fromFilesByPath,
        targetFilesByPath,
      )) {
        tracker.processArtifact(art, fromChunkHashes);
      }
    }
    return tracker.totalMissingWire - before;
  }

  static List<WhatIfDelta> _computeWhatIfDeltas({
    required ReleaseManifest targetManifest,
    required ReleaseManifest filteredTarget,
    ReleaseManifest? filteredFrom,
    required ComponentFilter filter,
    required ProjectProfile profile,
    required NetworkDownloadBreakdown downloadBreakdown,
  }) {
    final deltas = <WhatIfDelta>[];
    final debugDelta = _computeDebugDelta(
      targetManifest: targetManifest,
      filteredTarget: filteredTarget,
      filteredFrom: filteredFrom,
      filter: filter,
      profile: profile,
    );
    if (debugDelta != null) deltas.add(debugDelta);

    final abiDelta = _computeAndroidAllAbisDelta(
      targetManifest: targetManifest,
      filteredTarget: filteredTarget,
      filteredFrom: filteredFrom,
      filter: filter,
      profile: profile,
    );
    if (abiDelta != null) deltas.add(abiDelta);

    final comparisonDelta = _computeUpstreamOrCacheDelta(
      targetManifest: targetManifest,
      filteredTarget: filteredTarget,
      filteredFrom: filteredFrom,
      profile: profile,
      downloadBreakdown: downloadBreakdown,
    );
    if (comparisonDelta != null) deltas.add(comparisonDelta);
    return deltas;
  }

  static WhatIfDelta? _computeDebugDelta({
    required ReleaseManifest targetManifest,
    required ReleaseManifest filteredTarget,
    ReleaseManifest? filteredFrom,
    required ComponentFilter filter,
    required ProjectProfile profile,
  }) {
    if (filter.includeDebugSymbols) return null;
    final withDebugFilter = filter.copyWith(
      includeDebugSymbols: true,
      includeWindowsPdbs: true,
      includeMacosDsym: true,
    );
    final withDebugTarget = profile.clientHooks.normalizeManifestForFilter(
      targetManifest,
      withDebugFilter,
    );
    return _buildMarginalArtifactDelta(
      expandedTarget: withDebugTarget,
      filteredTarget: filteredTarget,
      filteredFrom: filteredFrom,
      predicate: (art) => art.isDebugSymbol,
      describe: _describeDebugDelta,
    );
  }

  static WhatIfDelta _describeDebugDelta(
    List<ManifestArtifact> added,
    int wire,
  ) {
    final topPaths = [
      for (final a in added)
        if (!isArchivePath(a.path)) a.path,
    ];
    final allPdbs =
        topPaths.isNotEmpty &&
        topPaths.every((path) => lowerEndsWith(path, '.pdb'));
    final names = <String>{for (final path in topPaths) p.basename(path)};
    return WhatIfDelta(
      description: allPdbs
          ? 'Add --include-windows-pdbs (.pdb)'
          : 'Add --include-debug-symbols',
      deltaWireBytes: wire,
      extraInfo: names.join(', '),
    );
  }

  static WhatIfDelta? _computeAndroidAllAbisDelta({
    required ReleaseManifest targetManifest,
    required ReleaseManifest filteredTarget,
    ReleaseManifest? filteredFrom,
    required ComponentFilter filter,
    required ProjectProfile profile,
  }) {
    if (!filter.components.contains('android')) return null;
    final addedAbis = [
      for (final abi in _kStandardAndroidAbis)
        if (!filter.targetAbis.contains(abi)) abi,
    ];
    if (addedAbis.isEmpty) return null;

    final allAbisFilter = filter.copyWith(
      targetAbis: {..._kStandardAndroidAbis, 'any'},
    );
    final allAbisTarget = profile.clientHooks.normalizeManifestForFilter(
      targetManifest,
      allAbisFilter,
    );
    return _buildMarginalArtifactDelta(
      expandedTarget: allAbisTarget,
      filteredTarget: filteredTarget,
      filteredFrom: filteredFrom,
      predicate: (art) => art.component == 'android',
      describe: (_, wire) => WhatIfDelta(
        description: 'Add --android-all-abis',
        deltaWireBytes: wire,
        extraInfo: 'adds ${addedAbis.join(', ')}',
      ),
    );
  }

  static WhatIfDelta? _buildMarginalArtifactDelta({
    required ReleaseManifest expandedTarget,
    required ReleaseManifest filteredTarget,
    ReleaseManifest? filteredFrom,
    required bool Function(ManifestArtifact) predicate,
    required WhatIfDelta Function(List<ManifestArtifact> added, int wire)
    describe,
  }) {
    final existingPaths = <String>{
      for (final a in filteredTarget.artifacts) a.path,
    };
    final added = [
      for (final art in expandedTarget.artifacts)
        if (!existingPaths.contains(art.path) && predicate(art)) art,
    ];
    if (added.isEmpty) return null;

    final fromFilesByPath = <String, ManifestArtifact>{
      if (filteredFrom != null)
        for (final a in filteredFrom.artifacts) a.path: a,
    };
    final knownHashes = _extractChunkHashes(filteredTarget);
    if (filteredFrom != null) {
      knownHashes.addAll(_extractChunkHashes(filteredFrom));
      _populateUnchangedTargetHashes(
        target: expandedTarget,
        fromFilesByPath: fromFilesByPath,
        fromChunkHashes: knownHashes,
      );
    }
    final expandedFilesByPath = <String, ManifestArtifact>{
      for (final a in expandedTarget.artifacts) a.path: a,
    };

    final tracker = _MissingWorkloadTracker();
    for (final art in added) {
      if (!_isArtifactOrOuterUnchanged(
        art,
        fromFilesByPath,
        expandedFilesByPath,
      )) {
        tracker.processArtifact(art, knownHashes);
      }
    }
    if (tracker.totalMissingWire <= 0) return null;
    return describe(added, tracker.totalMissingWire);
  }

  static WhatIfDelta? _computeUpstreamOrCacheDelta({
    required ReleaseManifest targetManifest,
    required ReleaseManifest filteredTarget,
    ReleaseManifest? filteredFrom,
    required ProjectProfile profile,
    required NetworkDownloadBreakdown downloadBreakdown,
  }) {
    var upstreamWireBytes = 0;
    if (targetManifest.sourcePackages != null) {
      for (final pkg in targetManifest.sourcePackages!) {
        upstreamWireBytes += pkg.wireBytes;
      }
    }
    if (upstreamWireBytes > 0) {
      final totalWire = downloadBreakdown.totalWireBytes;
      final savingsRatio = totalWire > 0 ? upstreamWireBytes / totalWire : 1.0;
      final savingsPct =
          ((upstreamWireBytes - totalWire) / upstreamWireBytes) * 100;
      return WhatIfDelta(
        description: 'Full Upstream .zip Re-download',
        deltaWireBytes: upstreamWireBytes,
        extraInfo:
            '${savingsRatio.toStringAsFixed(1)}x savings (-${savingsPct.toStringAsFixed(1)}%)',
      );
    }

    final nonCacheWire = _calculateNonCacheMarginalWire(
      filteredTarget: filteredTarget,
      filteredFrom: filteredFrom,
      profile: profile,
    );
    if (nonCacheWire > 0) {
      return WhatIfDelta(
        description: '--cache-only (skip non-cache files)',
        deltaWireBytes: -nonCacheWire,
        extraInfo: 'excludes SDK framework/tooling outside bin/cache',
      );
    }
    return null;
  }

  static int _calculateNonCacheMarginalWire({
    required ReleaseManifest filteredTarget,
    ReleaseManifest? filteredFrom,
    required ProjectProfile profile,
  }) {
    final fromFilesByPath = <String, ManifestArtifact>{
      if (filteredFrom != null)
        for (final a in filteredFrom.artifacts) a.path: a,
    };
    final fromHashes = filteredFrom != null
        ? _extractChunkHashes(filteredFrom)
        : <String>{};
    if (filteredFrom != null) {
      _populateUnchangedTargetHashes(
        target: filteredTarget,
        fromFilesByPath: fromFilesByPath,
        fromChunkHashes: fromHashes,
      );
    }
    final targetFilesByPath = <String, ManifestArtifact>{
      for (final a in filteredTarget.artifacts) a.path: a,
    };
    final fullTracker = _MissingWorkloadTracker();
    final cacheTracker = _MissingWorkloadTracker();
    for (final art in filteredTarget.artifacts) {
      if (_isArtifactOrOuterUnchanged(
        art,
        fromFilesByPath,
        targetFilesByPath,
      )) {
        continue;
      }
      fullTracker.processArtifact(art, fromHashes);
      if (profile.classifier.isCachePath(art.path)) {
        cacheTracker.processArtifact(art, fromHashes);
      }
    }
    return fullTracker.totalMissingWire - cacheTracker.totalMissingWire;
  }

  // ===========================================================================
  // Human-Readable Output Formatters
  // ===========================================================================

  /// Formats Mode 1 Developer Diagnostics report into human-readable text.
  static String formatDiagnosticReport(ArtifactDiagnosticReport report) {
    final buf = StringBuffer();
    buf.writeln('=' * 80);
    buf.writeln(' PACHUNK ARTIFACT INSPECTOR — DEVELOPER & PARAMETER REPORT');
    buf.writeln('=' * 80);

    final wireStr = report.manifestWireBytes != null
        ? '${formatDecimalByteSize(report.manifestWireBytes!)} wire'
        : '${formatDecimalByteSize(report.targetFileBytes)} on disk';
    final rawStr = report.manifestRawBytes != null
        ? ' / ${formatDecimalByteSize(report.manifestRawBytes!)} raw'
        : '';
    final targetBasename = p.basename(report.targetPath);
    buf.writeln('Target File:              $targetBasename ($wireStr$rawStr)');
    buf.writeln(
      'Pack Payload Span:        ${formatDecimalByteSize(report.packPayloadSpanBytes)} (max(pack_offset + pack_length))',
    );
    buf.writeln(
      'Target Release:           ${report.releaseVersion} (${report.targetEngineSha})',
    );
    buf.writeln(
      'Channel / Provenance:     ${report.channel} • ${report.sourcePackagesCount} upstream source packages',
    );
    buf.writeln();

    buf.writeln(
      '1. CHUNKING & NORMALIZATION PARAMETERS (from BuildMetadataFb & info_block)',
    );
    buf.writeln('-' * 80);
    final c = report.chunking;
    buf.writeln(
      '  Profile Name:           ${c.profileName} (Reverse-mapped or info_block[\'build.cdc_profile\'])',
    );
    buf.writeln(
      '  Raw / Archive FastCDC:  min=${formatIntWithCommas(c.minSize)} B | avg=${formatIntWithCommas(c.avgSize)} B | max=${formatIntWithCommas(c.maxSize)} B',
    );
    buf.writeln(
      '                          mask_s=${FastCdcConfig.formatMaskHex(c.maskS)} | mask_l=${FastCdcConfig.formatMaskHex(c.maskL)} | shift=${c.shift}',
    );
    buf.writeln(
      '  Binary Disassembler:    ${c.disassembler} (ELF / Mach-O / PE -> skeleton + refs)',
    );
    buf.writeln('  Wasm Normalizer:        ${c.wasmNormalizer}');
    buf.writeln('  Archive Policy:         ${c.archivePolicy}');
    buf.writeln(
      '  Inline Refs Threshold:  <= ${formatIntWithCommas(c.inlineRefsThreshold)} B',
    );
    buf.writeln();

    buf.writeln('2. COMPRESSION & CONTAINER PARAMETERS');
    buf.writeln('-' * 80);
    final comp = report.compression;
    buf.writeln(
      '  Compression Preset:     ${comp.compressionPreset} (Zstd Level ${comp.zstdChunkLevel}, window_log=${comp.windowLog})',
    );
    final dictInfo = comp.hasZdict
        ? 'dict_id=${comp.dictHash ?? 'shared'} (${formatIntWithCommas(comp.dictLength)} B = ${formatByteSize(comp.dictLength)})'
        : 'none';
    buf.writeln('  Shared Zstd Dictionary: $dictInfo');
    buf.writeln('  Manifest Encoding:      ${comp.manifestEncoding}');
    final contigPct = (comp.contiguityRatio * 100).toStringAsFixed(3);
    buf.writeln(
      '  Pack Contiguity Ratio:  $contigPct% (${formatIntWithCommas(comp.contiguousChunks)} / ${formatIntWithCommas(comp.totalChunks)} chunks at gap == 0)',
    );
    buf.writeln();

    buf.writeln('3. STREAM & ROUTING BREAKDOWN');
    buf.writeln('-' * 80);
    buf.writeln(
      '  Route               Files   Logical Size   Unique Chunks   Pack Wire   Ratio   Share',
    );
    buf.writeln(
      '  ------------------  -----   ------------   -------------   ---------   -----   -----',
    );

    for (final row in report.routing.rows) {
      _writeRoutingRow(buf, row, indent: '  ');
      for (final sub in row.subRows) {
        _writeRoutingRow(buf, sub, indent: '    ├─ ');
      }
    }

    buf.writeln(
      '  ------------------  -----   ------------   -------------   ---------   -----   -----',
    );
    final total = report.routing;
    final totFiles = formatIntWithCommas(total.totalFiles).padLeft(5);
    final totLog = formatDecimalByteSize(total.totalLogicalSize).padLeft(12);
    final totChunks = formatIntWithCommas(total.totalUniqueChunks).padLeft(13);
    final totWire = formatDecimalByteSize(total.totalPackWireBytes).padLeft(9);
    final totRatio = '${total.overallCompressionRatio.toStringAsFixed(2)}x'
        .padLeft(7);
    buf.writeln(
      '  TOTAL               $totFiles   $totLog   $totChunks   $totWire   $totRatio  100.0%',
    );
    buf.writeln();

    buf.writeln('4. SYNTHESIZED REPRODUCTION COMMAND');
    buf.writeln('-' * 80);
    final repro = report.reproduction;
    if (repro.ingestFlutterSdkCommand != null) {
      buf.writeln('  ${repro.ingestFlutterSdkCommand}');
      buf.writeln();
      buf.writeln('  # Or low-level packfile engine command:');
    }
    buf.writeln('  ${repro.pachunkPackCommand}');

    return buf.toString();
  }

  static void _writeRoutingRow(
    StringBuffer buf,
    StreamRoutingRow row, {
    required String indent,
  }) {
    final namePadded = (indent + row.name).padRight(20);
    final filesPadded = formatIntWithCommas(row.files).padLeft(5);
    final logPadded = formatDecimalByteSize(row.logicalSize).padLeft(12);
    final chunksPadded = formatIntWithCommas(row.uniqueChunks).padLeft(13);
    final wirePadded = formatDecimalByteSize(row.packWireBytes).padLeft(9);
    final ratioPadded = '${row.compressionRatio.toStringAsFixed(2)}x'.padLeft(
      7,
    );
    final sharePadded = '${row.sharePercent.toStringAsFixed(1)}%'.padLeft(6);
    buf.writeln(
      '$namePadded  $filesPadded   $logPadded   $chunksPadded   $wirePadded   $ratioPadded   $sharePadded',
    );
  }

  /// Formats Mode 2 Client Cost Estimator report into human-readable text.
  static String formatClientCostReport(ClientCostEstimateReport report) {
    final buf = StringBuffer();
    buf.writeln('=' * 80);
    buf.writeln(' PACHUNK CLIENT UPGRADE / DOWNGRADE COST ESTIMATE');
    buf.writeln('=' * 80);

    final fromStr = report.fromRelease != null
        ? '${report.fromRelease} (${report.fromEngineSha ?? ''})'
        : 'None (Cold Install)';
    buf.writeln(
      'Transition:               $fromStr -> ${report.targetRelease} (${report.targetEngineSha}) [${report.transitionType}]',
    );
    buf.writeln('Active Component Filter:  ${report.activeFilterDescription}');
    buf.writeln(
      'Active Target Scope:      ${formatIntWithCommas(report.activeTargetFiles)} files (${formatByteSize(report.activeTargetLogicalBytes)} logical uncompressed)',
    );
    if (report.hasCdcConfigMismatch && report.cdcMismatchWarning != null) {
      buf.writeln();
      buf.writeln(report.cdcMismatchWarning);
    }
    buf.writeln();

    buf.writeln('1. LOCAL REUSE & WORKLOAD SUMMARY');
    buf.writeln('-' * 80);
    final r = report.localReuse;
    final presFiles = formatIntWithCommas(r.preservedFiles);
    final totFiles = formatIntWithCommas(
      r.preservedFiles + r.modifiedOrNewFiles,
    );
    buf.writeln(
      '  Preserved Unchanged:    $presFiles / $totFiles files (${formatByteSize(r.preservedLogicalBytes)}, 0 B disk I/O)',
    );
    final modFiles = formatIntWithCommas(r.modifiedOrNewFiles);
    buf.writeln(
      '  Modified / New Files:   $modFiles files (${formatByteSize(r.modifiedOrNewLogicalBytes)} logical to reassemble)',
    );
    final hitRatePct = (r.chunkHitRate * 100).toStringAsFixed(1);
    final reusedChunks = formatIntWithCommas(r.reusedChunks);
    final totalChunks = formatIntWithCommas(r.totalTargetChunks);
    buf.writeln(
      '  Local Chunk Reuse:      $reusedChunks / $totalChunks target slice chunks ($hitRatePct% hit rate, ${formatByteSize(r.reusedLogicalBytes)} reused)',
    );
    buf.writeln();

    buf.writeln('2. ESTIMATED NETWORK DOWNLOAD BREAKDOWN');
    buf.writeln('-' * 80);
    buf.writeln(
      '  Category                Missing Items     Uncompressed     Wire Size (MiB / MB)   Share',
    );
    buf.writeln(
      '  ----------------------  -------------     ------------     --------------------   -----',
    );

    for (final item in report.networkDownload.items) {
      final cat = ('  ${item.category}').padRight(24);
      final countStr = '${formatIntWithCommas(item.count)} ${item.unit}'
          .padLeft(15);
      final uncompStr = formatByteSize(item.uncompressedBytes).padLeft(14);
      final wireMiB = formatByteSize(item.wireBytes);
      final wireMB = formatDecimalByteSize(item.wireBytes);
      final wireStr = '$wireMiB ($wireMB)'.padLeft(22);
      final shareStr = '${item.sharePercent.toStringAsFixed(1)}%'.padLeft(6);
      buf.writeln('$cat$countStr   $uncompStr   $wireStr   $shareStr');
    }

    buf.writeln(
      '  ----------------------  -------------     ------------     --------------------   -----',
    );
    final d = report.networkDownload;
    final totItems = '${formatIntWithCommas(d.totalMissingChunks)} items'
        .padLeft(15);
    final totUncomp = formatByteSize(d.totalUncompressedBytes).padLeft(14);
    final totWire =
        '${formatByteSize(d.totalWireBytes)} (${formatDecimalByteSize(d.totalWireBytes)})'
            .padLeft(22);
    buf.writeln(
      '  TOTAL WIRE TRANSFER   $totItems   $totUncomp   $totWire   100.0%',
    );
    buf.writeln();

    _writeComponentBreakdownSection(buf, report.componentMatrix);

    buf.writeln(
      '4. OPTIONAL COMPONENT WHAT-IF DELTAS & UPSTREAM ZIP COMPARISON',
    );
    buf.writeln('-' * 80);
    for (var i = 0; i < report.whatIfDeltas.length; i++) {
      final delta = report.whatIfDeltas[i];
      final isLast = i == report.whatIfDeltas.length - 1;
      final prefix = isLast ? '  └─ ' : '  ├─ ';
      final desc = ('$prefix${delta.description}:').padRight(42);
      final sign = delta.deltaWireBytes >= 0 ? '+' : '';
      final wire = formatByteSize(delta.deltaWireBytes);
      buf.writeln('$desc $sign$wire wire (${delta.extraInfo})');
    }

    return buf.toString();
  }

  static void _writeComponentBreakdownSection(
    StringBuffer buf,
    List<ComponentSliceEstimate> matrix,
  ) {
    buf.writeln('3. COMPONENT BREAKDOWN');
    buf.writeln('-' * 80);
    final hasDelta = matrix.any((c) => c.deltaWireBytes != null);
    if (hasDelta) {
      buf.writeln(
        '  Component         Status      Files   Logical Size     Pack Wire    Delta Wire',
      );
      buf.writeln(
        '  ----------------  --------  -------  -------------  ------------  ------------',
      );
      for (final comp in matrix) {
        final name = ('  ${comp.component}').padRight(18);
        final status = (comp.included ? 'included' : 'excluded').padRight(8);
        final files = formatIntWithCommas(comp.files).padLeft(7);
        final logStr = formatByteSize(comp.logicalBytes).padLeft(13);
        final packStr = formatByteSize(comp.wireBytes).padLeft(12);
        final deltaStr = formatByteSize(comp.deltaWireBytes ?? comp.wireBytes)
            .padLeft(12);
        buf.writeln('$name  $status  $files  $logStr  $packStr  $deltaStr');
      }
    } else {
      buf.writeln(
        '  Component               Status       Files         Logical Size            Wire Size',
      );
      buf.writeln(
        '  ----------------------  --------     -----         ------------            ---------',
      );
      for (final comp in matrix) {
        final name = ('  ${comp.component}').padRight(24);
        final status = (comp.included ? 'included' : 'excluded').padRight(12);
        final files = formatIntWithCommas(comp.files).padLeft(6);
        final logStr = formatByteSize(comp.logicalBytes).padLeft(18);
        final wireStr = formatByteSize(comp.wireBytes).padLeft(18);
        buf.writeln('$name$status $files   $logStr   $wireStr');
      }
    }
    buf.writeln();
  }
}
