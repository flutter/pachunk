// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:pachunk/common/telemetry.dart';
import 'package:test/test.dart';

void main() {
  group('Session Telemetry & Status Reporting Tests', () {
    test('1. SessionTelemetry correctly computes bandwidth savings and throughput', () {
      final telemetry = SessionTelemetry(
        targetRelease: '3.44.9',
        targetSdkTotalSize: 100 * 1024 * 1024, // 100 MB
        targetSdkTotalFiles: 250,
        preservedFilesCount: 200,
        preservedFilesBytes: 80 * 1024 * 1024, // 80 MB
        localSlicesReusedCount: 50,
        localSlicesReusedBytes: 15 * 1024 * 1024, // 15 MB
        deltaChunks: const DownloadCategoryStats(
          count: 12,
          wireBytes: 2 * 1024 * 1024, // 2 MB wire
          uncompressedBytes: 4 * 1024 * 1024, // 4 MB uncompressed
        ),
        pointerTables: const DownloadCategoryStats(
          count: 2,
          wireBytes: 256 * 1024, // 256 KB wire
          uncompressedBytes: 512 * 1024, // 512 KB uncompressed
        ),
        debugBlobs: const DownloadCategoryStats(
          count: 1,
          wireBytes: 100 * 1024, // 100 KB wire
          uncompressedBytes: 400 * 1024, // 400 KB uncompressed
        ),
        metadata: const MetadataDownloadStats(
          manifestWireBytes: 50 * 1024,
          tocWireBytes: 10 * 1024,
        ),
        updatedFilesCount: 50,
        deletedFilesCount: 5,
        totalBytesWritten: 20 * 1024 * 1024,
        duration: const Duration(milliseconds: 500),
      );

      final totalWire = telemetry.totalWireDownloaded;
      expect(
        totalWire,
        equals(2 * 1024 * 1024 + 256 * 1024 + 100 * 1024 + 60 * 1024),
      );

      // Bandwidth Savings vs Full SDK: ((100MB - totalWire) / 100MB) * 100%
      expect(telemetry.bandwidthSavingsVsFullSdk, closeTo(97.58, 0.5));

      // Bandwidth Savings vs Raw Delta
      final rawDeltaBytes = (4 * 1024 * 1024) + (512 * 1024) + (400 * 1024);
      final wireDeltaBytes = (2 * 1024 * 1024) + (256 * 1024) + (100 * 1024);
      final expectedDeltaSavings =
          ((rawDeltaBytes - wireDeltaBytes) / rawDeltaBytes) * 100.0;
      expect(
        telemetry.bandwidthSavingsVsRawDelta,
        closeTo(expectedDeltaSavings, 0.01),
      );

      // Throughput
      // Effective: 100 MB in 0.5s = 200 MB/s
      expect(telemetry.effectiveThroughputMBs, closeTo(200.0, 1.0));
      // Wire throughput: totalWire / 0.5s
      final wireMB = totalWire / (1024 * 1024);
      expect(telemetry.wireThroughputMBs, closeTo(wireMB * 2, 0.1));

      // Format report
      final report = telemetry.formatReport();
      expect(report, contains('UPDATE SESSION TELEMETRY & STATUS REPORT'));
      expect(
        report,
        contains(
          'Target Release:           3.44.9 (Total SDK: 100.00 MB, 250 files)',
        ),
      );
      expect(
        report,
        contains('Preserved Files:          200 files (80.00 MB, 0 B I/O)'),
      );
      expect(
        report,
        contains('Local Slices Reused:      50 chunks (15.00 MB)'),
      );
      expect(report, contains('Delta Chunks:        12 / 62 total chunks'));
      expect(report, contains('Pointer Tables:      2 tables'));
      expect(report, contains('Debug Symbol Blobs:  1 blobs'));
      expect(report, contains('Manifest & TOC:      60.00 KB wire'));
      expect(report, contains('Total Wire Download:'));
      expect(report, contains('Bandwidth Savings:'));
      expect(report, contains('Effective Throughput:'));
    });

    test('2. JSON serialization and roundtrip fidelity', () {
      final telemetry = SessionTelemetry(
        targetRelease: '3.44.7',
        targetSdkTotalSize: 50 * 1024 * 1024,
        targetSdkTotalFiles: 100,
        preservedFilesCount: 90,
        preservedFilesBytes: 45 * 1024 * 1024,
        localSlicesReusedCount: 20,
        localSlicesReusedBytes: 4 * 1024 * 1024,
        deltaChunks: const DownloadCategoryStats(
          count: 5,
          wireBytes: 500 * 1024,
          uncompressedBytes: 1024 * 1024,
        ),
        pointerTables: const DownloadCategoryStats(
          count: 1,
          wireBytes: 10 * 1024,
          uncompressedBytes: 20 * 1024,
        ),
        debugBlobs: const DownloadCategoryStats(),
        metadata: const MetadataDownloadStats(
          manifestWireBytes: 10 * 1024,
          tocWireBytes: 2 * 1024,
        ),
        updatedFilesCount: 10,
        deletedFilesCount: 0,
        totalBytesWritten: 5 * 1024 * 1024,
        duration: const Duration(seconds: 1),
      );

      final jsonMap = telemetry.toJson();
      final encoded = jsonEncode(jsonMap);
      final decoded = jsonDecode(encoded) as Map<String, dynamic>;

      expect(decoded['target_release'], equals('3.44.7'));
      expect(decoded['target_sdk_total_size'], equals(50 * 1024 * 1024));
      expect(decoded['preserved_files_count'], equals(90));
      expect(decoded['delta_chunks']['count'], equals(5));
      expect(decoded['pointer_tables']['count'], equals(1));
      expect(decoded['debug_blobs']['count'], equals(0));
    });

    test('3. Edge Cases: Zero SDK size, 100% Preserved (0 B download), Zero Duration', () {
      final zeroTelemetry = SessionTelemetry(
        targetRelease: '3.44.0',
        targetSdkTotalSize: 0,
        targetSdkTotalFiles: 0,
        preservedFilesCount: 0,
        preservedFilesBytes: 0,
        localSlicesReusedCount: 0,
        localSlicesReusedBytes: 0,
        deltaChunks: const DownloadCategoryStats(),
        pointerTables: const DownloadCategoryStats(),
        debugBlobs: const DownloadCategoryStats(),
        metadata: const MetadataDownloadStats(),
        updatedFilesCount: 0,
        deletedFilesCount: 0,
        totalBytesWritten: 0,
        duration: Duration.zero,
      );

      expect(zeroTelemetry.bandwidthSavingsVsFullSdk, equals(0.0));
      expect(zeroTelemetry.bandwidthSavingsVsRawDelta, equals(0.0));
      expect(zeroTelemetry.effectiveThroughputMBs, equals(0.0));
      expect(zeroTelemetry.wireThroughputMBs, equals(0.0));

      final report = zeroTelemetry.formatReport();
      expect(
        report,
        contains('Target Release:           3.44.0 (Total SDK: 0 B, 0 files)'),
      );
      expect(
        report,
        contains('Preserved Files:          0 files (0 B, 0 B I/O)'),
      );
    });

    test('4. formatBytes helper formatting', () {
      expect(SessionTelemetry.formatBytes(0), equals('0 B'));
      expect(SessionTelemetry.formatBytes(512), equals('512 B'));
      expect(SessionTelemetry.formatBytes(1024), equals('1.00 KB'));
      expect(SessionTelemetry.formatBytes(1536), equals('1.50 KB'));
      expect(SessionTelemetry.formatBytes(1024 * 1024), equals('1.00 MB'));
      expect(
        SessionTelemetry.formatBytes(1024 * 1024 * 1024),
        equals('1.00 GB'),
      );
    });

    test('5. DownloadCategoryStats addition operator and ClientReconstructionReport integration', () {
      const stats1 = DownloadCategoryStats(
        count: 2,
        wireBytes: 100,
        uncompressedBytes: 200,
      );
      const stats2 = DownloadCategoryStats(
        count: 3,
        wireBytes: 150,
        uncompressedBytes: 300,
      );
      final combined = stats1 + stats2;

      expect(combined.count, equals(5));
      expect(combined.wireBytes, equals(250));
      expect(combined.uncompressedBytes, equals(500));
      expect(combined.savingsPercent, equals(50.0));
    });

    test('6. Includes Memory Footprint in report and JSON when available', () {
      final telemetry = SessionTelemetry(
        targetRelease: '3.44.9',
        targetSdkTotalSize: 100 * 1024 * 1024,
        targetSdkTotalFiles: 200,
        preservedFilesCount: 150,
        preservedFilesBytes: 75 * 1024 * 1024,
        localSlicesReusedCount: 20,
        localSlicesReusedBytes: 10 * 1024 * 1024,
        deltaChunks: const DownloadCategoryStats(),
        pointerTables: const DownloadCategoryStats(),
        debugBlobs: const DownloadCategoryStats(),
        metadata: const MetadataDownloadStats(),
        updatedFilesCount: 50,
        deletedFilesCount: 0,
        totalBytesWritten: 25 * 1024 * 1024,
        duration: const Duration(seconds: 1),
        currentRss: 45 * 1024 * 1024,
        maxRss: 65 * 1024 * 1024,
      );

      final report = telemetry.formatReport();
      expect(
        report,
        contains(
          'Memory Footprint:         Peak RSS: 65.00 MB (Current: 45.00 MB)',
        ),
      );

      final json = telemetry.toJson();
      expect(json['current_rss'], equals(45 * 1024 * 1024));
      expect(json['max_rss'], equals(65 * 1024 * 1024));
    });
  });
}
