import 'dart:io';

import 'upstream_artifact_sizer.dart';

export 'upstream_artifact_sizer.dart'
    show
        SourcePackageResolver,
        TriggeredPackageDownload,
        UpstreamArtifactSizer,
        UpstreamComparisonStats,
        UpstreamDownloadArtifact;

/// Category of an artifact or chunk payload in the Tri-Path delivery model.
enum ChunkCategory { deltaChunk, pointerTable, debugBlob, other }

/// Statistics for a specific download category (wire vs uncompressed).
class DownloadCategoryStats {
  final int count;
  final int wireBytes;
  final int uncompressedBytes;

  const DownloadCategoryStats({
    this.count = 0,
    this.wireBytes = 0,
    this.uncompressedBytes = 0,
  });

  double get savingsPercent => uncompressedBytes > 0
      ? ((uncompressedBytes - wireBytes) / uncompressedBytes) * 100.0
      : 0.0;

  DownloadCategoryStats operator +(DownloadCategoryStats other) {
    return DownloadCategoryStats(
      count: count + other.count,
      wireBytes: wireBytes + other.wireBytes,
      uncompressedBytes: uncompressedBytes + other.uncompressedBytes,
    );
  }

  Map<String, dynamic> toJson() => {
    'count': count,
    'wire_bytes': wireBytes,
    'uncompressed_bytes': uncompressedBytes,
    'savings_percent': savingsPercent,
  };
}

/// Metadata size stats (Manifest DB/FlatBuffer and Packfile Table of Contents).
class MetadataDownloadStats {
  final int manifestWireBytes;
  final int tocWireBytes;

  const MetadataDownloadStats({
    this.manifestWireBytes = 0,
    this.tocWireBytes = 0,
  });

  int get totalWireBytes => manifestWireBytes + tocWireBytes;

  Map<String, dynamic> toJson() => {
    'manifest_wire_bytes': manifestWireBytes,
    'toc_wire_bytes': tocWireBytes,
    'total_wire_bytes': totalWireBytes,
  };
}

/// Formatted session status and comprehensive telemetry metrics for update operations.
class SessionTelemetry {
  final String? sourceRelease;
  final String targetRelease;
  final int targetSdkTotalSize;
  final int targetSdkTotalFiles;
  final int? targetSdkTotalChunks;

  final int preservedFilesCount;
  final int preservedFilesBytes;

  final int localSlicesReusedCount;
  final int localSlicesReusedBytes;

  final DownloadCategoryStats deltaChunks;
  final DownloadCategoryStats pointerTables;
  final DownloadCategoryStats debugBlobs;
  final MetadataDownloadStats metadata;

  final int updatedFilesCount;
  final int deletedFilesCount;
  final int totalBytesWritten;

  final Duration duration;

  final int? currentRss;
  final int? maxRss;

  /// Actual upstream download size comparison obtained via HTTP `HEAD` requests
  /// against `storage.googleapis.com/flutter_infra_release/flutter/<engineRevision>/...`.
  final UpstreamComparisonStats? upstreamComparison;

  const SessionTelemetry({
    this.sourceRelease,
    required this.targetRelease,
    required this.targetSdkTotalSize,
    required this.targetSdkTotalFiles,
    this.targetSdkTotalChunks,
    required this.preservedFilesCount,
    required this.preservedFilesBytes,
    required this.localSlicesReusedCount,
    required this.localSlicesReusedBytes,
    required this.deltaChunks,
    required this.pointerTables,
    required this.debugBlobs,
    required this.metadata,
    required this.updatedFilesCount,
    required this.deletedFilesCount,
    required this.totalBytesWritten,
    required this.duration,
    this.currentRss,
    this.maxRss,
    this.upstreamComparison,
  });

  int get totalWireDownloaded =>
      deltaChunks.wireBytes +
      pointerTables.wireBytes +
      debugBlobs.wireBytes +
      metadata.totalWireBytes;

  int get totalUncompressedPayload =>
      deltaChunks.uncompressedBytes +
      pointerTables.uncompressedBytes +
      debugBlobs.uncompressedBytes;

  int get equivalentUncompressedSaved =>
      (targetSdkTotalSize > totalWireDownloaded)
      ? targetSdkTotalSize - totalWireDownloaded
      : 0;

  double get bandwidthSavingsVsFullSdk => targetSdkTotalSize > 0
      ? ((targetSdkTotalSize - totalWireDownloaded) / targetSdkTotalSize) *
            100.0
      : 0.0;

  double get bandwidthSavingsVsRawDelta => totalUncompressedPayload > 0
      ? ((totalUncompressedPayload -
                    (deltaChunks.wireBytes +
                        pointerTables.wireBytes +
                        debugBlobs.wireBytes)) /
                totalUncompressedPayload) *
            100.0
      : 0.0;

  /// Bandwidth savings compared to standard `flutter precache` (`bin/cache/downloads` zips).
  double? get bandwidthSavingsVsPrecache {
    final precacheBytes = upstreamComparison?.precacheWireBytes ?? 0;
    if (precacheBytes <= 0) return null;
    return ((precacheBytes - totalWireDownloaded) / precacheBytes) * 100.0;
  }

  /// Bandwidth savings compared to standard `flutter upgrade` (`update_dart_sdk` + `flutter precache`).
  double? get bandwidthSavingsVsStandardUpgrade {
    final stdBytes = upstreamComparison?.totalStandardUpgradeWireBytes ?? 0;
    if (stdBytes <= 0) return null;
    return ((stdBytes - totalWireDownloaded) / stdBytes) * 100.0;
  }

  double get effectiveThroughputMBs {
    final secs = duration.inMicroseconds / 1000000.0;
    if (secs <= 0) return 0.0;
    return (targetSdkTotalSize / (1024 * 1024)) / secs;
  }

  double get wireThroughputMBs {
    final secs = duration.inMicroseconds / 1000000.0;
    if (secs <= 0) return 0.0;
    return (totalWireDownloaded / (1024 * 1024)) / secs;
  }

  static String formatBytes(int bytes) =>
      UpstreamArtifactSizer.formatBinarySize(
        bytes,
        suffixes: const ['B', 'KB', 'MB', 'GB', 'TB'],
      );

  bool get _hasUpstreamPrecache =>
      upstreamComparison != null && upstreamComparison!.precacheWireBytes > 0;

  String get _transitionLabel {
    final effectiveSrc = sourceRelease ?? upstreamComparison?.sourceRelease;
    if (effectiveSrc != null && effectiveSrc.isNotEmpty) {
      return '$effectiveSrc -> $targetRelease';
    }
    return targetRelease;
  }

  /// Formats the telemetry report matching the "Proposed Session Status & Telemetry Output" specification,
  /// including HTTP `HEAD` upstream download comparison and the 3-pillar value summary.
  String formatReport() {
    final sb = StringBuffer();
    final transitionStr = _transitionLabel;
    _writeHeaderAndNetwork(sb, transitionStr);
    if (_hasUpstreamPrecache) {
      _writeUpstreamComparison(sb, upstreamComparison!);
    }
    _writeBandwidthSummary(sb);
    _writeCapabilitiesSummary(sb, transitionStr);
    _writeFooterStats(sb);
    return sb.toString();
  }

  void _writeHeaderAndNetwork(StringBuffer sb, String transitionStr) {
    sb.writeln(
      '================================================================================',
    );
    sb.writeln('                    UPDATE SESSION TELEMETRY & STATUS REPORT');
    sb.writeln(
      '================================================================================',
    );
    sb.writeln(
      'Target Release:           $transitionStr (Total SDK: ${formatBytes(targetSdkTotalSize)}, $targetSdkTotalFiles files)',
    );
    sb.writeln(
      'Preserved Files:          $preservedFilesCount files (${formatBytes(preservedFilesBytes)}, 0 B I/O)',
    );
    sb.writeln(
      'Local Slices Reused:      $localSlicesReusedCount chunks (${formatBytes(localSlicesReusedBytes)})',
    );
    sb.writeln('');
    sb.writeln('Network Download Breakdown:');
    final totalChunksCount =
        targetSdkTotalChunks ?? (deltaChunks.count + localSlicesReusedCount);
    sb.writeln(
      '  ├─ Delta Chunks:        ${deltaChunks.count} / $totalChunksCount total chunks (${formatBytes(deltaChunks.wireBytes)} wire / ${formatBytes(deltaChunks.uncompressedBytes)} uncompressed)',
    );
    sb.writeln(
      '  ├─ Pointer Tables:      ${pointerTables.count} tables (${formatBytes(pointerTables.wireBytes)} wire / ${formatBytes(pointerTables.uncompressedBytes)} uncompressed)',
    );
    sb.writeln(
      '  ├─ Debug Symbol Blobs:  ${debugBlobs.count} blobs (${formatBytes(debugBlobs.wireBytes)} wire / ${formatBytes(debugBlobs.uncompressedBytes)} uncompressed)',
    );
    sb.writeln(
      '  └─ Manifest & TOC:      ${formatBytes(metadata.totalWireBytes)} wire (Manifest: ${formatBytes(metadata.manifestWireBytes)}, TOC: ${formatBytes(metadata.tocWireBytes)})',
    );
  }

  void _writeUpstreamComparison(StringBuffer sb, UpstreamComparisonStats up) {
    final rev = up.targetEngineRevision;
    final engineLabel = (rev != null && rev.length >= 8)
        ? rev.substring(0, 8)
        : (rev ?? 'unknown');
    sb.writeln('');
    sb.writeln(
      'Upstream Artifact Download Comparison (HTTP HEAD on $engineLabel, ${up.hostOs}-${up.hostArch}):',
    );
    final entries = up.categoryBreakdown.entries.toList();
    for (int i = 0; i < entries.length; i++) {
      final e = entries[i];
      final decMb = UpstreamArtifactSizer.formatDecimalMB(e.value.wireBytes);
      final noun = e.value.count == 1 ? 'archive' : 'archives';
      sb.writeln(
        '  ├─ [${i + 1}/${entries.length}] ${e.key.padRight(34)} '
        '${formatBytes(e.value.wireBytes)} ($decMb, ${e.value.count} $noun)',
      );
    }
    final precacheDecMb = UpstreamArtifactSizer.formatDecimalMB(
      up.precacheWireBytes,
    );
    sb.writeln(
      '  ├─ flutter precache Total (downloads):   '
      '${formatBytes(up.precacheWireBytes)} ($precacheDecMb)',
    );
    if (up.dartSdkWireBytes > 0) {
      final dartDecMb = UpstreamArtifactSizer.formatDecimalMB(
        up.dartSdkWireBytes,
      );
      final totalDecMb = UpstreamArtifactSizer.formatDecimalMB(
        up.totalStandardUpgradeWireBytes,
      );
      sb.writeln(
        '  ├─ update_dart_sdk (dart-sdk zip):       '
        '${formatBytes(up.dartSdkWireBytes)} ($dartDecMb)',
      );
      sb.writeln(
        '  └─ Standard Upgrade Total (Precache+SDK):'
        ' ${formatBytes(up.totalStandardUpgradeWireBytes)} ($totalDecMb)',
      );
    }
    if (up.triggeredPackages.isNotEmpty) {
      _writeTriggeredPackages(sb, up);
    }
  }

  void _writeTriggeredPackages(StringBuffer sb, UpstreamComparisonStats up) {
    final trigList = up.triggeredPackages;
    final trigTotalBytes = up.triggeredPackagesWireBytes;
    final trigDecMb = UpstreamArtifactSizer.formatDecimalMB(trigTotalBytes);
    final effUpdatedCount = updatedFilesCount > 0
        ? updatedFilesCount
        : up.updatedPackageFilesCount;
    final savedVsTrig = trigTotalBytes > totalWireDownloaded
        ? trigTotalBytes - totalWireDownloaded
        : 0;
    final savedPct = trigTotalBytes > 0
        ? ((savedVsTrig / trigTotalBytes) * 100.0).toStringAsFixed(2)
        : '0.00';

    final filesWord = effUpdatedCount == 1 ? 'file' : 'files';
    final pkgsWord = trigList.length == 1 ? 'package' : 'packages';
    sb.writeln('');
    sb.writeln(
      'Package-Level Upgrade Attribution (from Packfile Header & File Provenance):',
    );
    sb.writeln(
      '  For $effUpdatedCount $filesWord that were updated, you would have had to download '
      '${trigList.length} $pkgsWord (${formatBytes(trigTotalBytes)} / $trigDecMb):',
    );
    for (int i = 0; i < trigList.length; i++) {
      final pkg = trigList[i];
      final prefix = (i == trigList.length - 1) ? '└─' : '├─';
      final pDecMb = UpstreamArtifactSizer.formatDecimalMB(pkg.wireBytes);
      final uWord = pkg.updatedFilesCount == 1 ? 'file' : 'files';
      sb.writeln(
        '    $prefix ${pkg.packageName.padRight(36)} '
        '${formatBytes(pkg.wireBytes).padLeft(10)} ($pDecMb)  '
        '[${pkg.updatedFilesCount} $uWord updated]',
      );
    }
    sb.writeln(
      '  Actual pachunk download: ${formatBytes(totalWireDownloaded)} — '
      'saving ${formatBytes(savedVsTrig)} (${UpstreamArtifactSizer.formatDecimalMB(savedVsTrig)} / $savedPct% saved)!',
    );
  }

  void _writeBandwidthSummary(StringBuffer sb) {
    sb.writeln('');
    final wireBaseline = _hasUpstreamPrecache
        ? '${formatBytes(upstreamComparison!.precacheWireBytes)} flutter precache (${formatBytes(upstreamComparison!.totalStandardUpgradeWireBytes)} incl. Dart SDK)'
        : '${formatBytes(targetSdkTotalSize)} Full SDK';
    sb.writeln(
      'Total Wire Download:      ${formatBytes(totalWireDownloaded)} (Compressed) vs $wireBaseline',
    );
    sb.writeln(
      'Equivalent Data Saved:    ${formatBytes(equivalentUncompressedSaved)}',
    );
    if (bandwidthSavingsVsPrecache != null) {
      final vsPrecache = bandwidthSavingsVsPrecache!.toStringAsFixed(2);
      final vsStd =
          bandwidthSavingsVsStandardUpgrade?.toStringAsFixed(2) ?? vsPrecache;
      final ratioPrecache = totalWireDownloaded > 0
          ? '${(upstreamComparison!.precacheWireBytes / totalWireDownloaded).toStringAsFixed(1)}x smaller'
          : '0 B wire';
      sb.writeln(
        'Bandwidth Savings:        $vsPrecache% vs flutter precache ($ratioPrecache) | $vsStd% vs Precache+DartSDK | ${bandwidthSavingsVsFullSdk.toStringAsFixed(2)}% vs Full SDK',
      );
    } else {
      sb.writeln(
        'Bandwidth Savings:        ${bandwidthSavingsVsFullSdk.toStringAsFixed(2)}% vs Full SDK (${bandwidthSavingsVsRawDelta.toStringAsFixed(2)}% vs Raw Delta)',
      );
    }
  }

  int _resolveStandardHostInstallBytes() {
    final up = upstreamComparison;
    if (up == null) return targetSdkTotalSize;
    if (up.standardHostInstallUncompressedBytes > targetSdkTotalSize) {
      return up.standardHostInstallUncompressedBytes;
    }
    if (up.fullManifestUncompressedBytes > targetSdkTotalSize) {
      return up.fullManifestUncompressedBytes;
    }
    return targetSdkTotalSize;
  }

  void _writeCapabilitiesSummary(StringBuffer sb, String transitionStr) {
    sb.writeln('');
    sb.writeln('Key Capabilities Summary:');
    final stdHostSize = _resolveStandardHostInstallBytes();
    if (stdHostSize > targetSdkTotalSize && stdHostSize > 0) {
      final diskSavingsPct =
          ((stdHostSize - targetSdkTotalSize) / stdHostSize * 100.0)
              .toStringAsFixed(1);
      sb.writeln(
        '  1. Smaller On-Disk Install:  ${formatBytes(targetSdkTotalSize)} installed vs ${formatBytes(stdHostSize)} standard install ($diskSavingsPct% smaller on disk)',
      );
    } else {
      sb.writeln(
        '  1. Smaller On-Disk Install:  ${formatBytes(targetSdkTotalSize)} installed ($targetSdkTotalFiles files)',
      );
    }
    final upgradeBaseline = _hasUpstreamPrecache
        ? '${formatBytes(upstreamComparison!.precacheWireBytes)} precache / ${formatBytes(upstreamComparison!.totalStandardUpgradeWireBytes)} full upgrade'
        : '${formatBytes(targetSdkTotalSize)} uncompressed SDK';
    sb.writeln(
      '  2. Smaller Upgrade Download: ${formatBytes(totalWireDownloaded)} wire vs $upgradeBaseline',
    );
    sb.writeln(
      '  3. Bidirectional Mobility:   $transitionStr (Supports arbitrary N -> N+1 -> N-2 version transitions)',
    );
  }

  void _writeFooterStats(StringBuffer sb) {
    sb.writeln('');
    sb.writeln('Net Duration:             ${duration.inMilliseconds} ms');
    sb.writeln(
      'Effective Throughput:     ${effectiveThroughputMBs.toStringAsFixed(2)} MB/s (Wire Rate: ${wireThroughputMBs.toStringAsFixed(2)} MB/s)',
    );
    final effMaxRss = maxRss ?? _safeMaxRss();
    final effCurRss = currentRss ?? _safeCurrentRss();
    if (effMaxRss > 0) {
      sb.writeln(
        'Memory Footprint:         Peak RSS: ${formatBytes(effMaxRss)} (Current: ${formatBytes(effCurRss)})',
      );
    }
    sb.write(
      '================================================================================',
    );
  }

  static int _safeCurrentRss() {
    try {
      return ProcessInfo.currentRss;
    } catch (_) {
      return 0;
    }
  }

  static int _safeMaxRss() {
    try {
      return ProcessInfo.maxRss;
    } catch (_) {
      return 0;
    }
  }

  Map<String, dynamic> toJson() {
    final effMaxRss = maxRss ?? _safeMaxRss();
    final effCurRss = currentRss ?? _safeCurrentRss();
    return {
      if (sourceRelease != null) 'source_release': sourceRelease,
      'target_release': targetRelease,
      'target_sdk_total_size': targetSdkTotalSize,
      'target_sdk_total_files': targetSdkTotalFiles,
      'preserved_files_count': preservedFilesCount,
      'preserved_files_bytes': preservedFilesBytes,
      'local_slices_reused_count': localSlicesReusedCount,
      'local_slices_reused_bytes': localSlicesReusedBytes,
      'delta_chunks': deltaChunks.toJson(),
      'pointer_tables': pointerTables.toJson(),
      'debug_blobs': debugBlobs.toJson(),
      'metadata': metadata.toJson(),
      'updated_files_count': updatedFilesCount,
      'deleted_files_count': deletedFilesCount,
      'total_bytes_written': totalBytesWritten,
      'total_wire_downloaded': totalWireDownloaded,
      'equivalent_uncompressed_saved': equivalentUncompressedSaved,
      'bandwidth_savings_vs_full_sdk': bandwidthSavingsVsFullSdk,
      'bandwidth_savings_vs_raw_delta': bandwidthSavingsVsRawDelta,
      if (bandwidthSavingsVsPrecache != null)
        'bandwidth_savings_vs_precache': bandwidthSavingsVsPrecache,
      if (bandwidthSavingsVsStandardUpgrade != null)
        'bandwidth_savings_vs_standard_upgrade':
            bandwidthSavingsVsStandardUpgrade,
      if (upstreamComparison != null)
        'upstream_comparison': upstreamComparison!.toJson(),
      'duration_ms': duration.inMilliseconds,
      'effective_throughput_mb_s': effectiveThroughputMBs,
      'wire_throughput_mb_s': wireThroughputMBs,
      'current_rss': effCurRss,
      'max_rss': effMaxRss,
    };
  }

  @override
  String toString() => formatReport();
}
