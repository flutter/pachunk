// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/telemetry.dart';
import 'package:pachunk/manifest_model.dart';

void main() {
  group('UpstreamArtifactSizer, Packfile PKGT Header & Package Provenance', () {
    test('builds complete precache catalog for linux-x64 matching 26 precache archives + 1 dart-sdk archive', () {
      final catalog = UpstreamArtifactSizer.buildArtifactCatalog(
        hostOs: 'linux',
        hostArch: 'x64',
      );
      final linuxPrecache = catalog
          .where(
            (a) =>
                a.matchesDefaultPrecacheForHost('linux', 'x64') &&
                a.isPrecacheArtifact,
          )
          .toList();
      final linuxDartSdk = catalog
          .where(
            (a) =>
                a.matchesDefaultPrecacheForHost('linux', 'x64') &&
                !a.isPrecacheArtifact,
          )
          .toList();

      // 6 Android SDK + 10 Android Internal + 1 Web SDK + 5 Flutter SDK + 3 Linux SDK + 1 Font Subset = 26
      expect(linuxPrecache.length, equals(26));
      expect(linuxDartSdk.length, equals(1));
      expect(linuxDartSdk.first.urlPath, equals('dart-sdk-linux-x64.zip'));
    });

    test('embeds SourcePackageEntry PKGT table in FPAC Packfile header with < 1 KB overhead', () {
      final catalog = UpstreamArtifactSizer.buildArtifactCatalog();
      final packages = catalog
          .map(
            (c) => SourcePackageEntry(
              name: c.urlPath,
              wireBytes: 25 * 1024 * 1024,
            ),
          )
          .toList();

      final writerWithoutPkgs = PackfileWriter();
      writerWithoutPkgs.addChunkByData(Uint8List.fromList([1, 2, 3, 4, 5, 6]));
      final bytesWithout = writerWithoutPkgs.toBytes();
      final headerWithout = PackfileReader.parseHeader(bytesWithout);

      final writerWithPkgs = PackfileWriter(sourcePackages: packages);
      writerWithPkgs.addChunkByData(Uint8List.fromList([1, 2, 3, 4, 5, 6]));
      final bytesWith = writerWithPkgs.toBytes();
      final headerWith = PackfileReader.parseHeader(bytesWith);

      expect(headerWith.sourcePackages.length, equals(packages.length));
      expect(
        headerWith.sourcePackages.first.name,
        equals('dart-sdk-linux-x64.zip'),
      );
      expect(
        headerWith.sourcePackages.first.wireBytes,
        equals(25 * 1024 * 1024),
      );

      final compressedTocOverhead =
          headerWith.compressedTocSize - headerWithout.compressedTocSize;
      // Verify the entire 50+ archive table adds well under 1 KB (~600 bytes) to the compressed header
      expect(compressedTocOverhead, lessThan(1024));
    });

    test(
      'probes mock HTTP server via HEAD requests and records content-length',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((HttpRequest req) async {
          expect(req.method, equals('HEAD'));
          if (req.uri.path.endsWith('dart-sdk-linux-x64.zip')) {
            req.response.contentLength = 233130541;
          } else if (req.uri.path.endsWith('android-arm64/artifacts.zip')) {
            req.response.contentLength = 179700000;
          } else {
            req.response.contentLength = 2500000;
          }
          await req.response.close();
        });

        const fakeSha = '1111111111111111111111111111111111111111';
        final baseUrl = 'http://127.0.0.1:${server.port}';
        final probed = await UpstreamArtifactSizer.probeEngineArtifacts(
          engineRevision: fakeSha,
          hostOs: 'linux',
          hostArch: 'x64',
          storageBaseUrl: baseUrl,
        );

        final dartSdk = probed.firstWhere(
          (a) => a.urlPath == 'dart-sdk-linux-x64.zip',
        );
        expect(dartSdk.wireBytes, equals(233130541));

        final arm64 = probed.firstWhere(
          (a) => a.urlPath == 'android-arm64/artifacts.zip',
        );
        expect(arm64.wireBytes, equals(179700000));
      },
    );

    test('round-trips engineRevision, upstreamArtifacts, and per-file sourcePackageIndex through ManifestFlatBuffer', () {
      const sha = '0cd610717bde95fd88343c64f81c11ba4e5c0010';
      const upstream = [
        UpstreamDownloadArtifact(
          category: 'Android Internal Build Artifacts',
          name: 'android-arm64',
          urlPath: 'android-arm64/artifacts.zip',
          component: 'android',
          subComponent: 'maven',
          targetAbi: 'arm64',
          buildMode: 'debug',
          wireBytes: 179700000,
        ),
        UpstreamDownloadArtifact(
          category: 'Dart SDK',
          name: 'dart-sdk-linux-x64',
          urlPath: 'dart-sdk-linux-x64.zip',
          component: 'universal',
          subComponent: 'dart_sdk',
          hostOs: 'linux',
          hostArch: 'x64',
          isPrecacheArtifact: false,
          wireBytes: 233130541,
        ),
      ];

      final rawArtifacts = [
        ManifestArtifact(
          path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
          routingType: 'archive',
          finalSize: 15000000,
          finalHash: 'sha256:jar',
          component: 'android',
        ),
        ManifestArtifact(
          path: 'bin/cache/dart-sdk/bin/dart',
          routingType: 'normalized_cdc',
          finalSize: 5000000,
          finalHash: 'sha256:dart',
          component: 'universal',
          hostOs: 'linux',
          hostArch: 'x64',
        ),
        ManifestArtifact(
          path: 'packages/flutter/lib/material.dart',
          routingType: 'cdc',
          finalSize: 2048,
          finalHash: 'sha256:mat',
          component: 'universal',
        ),
      ];

      final indexedArtifacts = SourcePackageResolver.assignSourcePackageIndices(
        rawArtifacts,
        upstream,
      );
      expect(indexedArtifacts[0].sourcePackageIndex, equals(0));
      expect(indexedArtifacts[1].sourcePackageIndex, equals(1));
      expect(indexedArtifacts[2].sourcePackageIndex, isNull);

      final manifest = ReleaseManifest(
        releaseId: '3.47.5',
        totalUncompressedSize: 2000000000,
        engineRevision: sha,
        upstreamArtifacts: upstream,
        artifacts: indexedArtifacts,
      );

      final bytes = ManifestFlatBuffer.serialize(manifest);
      final decoded = ManifestFlatBuffer.deserialize(bytes);

      expect(decoded.engineRevision, equals(sha));
      expect(decoded.upstreamArtifacts, isNotNull);
      expect(decoded.upstreamArtifacts!.length, equals(2));
      expect(decoded.artifacts[0].sourcePackageIndex, equals(0));
      expect(decoded.artifacts[1].sourcePackageIndex, equals(1));
      expect(decoded.artifacts[2].sourcePackageIndex, isNull);
    });

    test('SessionTelemetry formats per-update package attribution ("For X files that were updated, you would have had to download...")', () async {
      const upstream = [
        UpstreamDownloadArtifact(
          category: 'Android Internal Build Artifacts',
          name: 'android-arm64',
          urlPath: 'android-arm64/artifacts.zip',
          component: 'android',
          subComponent: 'maven',
          targetAbi: 'arm64',
          buildMode: 'debug',
          wireBytes: 179700000,
        ),
        UpstreamDownloadArtifact(
          category: 'Flutter SDK',
          name: 'linux-x64',
          urlPath: 'linux-x64/artifacts.zip',
          component: 'universal',
          subComponent: 'core',
          hostOs: 'linux',
          hostArch: 'x64',
          wireBytes: 28706681,
        ),
        UpstreamDownloadArtifact(
          category: 'Dart SDK',
          name: 'dart-sdk-linux-x64',
          urlPath: 'dart-sdk-linux-x64.zip',
          component: 'universal',
          subComponent: 'dart_sdk',
          hostOs: 'linux',
          hostArch: 'x64',
          isPrecacheArtifact: false,
          wireBytes: 233130541,
        ),
      ];

      final updatedFiles = SourcePackageResolver.assignSourcePackageIndices([
        ManifestArtifact(
          path: 'bin/cache/artifacts/engine/android-arm64/flutter.jar',
          routingType: 'archive',
          finalSize: 15000000,
          finalHash: 'sha256:jar1',
          component: 'android',
        ),
        ManifestArtifact(
          path: 'bin/cache/artifacts/engine/android-arm64/libflutter.so',
          routingType: 'normalized_cdc',
          finalSize: 25000000,
          finalHash: 'sha256:so1',
          component: 'android',
        ),
        ManifestArtifact(
          path: 'bin/cache/artifacts/engine/linux-x64/flutter_tester',
          routingType: 'normalized_cdc',
          finalSize: 18000000,
          finalHash: 'sha256:tester',
          component: 'universal',
          hostOs: 'linux',
          hostArch: 'x64',
        ),
      ], upstream);

      final manifest = ReleaseManifest(
        releaseId: '3.47.5',
        totalUncompressedSize: 2100000000,
        engineRevision: '0cd610717bde95fd88343c64f81c11ba4e5c0010',
        upstreamArtifacts: upstream,
        artifacts: updatedFiles,
      );

      final upstreamComp = await UpstreamArtifactSizer.computeComparison(
        targetManifest: manifest,
        sourceRelease: '3.47.4',
        filter: const ComponentFilter(hostOs: 'linux', hostArch: 'x64'),
        updatedArtifacts: updatedFiles,
        allowNetworkProbe: false,
      );

      expect(upstreamComp, isNotNull);
      expect(upstreamComp!.triggeredPackages.length, equals(2));
      expect(
        upstreamComp.triggeredPackagesWireBytes,
        equals(179700000 + 28706681),
      );

      final telemetry = SessionTelemetry(
        sourceRelease: '3.47.4',
        targetRelease: '3.47.5',
        targetSdkTotalSize: 850000000,
        targetSdkTotalFiles: 1400,
        preservedFilesCount: 1397,
        preservedFilesBytes: 830000000,
        localSlicesReusedCount: 50,
        localSlicesReusedBytes: 15000000,
        deltaChunks: const DownloadCategoryStats(
          count: 15,
          wireBytes: 4200000,
          uncompressedBytes: 15000000,
        ),
        pointerTables: const DownloadCategoryStats(),
        debugBlobs: const DownloadCategoryStats(),
        metadata: const MetadataDownloadStats(manifestWireBytes: 850000),
        updatedFilesCount: 3,
        deletedFilesCount: 0,
        totalBytesWritten: 20000000,
        duration: const Duration(milliseconds: 500),
        upstreamComparison: upstreamComp,
      );

      final report = telemetry.formatReport();
      expect(
        report,
        contains(
          'For 3 files that were updated, you would have had to download 2 packages',
        ),
      );
      expect(report, contains('android-arm64/artifacts.zip'));
      expect(report, contains('[2 files updated]'));
      expect(report, contains('linux-x64/artifacts.zip'));
      expect(report, contains('[1 file updated]'));
    });

    test(
      'fetchHeadContentLength retries once on transient 503 error and succeeds',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var attempts = 0;
        server.listen((HttpRequest req) async {
          attempts++;
          if (attempts == 1) {
            req.response.statusCode = HttpStatus.serviceUnavailable;
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = 42000;
          await req.response.close();
        });

        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final bytes = await UpstreamArtifactSizer.fetchHeadContentLength(
          Uri.parse('http://127.0.0.1:${server.port}/test.zip'),
          httpClient: client,
        );
        expect(bytes, equals(42000));
        expect(attempts, equals(2));
      },
    );

    test('loadIngestionSourcePackages matches nested relative path under downloadsDir', () {
      final tempDir = Directory.systemTemp.createTempSync('sizer_dl_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final nestedZip = File(
        '${tempDir.path}/bin/cache/downloads/android-arm64/artifacts.zip',
      )..parent.createSync(recursive: true);
      nestedZip.writeAsBytesSync(Uint8List(12345));

      final packages = SourcePackageResolver.loadIngestionSourcePackages(
        tempDir,
      );
      expect(packages['android-arm64/artifacts.zip'], equals(12345));
    });
  });
}
