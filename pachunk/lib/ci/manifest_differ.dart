// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'package:pachunk/client/pack_downloader.dart' show PackDownloader;
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/ingest_worker_pool.dart'
    show kRefsCdcThresholdBytes;
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/path_filter.dart';
import 'package:pachunk/common/schema.dart' show cleanHashPrefix, hasMsf70Magic;
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';
import 'package:pachunk/zucchini_process.dart';

/// Semantic and byte-level diffing utilities for release manifests, single
/// artifacts, archives, and directories using FastCDC and Zucchini Tri-Path routing.
class ManifestDiffer {
  const ManifestDiffer._();

  /// Zstandard level used to estimate the packfile size of chunks that are
  /// not described by packfile coordinates.
  static const int kWireZstdLevel = 9;

  /// Returns `true` if [file] is a release manifest (`.fb.zst`, `.fb`, `.fbs`,
  /// manifest `.json`, or begins with the Zstandard magic header).
  static bool isManifestFile(File file) {
    final lower = file.path.toLowerCase();
    if (lower.endsWith('.fb.zst') ||
        lower.endsWith('.fb') ||
        lower.endsWith('.fbs')) {
      return true;
    }
    if (lower.endsWith('.json') &&
        (lower.contains('manifest') || lower.contains('.fb_trace'))) {
      return true;
    }
    return _hasZstdMagicHeader(file);
  }

  static bool _hasZstdMagicHeader(File file) {
    if (!file.existsSync()) return false;
    try {
      final raf = file.openSync(mode: FileMode.read);
      final header = raf.readSync(16);
      raf.close();
      return header.length >= 4 &&
          header[0] == 0x28 &&
          header[1] == 0xB5 &&
          header[2] == 0x2F &&
          header[3] == 0xFD;
    } catch (_) {
      return false;
    }
  }

  /// Categorizes a relative artifact [path] into its top-level SDK bucket.
  static String topDirCategory(String path) {
    final parts = path.replaceAll('\\', '/').split('/');
    if (parts.length <= 1) return 'root';
    if (parts[0] == 'bin' && parts.length > 2 && parts[1] == 'cache') {
      return _cacheCategory(parts);
    }
    if (parts[0] == 'packages' && parts.length > 1) {
      return 'packages/${parts[1]}';
    }
    return parts[0];
  }

  static String _cacheCategory(List<String> parts) {
    if (parts.length > 4 && parts[2] == 'artifacts' && parts[3] == 'engine') {
      return 'bin/cache/artifacts/engine/${parts[4]}';
    }
    if (parts.length > 3 && parts[2] == 'artifacts') {
      return 'bin/cache/artifacts/${parts[3]}';
    }
    return 'bin/cache/${parts[2]}';
  }

  /// Compares two release manifests and prints a human-readable or JSON report.
  ///
  /// Chunk sharing covers both artifact chunks and Zucchini
  /// `normalization.refsChunks`. The wire estimate sums the packfile
  /// `packLength` of every new payload in [tgtFile] (falling back to the raw
  /// size when no pack coordinates are recorded), plus the manifest itself and
  /// the gap bytes bridged when Range requests are coalesced with
  /// [coalesceGapThreshold].
  static Future<void> diffManifests(
    File srcFile,
    File tgtFile, {
    bool verbose = false,
    bool jsonOutput = false,
    int maxEntries = 50,
    int coalesceGapThreshold = PackDownloader.kDefaultCoalesceGapThreshold,
  }) async {
    final cmp = _buildManifestComparison(
      srcFile,
      tgtFile,
      coalesceGapThreshold: coalesceGapThreshold,
    );
    if (jsonOutput) {
      print(JsonEncoder.withIndent('  ').convert(_toManifestDiffJson(cmp)));
      return;
    }

    _printManifestHeaderAndSummary(cmp);
    _printWireSummary(cmp.wire);
    _printCategoryBreakdown(cmp);

    if (cmp.isSemanticallyIdentical) {
      print('\n${"=" * 80}');
      print('✅ BOTH MANIFESTS ARE 100% SEMANTICALLY IDENTICAL!');
      print(
        '   All ${cmp.m1.artifacts.length} files have bit-exact matching SHA digests and file sizes.',
      );
      print('=' * 80);
      return;
    }

    _printModifiedArtifacts(cmp, verbose: verbose, maxEntries: maxEntries);
    _printSingleSideArtifacts(
      title: '➕ 4. ADDED FILES',
      symbol: '+',
      paths: cmp.addedPaths,
      artifactMap: cmp.mapB,
      verbose: verbose,
      maxEntries: maxEntries,
      moreLabel: 'added',
    );
    _printSingleSideArtifacts(
      title: '➖ 5. REMOVED FILES',
      symbol: '-',
      paths: cmp.removedPaths,
      artifactMap: cmp.mapA,
      verbose: verbose,
      maxEntries: maxEntries,
      moreLabel: 'removed',
    );
    print('=' * 80);
  }

  static _ManifestComparison _buildManifestComparison(
    File srcFile,
    File tgtFile, {
    required int coalesceGapThreshold,
  }) {
    final m1 = ManifestConverter.load(srcFile.path);
    final m2 = ManifestConverter.load(tgtFile.path);
    final mapA = {for (final a in m1.artifacts) a.path: a};
    final mapB = {for (final b in m2.artifacts) b.path: b};

    final addedPaths = mapB.keys.where((k) => !mapA.containsKey(k)).toList()
      ..sort();
    final removedPaths = mapA.keys.where((k) => !mapB.containsKey(k)).toList()
      ..sort();
    final (identicalPaths, modifiedPaths) = _partitionSharedPaths(mapA, mapB);

    final addedBytes = addedPaths.fold<int>(
      0,
      (sum, k) => sum + mapB[k]!.finalSize,
    );
    final removedBytes = removedPaths.fold<int>(
      0,
      (sum, k) => sum + mapA[k]!.finalSize,
    );

    return _ManifestComparison(
      srcFile: srcFile,
      tgtFile: tgtFile,
      m1: m1,
      m2: m2,
      mapA: mapA,
      mapB: mapB,
      addedPaths: addedPaths,
      removedPaths: removedPaths,
      identicalPaths: identicalPaths,
      modifiedPaths: modifiedPaths,
      addedBytes: addedBytes,
      removedBytes: removedBytes,
      chunksA: _collectUniqueChunks(m1.artifacts),
      chunksB: _collectUniqueChunks(m2.artifacts),
      dirSizesA: _collectCategorySizes(m1.artifacts),
      dirSizesB: _collectCategorySizes(m2.artifacts),
      wire: _computeManifestWire(
        m1,
        m2,
        manifestWireBytes: tgtFile.lengthSync(),
        coalesceGapThreshold: coalesceGapThreshold,
      ),
    );
  }

  static (List<String>, List<String>) _partitionSharedPaths(
    Map<String, ManifestArtifact> mapA,
    Map<String, ManifestArtifact> mapB,
  ) {
    final identical = <String>[];
    final modified = <String>[];
    for (final entry in mapA.entries) {
      final b = mapB[entry.key];
      if (b == null) continue;
      final a = entry.value;
      if (a.finalHash == b.finalHash && a.finalSize == b.finalSize) {
        identical.add(entry.key);
      } else {
        modified.add(entry.key);
      }
    }
    return (identical, modified);
  }

  /// Canonical, prefix-free lowercase form of a chunk or blob hash.
  static String _hashKey(String hash) => cleanHashPrefix(hash).toLowerCase();

  /// All CDC chunk lists of [artifact]: content chunks and Zucchini refs chunks.
  static Iterable<ManifestChunk> _allChunks(ManifestArtifact artifact) sync* {
    final chunks = artifact.chunks;
    if (chunks != null) yield* chunks;
    final refsChunks = artifact.normalization?.refsChunks;
    if (refsChunks != null) yield* refsChunks;
  }

  /// Whole-blob refs hash of [artifact], or `null` when refs are CDC-chunked
  /// or absent.
  static String? _wholeRefsHash(ManifestArtifact artifact) {
    final norm = artifact.normalization;
    if (norm == null || norm.refsHash.isEmpty) return null;
    if (norm.refsChunks != null && norm.refsChunks!.isNotEmpty) return null;
    return _hashKey(norm.refsHash);
  }

  static Set<String> _collectUniqueChunks(List<ManifestArtifact> artifacts) {
    return <String>{
      for (final artifact in artifacts)
        for (final chunk in _allChunks(artifact)) _hashKey(chunk.hash),
    };
  }

  /// Estimates the bytes a client holding [source] downloads to reach
  /// [target].
  static _ManifestWireStats _computeManifestWire(
    ReleaseManifest source,
    ReleaseManifest target, {
    required int manifestWireBytes,
    required int coalesceGapThreshold,
  }) {
    final sourceChunks = _collectUniqueChunks(source.artifacts);
    final sourceRefs = <String>{
      for (final a in source.artifacts) ?_wholeRefsHash(a),
    };
    final sourceBlobs = <String>{
      for (final a in source.artifacts)
        if (a.blob != null && a.blob!.blobHash.isNotEmpty)
          _hashKey(a.blob!.blobHash),
    };

    final stats = _ManifestWireStats(
      manifestWireBytes: manifestWireBytes,
      coalesceGapThreshold: coalesceGapThreshold,
    );
    final ranges = <(int offset, int length)>[];
    final seen = <String>{};
    void addRange(int offset, int length) {
      if (offset > 0 && length > 0) ranges.add((offset, length));
    }

    for (final artifact in target.artifacts) {
      for (final chunk in _allChunks(artifact)) {
        final key = _hashKey(chunk.hash);
        if (sourceChunks.contains(key) || !seen.add(key)) continue;
        stats.newChunks++;
        stats.newChunkUncompressedBytes += chunk.size;
        if (chunk.packLength > 0) {
          stats.newChunkWireBytes += chunk.packLength;
          addRange(chunk.packOffset, chunk.packLength);
        } else {
          stats.newChunkWireBytes += chunk.size;
          stats.chunksWithoutPackLength++;
        }
      }

      final refsKey = _wholeRefsHash(artifact);
      if (refsKey != null &&
          !sourceRefs.contains(refsKey) &&
          seen.add(refsKey)) {
        final norm = artifact.normalization!;
        stats.newRefsBlobWireBytes += norm.refsPackLength > 0
            ? norm.refsPackLength
            : norm.refsSize;
        addRange(norm.refsPackOffset, norm.refsPackLength);
      }

      final blob = artifact.blob;
      if (blob != null && blob.blobHash.isNotEmpty) {
        final blobKey = _hashKey(blob.blobHash);
        if (!sourceBlobs.contains(blobKey) && seen.add(blobKey)) {
          stats.newBlobWireBytes += blob.blobPackLength > 0
              ? blob.blobPackLength
              : blob.compressedSize;
          addRange(blob.blobPackOffset, blob.blobPackLength);
        }
      }
    }

    final dictHash = target.dictHash;
    var needsSeparateDictRequest = false;
    if (dictHash != null &&
        dictHash.isNotEmpty &&
        (source.dictHash == null ||
            _hashKey(source.dictHash!) != _hashKey(dictHash))) {
      stats.dictWireBytes = target.dictLength ?? target.dictSize ?? 0;
      needsSeparateDictRequest =
          (target.dictOffset ?? 0) > 0 && (target.dictLength ?? 0) > 0;
    }

    _simulateRangeCoalescing(ranges, coalesceGapThreshold, stats);
    if (needsSeparateDictRequest) {
      stats.httpRangeRequests++;
    }
    return stats;
  }

  /// Mirrors `PackDownloader` Range coalescing over [ranges]: entries are
  /// merged when the byte gap between them is at most [coalesceGapThreshold].
  static void _simulateRangeCoalescing(
    List<(int offset, int length)> ranges,
    int coalesceGapThreshold,
    _ManifestWireStats stats,
  ) {
    ranges.sort((a, b) => a.$1.compareTo(b.$1));
    int? groupEnd;
    for (final (offset, length) in ranges) {
      final end = offset + length - 1;
      final gap = groupEnd == null ? null : offset - (groupEnd + 1);
      if (gap != null &&
          coalesceGapThreshold >= 0 &&
          gap <= coalesceGapThreshold) {
        if (gap > 0) {
          stats.coalescedGapBytes += gap;
          stats.coalescedGapCount++;
        }
        groupEnd = end > groupEnd! ? end : groupEnd;
      } else {
        stats.httpRangeRequests++;
        groupEnd = end;
      }
    }
  }

  static Map<String, int> _collectCategorySizes(
    List<ManifestArtifact> artifacts,
  ) {
    final sizes = <String, int>{};
    for (final artifact in artifacts) {
      final cat = topDirCategory(artifact.path);
      sizes[cat] = (sizes[cat] ?? 0) + artifact.finalSize;
    }
    return sizes;
  }

  static Map<String, Object?> _toManifestDiffJson(_ManifestComparison cmp) {
    return {
      'manifestA': _manifestMetaJson(cmp.srcFile, cmp.m1, cmp.chunksA.length),
      'manifestB': _manifestMetaJson(cmp.tgtFile, cmp.m2, cmp.chunksB.length),
      'delta': {
        'filesDelta': cmp.m2.artifacts.length - cmp.m1.artifacts.length,
        'bytesDelta':
            cmp.m2.totalUncompressedSize - cmp.m1.totalUncompressedSize,
        'identicalFiles': cmp.identicalPaths.length,
        'modifiedFiles': cmp.modifiedPaths.length,
        'addedFiles': cmp.addedPaths.length,
        'removedFiles': cmp.removedPaths.length,
        'sharedUniqueChunks': cmp.sharedChunks.length,
        'newUniqueChunks': cmp.newChunks.length,
        'removedUniqueChunks': cmp.removedChunks.length,
      },
      'wire': cmp.wire.toJson(),
      'added': [
        for (final path in cmp.addedPaths)
          {
            'path': path,
            'size': cmp.mapB[path]!.finalSize,
            'sha256': cmp.mapB[path]!.finalHash,
          },
      ],
      'removed': [
        for (final path in cmp.removedPaths)
          {
            'path': path,
            'size': cmp.mapA[path]!.finalSize,
            'sha256': cmp.mapA[path]!.finalHash,
          },
      ],
      'modified': [
        for (final path in cmp.modifiedPaths)
          {
            'path': path,
            'sizeA': cmp.mapA[path]!.finalSize,
            'sizeB': cmp.mapB[path]!.finalSize,
            'sha256A': cmp.mapA[path]!.finalHash,
            'sha256B': cmp.mapB[path]!.finalHash,
            'routeA': cmp.mapA[path]!.routingType,
            'routeB': cmp.mapB[path]!.routingType,
          },
      ],
    };
  }

  static Map<String, Object?> _manifestMetaJson(
    File file,
    ReleaseManifest manifest,
    int uniqueChunks,
  ) {
    return {
      'path': file.path,
      'version': manifest.releaseId,
      'totalFiles': manifest.artifacts.length,
      'totalBytes': manifest.totalUncompressedSize,
      'uniqueChunks': uniqueChunks,
      if (manifest.dictHash != null) 'dictHash': manifest.dictHash,
    };
  }

  static void _printManifestHeaderAndSummary(_ManifestComparison cmp) {
    print('=' * 80);
    print('                    RELEASE MANIFEST COMPARISON REPORT');
    print('=' * 80);
    print('Manifest A: ${cmp.srcFile.path}');
    print(
      '   • Release ID: ${cmp.m1.releaseId}  |  Total Files: ${cmp.m1.artifacts.length}',
    );
    print('Manifest B: ${cmp.tgtFile.path}');
    print(
      '   • Release ID: ${cmp.m2.releaseId}  |  Total Files: ${cmp.m2.artifacts.length}',
    );
    print('-' * 80);

    final sizeAMb = cmp.m1.totalUncompressedSize / (1024 * 1024);
    final sizeBMb = cmp.m2.totalUncompressedSize / (1024 * 1024);
    final deltaMb = sizeBMb - sizeAMb;
    final deltaSign = deltaMb >= 0 ? '+' : '';
    final fileDelta = cmp.m2.artifacts.length - cmp.m1.artifacts.length;
    final fileDeltaSign = fileDelta >= 0 ? '+' : '';
    final reuseRatio = cmp.chunksB.isEmpty
        ? 0.0
        : (cmp.sharedChunks.length / cmp.chunksB.length) * 100;

    print('\n📊 1. SUMMARY COMPARISON:');
    print(
      '   • Total Files:        A: ${cmp.m1.artifacts.length.toString().padLeft(6)}  |  B: ${cmp.m2.artifacts.length.toString().padLeft(6)}  (Delta: $fileDeltaSign$fileDelta)',
    );
    print(
      '   • Total Size:         A: ${sizeAMb.toStringAsFixed(2).padLeft(7)} MB |  B: ${sizeBMb.toStringAsFixed(2).padLeft(7)} MB (Delta: $deltaSign${deltaMb.toStringAsFixed(2)} MB)',
    );
    print(
      '   • Identical Files:    ${cmp.identicalPaths.length} files (100% byte-for-byte SHA match)',
    );
    print(
      '   • Modified Files:     ${cmp.modifiedPaths.length} files (content/hash changed)',
    );
    print(
      '   • Added Files:        ${cmp.addedPaths.length} files (${_formatMb(cmp.addedBytes)} MB)',
    );
    print(
      '   • Removed Files:      ${cmp.removedPaths.length} files (${_formatMb(cmp.removedBytes)} MB)',
    );
    print(
      '   • Chunk Sharing:      ${cmp.sharedChunks.length} shared / ${cmp.chunksB.length} target unique chunks (${reuseRatio.toStringAsFixed(1)}% chunk reuse)',
    );
  }

  static void _printWireSummary(_ManifestWireStats wire) {
    print('\n📡 ESTIMATED DELTA WIRE (A -> B):');
    print(
      '   • New Chunks:         ${wire.newChunks} chunks (${_formatMb(wire.newChunkUncompressedBytes)} MB raw -> ${_formatMb(wire.newChunkWireBytes)} MB packed)',
    );
    if (wire.chunksWithoutPackLength > 0) {
      print(
        '     └─ ${wire.chunksWithoutPackLength} chunks lack pack coordinates (raw size used)',
      );
    }
    print(
      '   • Refs/Blobs/Dict:    ${_formatMb(wire.newRefsBlobWireBytes + wire.newBlobWireBytes + wire.dictWireBytes)} MB',
    );
    print(
      '   • Range Requests:     ${wire.httpRangeRequests} (${wire.coalescedGapCount} gaps bridged, ${wire.coalescedGapBytes} B discarded @ ${wire.coalesceGapThreshold} B threshold)',
    );
    print('   • Manifest:           ${wire.manifestWireBytes} B');
    print(
      '   • Total Wire:         ${_formatMb(wire.totalWireBytes)} MB (${wire.totalWireBytes} bytes)',
    );
  }

  static void _printCategoryBreakdown(_ManifestComparison cmp) {
    final allCategories = {
      ...cmp.dirSizesA.keys,
      ...cmp.dirSizesB.keys,
    }.toList()..sort();

    print('\n📂 2. DIRECTORY CATEGORY SIZE BREAKDOWN:');
    print(
      '   ${"Category".padRight(40)} | ${"Manifest A".padLeft(12)} | ${"Manifest B".padLeft(12)} | ${"Delta".padLeft(12)}',
    );
    print('   ${"-" * 40} | ${"-" * 12} | ${"-" * 12} | ${"-" * 12}');
    for (final cat in allCategories) {
      final bytesA = cmp.dirSizesA[cat] ?? 0;
      final bytesB = cmp.dirSizesB[cat] ?? 0;
      final mbA = '${_formatMb(bytesA)} MB';
      final mbB = '${_formatMb(bytesB)} MB';
      final diffMb = (bytesB - bytesA) / (1024 * 1024);
      final diffStr =
          '${diffMb >= 0 ? '+' : ''}${diffMb.toStringAsFixed(2)} MB';
      print(
        '   ${cat.padRight(40)} | ${mbA.padLeft(12)} | ${mbB.padLeft(12)} | ${diffStr.padLeft(12)}',
      );
    }
  }

  static void _printModifiedArtifacts(
    _ManifestComparison cmp, {
    required bool verbose,
    required int maxEntries,
  }) {
    if (cmp.modifiedPaths.isEmpty) return;
    print('\n📝 3. MODIFIED FILES (${cmp.modifiedPaths.length}):');
    final displayList = verbose
        ? cmp.modifiedPaths
        : cmp.modifiedPaths.take(maxEntries).toList();
    for (final path in displayList) {
      final a = cmp.mapA[path]!;
      final b = cmp.mapB[path]!;
      final deltaBytes = b.finalSize - a.finalSize;
      final sign = deltaBytes >= 0 ? '+' : '';
      print('   • [~] $path');
      print(
        '         Size:   A: ${a.finalSize} B  ->  B: ${b.finalSize} B ($sign$deltaBytes B)',
      );
      print('         SHA-A:  ${a.finalHash}');
      print('         SHA-B:  ${b.finalHash}');
      if (a.routingType != b.routingType) {
        print(
          '         Route:  A: [${a.routingType}] -> B: [${b.routingType}]',
        );
      }
    }
    _printTruncationNote(
      cmp.modifiedPaths.length,
      maxEntries: maxEntries,
      verbose: verbose,
      label: 'modified',
    );
  }

  static void _printSingleSideArtifacts({
    required String title,
    required String symbol,
    required List<String> paths,
    required Map<String, ManifestArtifact> artifactMap,
    required bool verbose,
    required int maxEntries,
    required String moreLabel,
  }) {
    if (paths.isEmpty) return;
    print('\n$title (${paths.length}):');
    final displayList = verbose ? paths : paths.take(maxEntries).toList();
    for (final path in displayList) {
      final art = artifactMap[path]!;
      print(
        '   • [$symbol] $path (${(art.finalSize / 1024).toStringAsFixed(1)} KB, SHA: ${art.finalHash})',
      );
    }
    _printTruncationNote(
      paths.length,
      maxEntries: maxEntries,
      verbose: verbose,
      label: moreLabel,
    );
  }

  static void _printTruncationNote(
    int totalCount, {
    required int maxEntries,
    required bool verbose,
    required String label,
  }) {
    if (!verbose && totalCount > maxEntries) {
      print(
        '   ... and ${totalCount - maxEntries} more $label files (use --verbose to show all).',
      );
    }
  }

  /// Diffs two individual files using Tri-Path routing, delegating archive
  /// containers to [diffArchives].
  ///
  /// Routing matches CI ingestion: the target's leading bytes are classified
  /// together with its path, so extension-less executables take the
  /// normalized-CDC path. Zucchini refs no larger than [refsCdcThreshold] are
  /// treated as one whole blob, as CI stores them.
  static Future<void> diffSingleFiles(
    File srcFile,
    File tgtFile, {
    bool evaluateZucchini = true,
    FastCdcConfig fastCdcConfig = const FastCdcConfig(),
    int refsCdcThreshold = kRefsCdcThresholdBytes,
  }) async {
    final srcBytes = srcFile.readAsBytesSync();
    final tgtBytes = tgtFile.readAsBytesSync();
    final route = TriPathDispatcher.classifyRoutingType(
      tgtFile.path,
      headerBytes: tgtBytes,
    );
    if (route == 'archive' ||
        (ArchiveUtil.isArchive(srcFile.path) &&
            ArchiveUtil.isArchive(tgtFile.path))) {
      await diffArchives(
        srcFile,
        tgtFile,
        evaluateZucchini: evaluateZucchini,
        fastCdcConfig: fastCdcConfig,
        refsCdcThreshold: refsCdcThreshold,
      );
      return;
    }

    _printFileDiffBanner(
      title: '                    TRI-PATH PIPELINE DIFF REPORT',
      sourceLabel: 'Source',
      targetLabel: 'Target',
      srcFile: srcFile,
      tgtFile: tgtFile,
      srcLen: srcBytes.length,
      tgtLen: tgtBytes.length,
      routeDescription: '[${route.toUpperCase()}]',
    );

    if (evaluateZucchini && route == 'normalized_cdc') {
      final norm = _tryNormalizedCdcDiff(
        srcBytes,
        tgtBytes,
        fastCdcConfig: fastCdcConfig,
        refsCdcThreshold: refsCdcThreshold,
      );
      if (norm != null) {
        _printNormalizedSingleFileReport(norm, tgtBytes.length);
        return;
      }
    }

    if (route == 'blob') {
      final blob = _computeWholeBlobDiff(
        srcBytes,
        tgtBytes,
        fetched: <String>{},
      );
      _printCdcSingleFileReport(blob, tgtBytes.length);
      return;
    }

    final cdc = _computeCdcDiff(
      srcBytes,
      tgtBytes,
      fastCdcConfig: fastCdcConfig,
      isPdb:
          tgtFile.path.toLowerCase().endsWith('.pdb') ||
          hasMsf70Magic(tgtBytes),
    );
    _printCdcSingleFileReport(cdc, tgtBytes.length);
  }

  static void _printFileDiffBanner({
    required String title,
    required String sourceLabel,
    required String targetLabel,
    required File srcFile,
    required File tgtFile,
    required int srcLen,
    required int tgtLen,
    required String routeDescription,
  }) {
    print('=' * 80);
    print(title);
    print('=' * 80);
    print('$sourceLabel: ${srcFile.path} (${_formatMb(srcLen)} MB)');
    print('$targetLabel: ${tgtFile.path} (${_formatMb(tgtLen)} MB)');
    print('Engine Route: $routeDescription');
    print('-' * 80);
  }

  static void _printNormalizedSingleFileReport(
    _NormalizedDiffStats norm,
    int tgtLen,
  ) {
    final skel = norm.skeleton;
    final refs = norm.refs;
    final totalWire = norm.totalWireBytes;
    final savings = _savingsPct(totalWire, tgtLen);

    print('\n⚙️ NORMALIZED CDC (ZUCCHINI DISASSEMBLY & POINTER CHUNKING):');
    print(
      '   • Skeleton Machine Code: ${_formatMb(skel.totalBytes)} MB (${skel.totalChunks} chunks)',
    );
    print(
      '     ├─ Local Slices Reused: ${skel.reusedCount} chunks (${_formatMb(skel.reusedBytes)} MB, ${skel.reusePct.toStringAsFixed(2)}% reuse)',
    );
    print(
      '     └─ Missing Delta:      ${skel.missedCount} chunks (${_formatMb(skel.missingBytes)} MB -> ${_formatMb(skel.wireBytes)} MB wire)',
    );
    print(
      '   • Pointer Relocation Table:${_formatMb(refs.totalBytes)} MB (${refs.totalChunks} chunks)',
    );
    print(
      '     ├─ Local Slices Reused: ${refs.reusedCount} chunks (${_formatMb(refs.reusedBytes)} MB, ${refs.reusePct.toStringAsFixed(2)}% reuse)',
    );
    print(
      '     └─ Missing Delta:      ${refs.missedCount} chunks (${_formatMb(refs.missingBytes)} MB -> ${_formatMb(refs.wireBytes)} MB wire)',
    );
    print(
      '   • Total Pipeline Wire:   ${_formatMb(totalWire)} MB ($totalWire bytes)',
    );
    print(
      '   • Bandwidth Savings:     ${savings.toStringAsFixed(2)}% vs Full Binary Download',
    );
    print('=' * 80);
  }

  static void _printCdcSingleFileReport(_ChunkDiffStats cdc, int tgtLen) {
    final savings = _savingsPct(cdc.wireBytes, tgtLen);
    print('\n📦 CONTENT-DEFINED CHUNKING (FastCDC):');
    print('   • Target Chunks:         ${cdc.totalChunks} total chunks');
    print(
      '   • Local Slices Reused:   ${cdc.reusedCount} chunks (${_formatMb(cdc.reusedBytes)} MB, ${cdc.reusePct.toStringAsFixed(2)}% reuse)',
    );
    print(
      '   • Missing Delta Chunks:  ${cdc.missedCount} chunks (${_formatMb(cdc.missingBytes)} MB)',
    );
    print(
      '   • Total Pipeline Wire:   ${_formatMb(cdc.wireBytes)} MB (${cdc.wireBytes} bytes)',
    );
    print(
      '   • Bandwidth Savings:     ${savings.toStringAsFixed(2)}% vs Full Binary',
    );
    print('=' * 80);
  }

  /// Unrolls two archive containers (`.zip` / `.jar`) and diffs their members.
  static Future<void> diffArchives(
    File srcFile,
    File tgtFile, {
    bool evaluateZucchini = true,
    FastCdcConfig fastCdcConfig = const FastCdcConfig(),
    int refsCdcThreshold = kRefsCdcThresholdBytes,
  }) async {
    final srcBytes = srcFile.readAsBytesSync();
    final tgtBytes = tgtFile.readAsBytesSync();

    _printFileDiffBanner(
      title: '                ARCHIVE UNROLLED TRI-PATH DIFF REPORT',
      sourceLabel: 'Source Archive',
      targetLabel: 'Target Archive',
      srcFile: srcFile,
      tgtFile: tgtFile,
      srcLen: srcBytes.length,
      tgtLen: tgtBytes.length,
      routeDescription: '  [ARCHIVE CONTAINER -> MEMBER DISPATCH]',
    );

    final srcEntries = ArchiveUtil.unrollArchive(srcBytes);
    final tgtEntries = ArchiveUtil.unrollArchive(tgtBytes);
    final srcEntryMap = {for (final e in srcEntries) e.name: e.data};

    final accum = _ArchiveDiffAccumulator();
    final fetched = <String>{};
    print('\n📦 UNROLLED ARCHIVE MEMBERS BREAKDOWN:');
    for (final tgtEntry in tgtEntries) {
      final result = _diffPayload(
        name: tgtEntry.name,
        srcData: srcEntryMap[tgtEntry.name],
        tgtData: tgtEntry.data,
        evaluateZucchini: evaluateZucchini,
        fastCdcConfig: fastCdcConfig,
        refsCdcThreshold: refsCdcThreshold,
        fetched: fetched,
      );
      accum.add(result);
      _printArchiveMember(tgtEntry.name, tgtEntry.data.length, result);
    }

    _printArchiveSummary(tgtEntries.length, accum);
  }

  /// Route-aware diff of one target payload against its same-named source
  /// payload ([srcData] is `null` for new payloads).
  ///
  /// Chunks already counted in [fetched] are not charged again, matching a
  /// packfile that stores each unique chunk once.
  static _PayloadDiff _diffPayload({
    required String name,
    required Uint8List? srcData,
    required Uint8List tgtData,
    required bool evaluateZucchini,
    required FastCdcConfig fastCdcConfig,
    required int refsCdcThreshold,
    required Set<String> fetched,
  }) {
    if (srcData != null &&
        srcData.length == tgtData.length &&
        xxh3_128(srcData) == xxh3_128(tgtData)) {
      return _PayloadDiff.identical(tgtData.length);
    }

    final route = TriPathDispatcher.classifyRoutingType(
      name,
      headerBytes: tgtData,
    );
    if (evaluateZucchini && route == 'normalized_cdc') {
      final norm = _tryNormalizedCdcDiff(
        srcData,
        tgtData,
        fastCdcConfig: fastCdcConfig,
        refsCdcThreshold: refsCdcThreshold,
        fetched: fetched,
      );
      if (norm != null) {
        return _PayloadDiff(
          kind: srcData == null ? _PayloadKind.added : _PayloadKind.modified,
          totalBytes: tgtData.length,
          reusedBytes: norm.totalReusedBytes,
          wireBytes: norm.totalWireBytes,
          normalized: norm,
        );
      }
    }

    if (route == 'blob') {
      final blob = _computeWholeBlobDiff(
        srcData ?? Uint8List(0),
        tgtData,
        fetched: fetched,
      );
      return _PayloadDiff(
        kind: srcData == null ? _PayloadKind.added : _PayloadKind.modified,
        totalBytes: tgtData.length,
        reusedBytes: blob.reusedBytes,
        wireBytes: blob.wireBytes,
        cdc: blob,
      );
    }

    final cdc = _computeCdcDiff(
      srcData ?? Uint8List(0),
      tgtData,
      fastCdcConfig: fastCdcConfig,
      isPdb: name.toLowerCase().endsWith('.pdb') || hasMsf70Magic(tgtData),
      fetched: fetched,
    );
    return _PayloadDiff(
      kind: srcData == null ? _PayloadKind.added : _PayloadKind.modified,
      totalBytes: tgtData.length,
      reusedBytes: cdc.reusedBytes,
      wireBytes: cdc.wireBytes,
      cdc: cdc,
    );
  }

  static void _printArchiveMember(
    String name,
    int memberLength,
    _PayloadDiff result,
  ) {
    final sizeMb = _formatMb(memberLength);
    switch (result.kind) {
      case _PayloadKind.identical:
        print('   • [=] $name ($sizeMb MB) - 100% IDENTICAL (0 B wire)');
      case _PayloadKind.added:
        print(
          '   • [+] $name ($sizeMb MB) - NEW (wire: ${_formatMb(result.wireBytes)} MB)',
        );
      case _PayloadKind.modified:
        final norm = result.normalized;
        if (norm != null) {
          _printNormalizedArchiveMember(name, memberLength, norm);
          return;
        }
        final cdc = result.cdc!;
        print('   • [~] $name ($sizeMb MB) [CDC]:');
        print(
          '         - FastCDC Reuse:      ${_formatMb(cdc.reusedBytes)} MB (${cdc.reusePct.toStringAsFixed(2)}% reuse)',
        );
        print('         - Wire Delta:         ${_formatMb(cdc.wireBytes)} MB');
    }
  }

  static void _printNormalizedArchiveMember(
    String name,
    int memberLength,
    _NormalizedDiffStats norm,
  ) {
    final skel = norm.skeleton;
    final refs = norm.refs;
    print('   • [~] $name (${_formatMb(memberLength)} MB) [NORMALIZED_CDC]:');
    print(
      '         - Skeleton Reuse:     ${_formatMb(skel.reusedBytes)} MB (${skel.reusePct.toStringAsFixed(2)}% reuse, ${_formatMb(skel.wireBytes)} MB wire delta)',
    );
    print(
      '         - Pointer Table Reuse:${_formatMb(refs.reusedBytes)} MB (${refs.reusePct.toStringAsFixed(2)}% reuse, ${_formatMb(refs.wireBytes)} MB wire delta)',
    );
    print(
      '         - Total Member Wire:  ${_formatMb(norm.totalWireBytes)} MB',
    );
  }

  static void _printArchiveSummary(
    int totalMembers,
    _ArchiveDiffAccumulator accum,
  ) {
    final overallReusePct = accum.totalTargetBytes == 0
        ? 100.0
        : (accum.totalReusedBytes / accum.totalTargetBytes) * 100;
    final savings = _savingsPct(accum.estimatedWire, accum.totalTargetBytes);
    print('\n📊 ARCHIVE UNROLLED SUMMARY:');
    print(
      '   • Total Members:       $totalMembers (${accum.identicalMembers} identical, ${accum.modifiedMembers} modified, ${accum.newMembers} new)',
    );
    print('   • Uncompressed Payload:${_formatMb(accum.totalTargetBytes)} MB');
    print(
      '   • Local Content Reuse: ${_formatMb(accum.totalReusedBytes)} MB (${overallReusePct.toStringAsFixed(2)}% byte reuse)',
    );
    print(
      '   • Total Pipeline Wire: ${_formatMb(accum.estimatedWire)} MB (${accum.estimatedWire} bytes)',
    );
    print(
      '   • Bandwidth Savings:   ${savings.toStringAsFixed(2)}% vs Full Archive',
    );
  }

  /// Recursively diffs two directories with the same Tri-Path routing as
  /// [diffSingleFiles], reporting byte reuse and the estimated wire bytes for
  /// modified and new files.
  static Future<void> diffDirectories(
    Directory srcDir,
    Directory tgtDir, {
    PathFilter? filter,
    FastCdcConfig fastCdcConfig = const FastCdcConfig(),
    bool evaluateZucchini = true,
    int refsCdcThreshold = kRefsCdcThresholdBytes,
  }) async {
    print('=' * 80);
    print('                 FASTCDC RECURSIVE DIRECTORY DIFF REPORT');
    print('=' * 80);
    print('Source Directory: ${srcDir.path}');
    print('Target Directory: ${tgtDir.path}');
    print('-' * 80);

    final srcFiles = _listRelativeFiles(srcDir, filter);
    final tgtFiles = _listRelativeFiles(tgtDir, filter);

    final accum = _ArchiveDiffAccumulator();
    final fetched = <String>{};
    final tgtPaths = tgtFiles.keys.toList()..sort();
    for (final relPath in tgtPaths) {
      final tgtBytes = tgtFiles[relPath]!.readAsBytesSync();
      final srcBytes = srcFiles[relPath]?.readAsBytesSync();
      final route = TriPathDispatcher.classifyRoutingType(
        relPath,
        headerBytes: tgtBytes,
      );
      if (route == 'archive' &&
          (srcBytes == null || !_isSameBytes(srcBytes, tgtBytes)) &&
          _diffArchiveMembersInto(
            accum,
            srcBytes: srcBytes,
            tgtBytes: tgtBytes,
            evaluateZucchini: evaluateZucchini,
            fastCdcConfig: fastCdcConfig,
            refsCdcThreshold: refsCdcThreshold,
            fetched: fetched,
          )) {
        continue;
      }
      accum.add(
        _diffPayload(
          name: relPath,
          srcData: srcBytes,
          tgtData: tgtBytes,
          evaluateZucchini: evaluateZucchini,
          fastCdcConfig: fastCdcConfig,
          refsCdcThreshold: refsCdcThreshold,
          fetched: fetched,
        ),
      );
    }

    final deletedFiles = srcFiles.keys
        .where((k) => !tgtFiles.containsKey(k))
        .length;
    final reusePct = accum.totalTargetBytes == 0
        ? 100.0
        : (accum.totalReusedBytes / accum.totalTargetBytes) * 100;
    final savings = _savingsPct(accum.estimatedWire, accum.totalTargetBytes);

    print('\n📊 DIRECTORY DIFF SUMMARY:');
    print(
      '   • Total Target Files:  ${tgtFiles.length} (${_formatMb(accum.totalTargetBytes)} MB)',
    );
    print(
      '   • Identical Files:     ${accum.identicalMembers} files (100% in-place reuse)',
    );
    print('   • Modified Files:      ${accum.modifiedMembers} files');
    print('   • New Files:           ${accum.newMembers} files');
    print('   • Deleted Files:       $deletedFiles files');
    print(
      '   • Local Content Reuse: ${_formatMb(accum.totalReusedBytes)} MB (${reusePct.toStringAsFixed(2)}% byte reuse)',
    );
    print(
      '   • Total Pipeline Wire: ${_formatMb(accum.estimatedWire)} MB (${accum.estimatedWire} bytes)',
    );
    print(
      '   • Bandwidth Savings:   ${savings.toStringAsFixed(2)}% vs Full Download',
    );
    print('=' * 80);
  }

  static bool _isSameBytes(Uint8List a, Uint8List b) =>
      a.length == b.length && xxh3_128(a) == xxh3_128(b);

  static List<ArchiveEntry>? _tryUnrollArchive(Uint8List bytes) {
    try {
      return ArchiveUtil.unrollArchive(bytes);
    } catch (_) {
      return null;
    }
  }

  /// Unrolls a target archive (and its source, when present) and folds the
  /// per-member diffs into [accum] as a single file entry, mirroring CI
  /// archive member ingestion. Returns `false` if [tgtBytes] cannot be
  /// unrolled so the caller can diff it as an opaque payload.
  static bool _diffArchiveMembersInto(
    _ArchiveDiffAccumulator accum, {
    required Uint8List? srcBytes,
    required Uint8List tgtBytes,
    required bool evaluateZucchini,
    required FastCdcConfig fastCdcConfig,
    required int refsCdcThreshold,
    required Set<String> fetched,
  }) {
    final tgtMembers = _tryUnrollArchive(tgtBytes);
    if (tgtMembers == null) return false;
    final srcMembers = <String, Uint8List>{
      if (srcBytes != null)
        for (final e in _tryUnrollArchive(srcBytes) ?? const <ArchiveEntry>[])
          e.name: e.data,
    };
    var reused = 0;
    var wire = 0;
    for (final member in tgtMembers) {
      final result = _diffPayload(
        name: member.name,
        srcData: srcMembers[member.name],
        tgtData: member.data,
        evaluateZucchini: evaluateZucchini,
        fastCdcConfig: fastCdcConfig,
        refsCdcThreshold: refsCdcThreshold,
        fetched: fetched,
      );
      reused += result.reusedBytes;
      wire += result.wireBytes;
    }
    accum.add(
      _PayloadDiff(
        kind: srcBytes == null ? _PayloadKind.added : _PayloadKind.modified,
        totalBytes: tgtBytes.length,
        reusedBytes: math.min(reused, tgtBytes.length),
        wireBytes: wire,
      ),
    );
    return true;
  }

  static Map<String, File> _listRelativeFiles(
    Directory dir,
    PathFilter? filter,
  ) {
    final files = <String, File>{};
    for (final entity in dir.listSync(recursive: true)) {
      if (entity is! File) continue;
      final rel = p.relative(entity.path, from: dir.path).replaceAll('\\', '/');
      if (filter != null && !filter.isAllowed(rel)) continue;
      files[rel] = entity;
    }
    return files;
  }

  /// Shared Normalized-CDC simulation (`ZucchiniRunner.splitBytes` + FastCDC +
  /// per-chunk Zstd wire size).
  /// Mirrors CI ingestion: refs of at most [refsCdcThreshold] bytes are stored
  /// as one whole blob rather than FastCDC chunks. A `null` [srcBytes] diffs a
  /// brand-new payload.
  static _NormalizedDiffStats? _tryNormalizedCdcDiff(
    Uint8List? srcBytes,
    Uint8List tgtBytes, {
    FastCdcConfig fastCdcConfig = const FastCdcConfig(),
    int refsCdcThreshold = kRefsCdcThresholdBytes,
    Set<String>? fetched,
  }) {
    if (!TriPathDispatcher.hasExecutableMagic(tgtBytes)) {
      return null;
    }
    try {
      final tgtSplit = ZucchiniRunner.splitBytes(tgtBytes);
      final tgtSkel = tgtSplit.skeletonBytes;
      final tgtRefs = tgtSplit.refsBytes;
      if (!tgtSplit.success || tgtSkel == null || tgtRefs == null) {
        return null;
      }
      var srcSkel = Uint8List(0);
      var srcRefs = Uint8List(0);
      if (srcBytes != null) {
        final srcSplit = ZucchiniRunner.splitBytes(srcBytes);
        if (!srcSplit.success ||
            srcSplit.skeletonBytes == null ||
            srcSplit.refsBytes == null) {
          return null;
        }
        srcSkel = srcSplit.skeletonBytes!;
        srcRefs = srcSplit.refsBytes!;
      }
      final sharedFetched = fetched ?? <String>{};
      return _NormalizedDiffStats(
        skeleton: _computeCdcDiff(
          srcSkel,
          tgtSkel,
          fastCdcConfig: fastCdcConfig,
          fetched: sharedFetched,
        ),
        refs: tgtRefs.length > refsCdcThreshold
            ? _computeCdcDiff(
                srcRefs,
                tgtRefs,
                fastCdcConfig: fastCdcConfig,
                fetched: sharedFetched,
              )
            : _computeWholeBlobDiff(srcRefs, tgtRefs, fetched: sharedFetched),
      );
    } catch (_) {
      return null;
    }
  }

  /// Diff of a payload stored as one whole compressed blob: fully reused when
  /// byte-identical, otherwise downloaded in full.
  static _ChunkDiffStats _computeWholeBlobDiff(
    Uint8List srcBytes,
    Uint8List tgtBytes, {
    required Set<String> fetched,
  }) {
    final hex = xxh3_128(tgtBytes).toHex();
    final reused =
        srcBytes.length == tgtBytes.length && xxh3_128(srcBytes).toHex() == hex;
    final charge = !reused && tgtBytes.isNotEmpty && fetched.add(hex);
    return _ChunkDiffStats(
      totalBytes: tgtBytes.length,
      totalChunks: tgtBytes.isEmpty ? 0 : 1,
      reusedBytes: reused ? tgtBytes.length : 0,
      reusedCount: reused ? 1 : 0,
      missedCount: reused || tgtBytes.isEmpty ? 0 : 1,
      wireBytes: charge
          ? TriPathDispatcher.compressZstd(
              tgtBytes,
              level: kWireZstdLevel,
            ).length
          : 0,
    );
  }

  static List<ChunkBoundary> _cdcBoundaries(
    Uint8List bytes,
    FastCdcConfig cfg, {
    bool isPdb = false,
  }) {
    if (bytes.isEmpty) return const [];
    if (isPdb && hasMsf70Magic(bytes)) {
      return FastCDC.computeMsfPageBoundaries(bytes, pageSize: cfg.pdbPageSize);
    }
    return FastCDC.computeBoundaries(
      bytes,
      minSize: cfg.minSize,
      avgSize: cfg.avgSize,
      maxSize: cfg.maxSize,
      maskS: cfg.maskS,
      maskL: cfg.maskL,
      gearSeed: cfg.gearSeed,
      shift: cfg.shift,
      gearTable: cfg.gearTable,
    );
  }

  /// Shared FastCDC chunking and missing-delta wire simulation.
  ///
  /// Each missing chunk is compressed on its own, as packfiles store chunks,
  /// and every unique chunk is charged once; chunks already present in
  /// [fetched] (downloaded for an earlier payload) are free.
  static _ChunkDiffStats _computeCdcDiff(
    Uint8List srcBytes,
    Uint8List tgtBytes, {
    FastCdcConfig fastCdcConfig = const FastCdcConfig(),
    bool isPdb = false,
    Set<String>? fetched,
  }) {
    final srcBoundaries = _cdcBoundaries(srcBytes, fastCdcConfig, isPdb: isPdb);
    final tgtBoundaries = _cdcBoundaries(tgtBytes, fastCdcConfig, isPdb: isPdb);

    final srcChunks = <String>{
      for (final b in srcBoundaries)
        xxh3_128(Uint8List.sublistView(srcBytes, b.$1, b.$2 + 1)).toHex(),
    };

    int reusedBytes = 0;
    int reusedCount = 0;
    int missedCount = 0;
    int wireBytes = 0;
    final charged = fetched ?? <String>{};

    for (final b in tgtBoundaries) {
      final slice = Uint8List.sublistView(tgtBytes, b.$1, b.$2 + 1);
      final hex = xxh3_128(slice).toHex();
      if (srcChunks.contains(hex)) {
        reusedBytes += slice.length;
        reusedCount++;
        continue;
      }
      missedCount++;
      if (charged.add(hex)) {
        wireBytes += TriPathDispatcher.compressZstd(
          slice,
          level: kWireZstdLevel,
        ).length;
      }
    }

    return _ChunkDiffStats(
      totalBytes: tgtBytes.length,
      totalChunks: tgtBoundaries.length,
      reusedBytes: reusedBytes,
      reusedCount: reusedCount,
      missedCount: missedCount,
      wireBytes: wireBytes,
    );
  }

  static String _formatMb(int bytes) =>
      (bytes / (1024 * 1024)).toStringAsFixed(2);

  static double _savingsPct(int wireBytes, int totalBytes) =>
      100.0 - (totalBytes == 0 ? 0.0 : (wireBytes / totalBytes) * 100.0);
}

class _ChunkDiffStats {
  final int totalBytes;
  final int totalChunks;
  final int reusedBytes;
  final int reusedCount;
  final int missedCount;
  final int wireBytes;

  const _ChunkDiffStats({
    required this.totalBytes,
    required this.totalChunks,
    required this.reusedBytes,
    required this.reusedCount,
    required this.missedCount,
    required this.wireBytes,
  });

  int get missingBytes => totalBytes - reusedBytes;

  double get reusePct =>
      totalBytes == 0 ? 100.0 : (reusedBytes / totalBytes) * 100.0;
}

class _NormalizedDiffStats {
  final _ChunkDiffStats skeleton;
  final _ChunkDiffStats refs;

  const _NormalizedDiffStats({required this.skeleton, required this.refs});

  int get totalWireBytes => skeleton.wireBytes + refs.wireBytes;
  int get totalReusedBytes => skeleton.reusedBytes + refs.reusedBytes;
}

class _ArchiveDiffAccumulator {
  int totalTargetBytes = 0;
  int totalReusedBytes = 0;
  int identicalMembers = 0;
  int modifiedMembers = 0;
  int newMembers = 0;
  int estimatedWire = 0;

  void add(_PayloadDiff result) {
    totalTargetBytes += result.totalBytes;
    totalReusedBytes += result.reusedBytes;
    estimatedWire += result.wireBytes;
    switch (result.kind) {
      case _PayloadKind.identical:
        identicalMembers++;
      case _PayloadKind.modified:
        modifiedMembers++;
      case _PayloadKind.added:
        newMembers++;
    }
  }
}

enum _PayloadKind { identical, modified, added }

class _PayloadDiff {
  final _PayloadKind kind;
  final int totalBytes;
  final int reusedBytes;
  final int wireBytes;
  final _ChunkDiffStats? cdc;
  final _NormalizedDiffStats? normalized;

  const _PayloadDiff({
    required this.kind,
    required this.totalBytes,
    required this.reusedBytes,
    required this.wireBytes,
    this.cdc,
    this.normalized,
  });

  const _PayloadDiff.identical(int length)
    : this(
        kind: _PayloadKind.identical,
        totalBytes: length,
        reusedBytes: length,
        wireBytes: 0,
      );
}

class _ManifestComparison {
  final File srcFile;
  final File tgtFile;
  final ReleaseManifest m1;
  final ReleaseManifest m2;
  final Map<String, ManifestArtifact> mapA;
  final Map<String, ManifestArtifact> mapB;
  final List<String> addedPaths;
  final List<String> removedPaths;
  final List<String> identicalPaths;
  final List<String> modifiedPaths;
  final int addedBytes;
  final int removedBytes;
  final Set<String> chunksA;
  final Set<String> chunksB;
  final Map<String, int> dirSizesA;
  final Map<String, int> dirSizesB;

  late final Set<String> sharedChunks = chunksA.intersection(chunksB);
  late final Set<String> newChunks = chunksB.difference(chunksA);
  late final Set<String> removedChunks = chunksA.difference(chunksB);

  _ManifestComparison({
    required this.srcFile,
    required this.tgtFile,
    required this.m1,
    required this.m2,
    required this.mapA,
    required this.mapB,
    required this.addedPaths,
    required this.removedPaths,
    required this.identicalPaths,
    required this.modifiedPaths,
    required this.addedBytes,
    required this.removedBytes,
    required this.chunksA,
    required this.chunksB,
    required this.dirSizesA,
    required this.dirSizesB,
    required this.wire,
  });

  final _ManifestWireStats wire;

  bool get isSemanticallyIdentical =>
      identicalPaths.length == m1.artifacts.length &&
      m1.artifacts.length == m2.artifacts.length &&
      addedPaths.isEmpty &&
      removedPaths.isEmpty &&
      modifiedPaths.isEmpty;
}

class _ManifestWireStats {
  final int manifestWireBytes;
  final int coalesceGapThreshold;
  int newChunks = 0;
  int newChunkUncompressedBytes = 0;
  int newChunkWireBytes = 0;
  int chunksWithoutPackLength = 0;
  int newRefsBlobWireBytes = 0;
  int newBlobWireBytes = 0;
  int dictWireBytes = 0;
  int coalescedGapBytes = 0;
  int coalescedGapCount = 0;
  int httpRangeRequests = 0;

  _ManifestWireStats({
    required this.manifestWireBytes,
    required this.coalesceGapThreshold,
  });

  int get totalWireBytes =>
      newChunkWireBytes +
      newRefsBlobWireBytes +
      newBlobWireBytes +
      dictWireBytes +
      coalescedGapBytes +
      manifestWireBytes;

  Map<String, Object?> toJson() => {
    'newChunks': newChunks,
    'newChunkUncompressedBytes': newChunkUncompressedBytes,
    'newChunkWireBytes': newChunkWireBytes,
    'chunksWithoutPackLength': chunksWithoutPackLength,
    'newRefsBlobWireBytes': newRefsBlobWireBytes,
    'newBlobWireBytes': newBlobWireBytes,
    'dictWireBytes': dictWireBytes,
    'manifestWireBytes': manifestWireBytes,
    'coalesceGapThreshold': coalesceGapThreshold,
    'coalescedGapBytes': coalescedGapBytes,
    'coalescedGapCount': coalescedGapCount,
    'httpRangeRequests': httpRangeRequests,
    'totalWireBytes': totalWireBytes,
  };
}
