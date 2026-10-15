import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/off_heap_arena.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/server/pack_server.dart';

void main() {
  group('PackDownloader Unit Tests', () {
    late Directory tempDir;
    late Directory serverDir;
    late Directory sourceDir;
    late Directory clientDir;
    late Directory outputDir;
    late PackServer server;
    late PackDownloader downloader;
    late ClientCasDb clientDb;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('pack_downloader_test_');
      serverDir = Directory(p.join(tempDir.path, 'server'))
        ..createSync(recursive: true);
      sourceDir = Directory(p.join(tempDir.path, 'source'))
        ..createSync(recursive: true);
      clientDir = Directory(p.join(tempDir.path, 'client'))
        ..createSync(recursive: true);
      outputDir = Directory(p.join(tempDir.path, 'output'))
        ..createSync(recursive: true);

      // Create a test source file
      final testFile = File(p.join(sourceDir.path, 'bin', 'tools.snapshot'))
        ..parent.createSync(recursive: true);
      testFile.writeAsBytesSync(
        Uint8List.fromList(List.generate(50000, (i) => (i * 17) & 0xFF)),
      );

      // CI builder builds manifest and packfile in serverDir
      final casPool = CasPool(Directory(p.join(tempDir.path, 'ci_cas')));
      final ciBuilder = CiManifestBuilder(casPool: casPool);
      final manifestPath = p.join(serverDir.path, 'manifest_1.0.0.db');
      final packPath = p.join(serverDir.path, '1.0.0.pack');

      await ciBuilder.buildManifest(
        sourceDir: sourceDir,
        version: '1.0.0',
        outputDbPath: manifestPath,
        outputPackPath: packPath,
      );

      server = await PackServer.startServer(rootDir: serverDir, port: 0);
      downloader = PackDownloader();
      clientDb = ClientCasDb.open(p.join(clientDir.path, 'cas.db'));
    });

    tearDown(() async {
      downloader.close();
      clientDb.dispose();
      await server.stop();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('fetchManifest downloads manifest DB from server', () async {
      final destFile = File(p.join(clientDir.path, 'downloaded_manifest.db'));
      await downloader.fetchManifest(
        serverUrl: server.url,
        version: '1.0.0',
        destinationFile: destFile,
      );

      expect(destFile.existsSync(), isTrue);
      expect(destFile.lengthSync(), greaterThan(0));
    });

    test('fetchPackHeader parses TOC via Range requests', () async {
      final header = await downloader.fetchPackHeader(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/1.0.0.pack',
      );

      expect(header.version, equals(1));
      expect(header.entryCount, greaterThan(0));
      expect(header.entries, isNotEmpty);
    });

    test(
      'downloadMissingChunks streams ranges and populates CAS pool',
      () async {
        // Import manifest first
        final destFile = File(p.join(clientDir.path, 'manifest.db'));
        await downloader.fetchManifest(
          serverUrl: server.url,
          version: '1.0.0',
          destinationFile: destFile,
        );
        clientDb.importManifestDb(destFile.path);

        final missing = clientDb.getMissingChunks('1.0.0');
        expect(missing, isNotEmpty);

        final stats = await downloader.downloadMissingChunks(
          serverUrl: server.url,
          version: '1.0.0',
          missingChunks: missing,
          clientDb: clientDb,
          packUrl: '/1.0.0.pack',
        );

        expect(stats.totalChunks, equals(missing.length));
        expect(stats.totalBytes, greaterThan(0));
        expect(clientDb.getMissingChunks('1.0.0'), isEmpty);
        expect(clientDb.isVersionComplete('1.0.0'), isTrue);
      },
    );

    test(
      'downloadRelease executes end-to-end download and reconstruction',
      () async {
        final report = await downloader.downloadRelease(
          serverUrl: server.url,
          version: '1.0.0',
          clientDb: clientDb,
          outputDir: outputDir,
        );

        expect(report.isSuccess, isTrue);
        expect(report.succeeded, equals(1));

        final reconFile = File(p.join(outputDir.path, 'bin', 'tools.snapshot'));
        expect(reconFile.existsSync(), isTrue);
        final origFile = File(p.join(sourceDir.path, 'bin', 'tools.snapshot'));
        expect(reconFile.readAsBytesSync(), equals(origFile.readAsBytesSync()));
      },
    );

    test('downloadRelease with allowArchiveSizeMismatch reconstructs archives with mutated container size', () async {
      // 1. Create a jar artifact in sourceDir
      final jarEntries = [
        ArchiveEntry(
          name: 'main.dart',
          data: Uint8List.fromList('void main() => print("test");'.codeUnits),
        ),
      ];
      final jarBytes = ArchiveUtil.createDeterministicZip(jarEntries);
      File(p.join(sourceDir.path, 'app.jar')).writeAsBytesSync(jarBytes);

      // Rebuild manifest and packfile
      final casPool = CasPool(Directory(p.join(tempDir.path, 'ci_cas2')));
      final ciBuilder = CiManifestBuilder(casPool: casPool);
      final manifestPath = p.join(serverDir.path, 'manifest_2.0.0.db');
      final packPath = p.join(serverDir.path, '2.0.0.pack');

      await ciBuilder.buildManifest(
        sourceDir: sourceDir,
        version: '2.0.0',
        outputDbPath: manifestPath,
        outputPackPath: packPath,
      );

      // Mutate parent archive size/hash in manifest to simulate upstream difference
      final origManifest = ManifestConverter.load(manifestPath);
      final mutatedArtifacts = origManifest.artifacts.map((a) {
        if (a.path == 'app.jar') {
          return ManifestArtifact(
            path: a.path,
            routingType: a.routingType,
            finalSize: a.finalSize + 12345,
            finalHash: 'sha256:upstream_jar_hash',
            mode: a.mode,
            component: a.component,
            subComponent: a.subComponent,
            hostOs: a.hostOs,
            hostArch: a.hostArch,
            targetAbi: a.targetAbi,
            buildMode: a.buildMode,
            isRequired: a.isRequired,
            isDebugSymbol: a.isDebugSymbol,
            normalization: a.normalization,
            chunks: a.chunks,
            blob: a.blob,
          );
        }
        return a;
      }).toList();
      final mutatedManifest = ReleaseManifest(
        manifestVersion: origManifest.manifestVersion,
        releaseId: origManifest.releaseId,
        totalUncompressedSize: origManifest.totalUncompressedSize,
        artifacts: mutatedArtifacts,
        dictHash: origManifest.dictHash,
        dictSize: origManifest.dictSize,
        packUrl: origManifest.packUrl,
        dictOffset: origManifest.dictOffset,
        dictLength: origManifest.dictLength,
      );
      ManifestConverter.save(mutatedManifest, manifestPath);

      final report = await downloader.downloadRelease(
        serverUrl: server.url,
        version: '2.0.0',
        clientDb: clientDb,
        outputDir: outputDir,
        allowArchiveSizeMismatch: true,
      );

      expect(report.isSuccess, isTrue);
      final reconJar = File(p.join(outputDir.path, 'app.jar'));
      expect(reconJar.existsSync(), isTrue);

      final unrolled = ArchiveUtil.unrollArchive(reconJar.readAsBytesSync());
      expect(unrolled.length, equals(1));
      expect(unrolled[0].name, equals('main.dart'));
      expect(
        String.fromCharCodes(unrolled[0].data),
        equals('void main() => print("test");'),
      );
    });

    test(
      'downloadMissingChunks tracks onProgress monotonicity and accurate total',
      () async {
        final destFile = File(p.join(clientDir.path, 'manifest_prog.db'));
        await downloader.fetchManifest(
          serverUrl: server.url,
          version: '1.0.0',
          destinationFile: destFile,
        );
        clientDb.importManifestDb(destFile.path);

        final missing = clientDb.getMissingChunks('1.0.0');
        expect(missing, isNotEmpty);

        final progressEvents = <(int, int)>[];
        await downloader.downloadMissingChunks(
          serverUrl: server.url,
          version: '1.0.0',
          missingChunks: missing,
          clientDb: clientDb,
          packUrl: '/1.0.0.pack',
          onProgress: (done, total) {
            progressEvents.add((done, total));
          },
        );

        expect(progressEvents, isNotEmpty);
        for (final (done, total) in progressEvents) {
          expect(total, equals(missing.length));
          expect(done, lessThanOrEqualTo(total));
          expect(done, greaterThan(0));
        }
        expect(progressEvents.last.$1, equals(missing.length));
      },
    );

    test(
      'HEAD mode resolution by engineContentSha for manifest and packfile',
      () async {
        const contentSha = 'engine_content_sha_9876543210';

        // Link or rename manifest and pack in server to use contentSha alias
        final originalManifestZst = File(
          p.join(serverDir.path, 'manifest_1.0.0.fb.zst'),
        );
        if (originalManifestZst.existsSync()) {
          originalManifestZst.copySync(
            p.join(serverDir.path, 'manifest_$contentSha.fb.zst'),
          );
        } else {
          final origDb = File(p.join(serverDir.path, 'manifest_1.0.0.db'));
          origDb.copySync(p.join(serverDir.path, 'manifest_$contentSha.db'));
        }

        final origPack = File(p.join(serverDir.path, '1.0.0.pack'));
        origPack.copySync(p.join(serverDir.path, '$contentSha.pack'));

        // 1. fetchManifest with version 'HEAD' and engineContentSha
        final destManifest = File(
          p.join(clientDir.path, 'manifest_head.fb.zst'),
        );
        final downloaded = await downloader.fetchManifest(
          serverUrl: server.url,
          version: 'HEAD',
          engineContentSha: contentSha,
          destinationFile: destManifest,
        );
        expect(downloaded.existsSync(), isTrue);

        // 2. fetchPackHeader with version 'HEAD' and engineContentSha
        final header = await downloader.fetchPackHeader(
          serverUrl: server.url,
          version: 'HEAD',
          engineContentSha: contentSha,
        );
        expect(header.entryCount, greaterThan(0));

        // 3. downloadMissingChunksToMemory with version 'HEAD' and engineContentSha
        final chunkHash = header.entries.first.hashHex;
        final memoryChunks = await downloader.downloadMissingChunksToMemory(
          serverUrl: server.url,
          version: 'HEAD',
          engineContentSha: contentSha,
          missingHashes: {chunkHash},
        );
        expect(memoryChunks.containsKey(chunkHash), isTrue);

        // 4. downloadRelease end-to-end in HEAD mode
        final headOutputDir = Directory(p.join(tempDir.path, 'head_output'))
          ..createSync();
        final report = await downloader.downloadRelease(
          serverUrl: server.url,
          version: 'HEAD',
          engineContentSha: contentSha,
          clientDb: clientDb,
          outputDir: headOutputDir,
        );
        expect(report.isSuccess, isTrue);
        expect(
          File(p.join(headOutputDir.path, 'bin', 'tools.snapshot'))
              .existsSync(),
          isTrue,
        );
      },
    );

    test(
      'fetchManifest downloads JSON format manifest and converts to .fb.zst',
      () async {
        const jsonVersion = '3.50.0-json';
        final manifestJson = File(
          p.join(serverDir.path, 'manifest_$jsonVersion.json'),
        );
        final originalManifest = ManifestConverter.load(
          File(p.join(serverDir.path, 'manifest_1.0.0.fb.zst')).existsSync()
              ? p.join(serverDir.path, 'manifest_1.0.0.fb.zst')
              : p.join(serverDir.path, 'manifest_1.0.0.db'),
        );
        manifestJson.writeAsStringSync(originalManifest.toPrettyJson());

        // 1. Fetch as .fb.zst destination
        final destZst = File(
          p.join(clientDir.path, 'manifest_converted.fb.zst'),
        );
        final downloadedZst = await downloader.fetchManifest(
          serverUrl: server.url,
          version: jsonVersion,
          destinationFile: destZst,
        );
        expect(downloadedZst.existsSync(), isTrue);
        final loadedFromZst = ManifestConverter.load(destZst.path);
        expect(loadedFromZst.releaseId, equals('1.0.0'));

        // 2. Fetch as .json destination
        final destJson = File(p.join(clientDir.path, 'manifest_copy.json'));
        final downloadedJson = await downloader.fetchManifest(
          serverUrl: server.url,
          version: jsonVersion,
          destinationFile: destJson,
        );
        expect(downloadedJson.existsSync(), isTrue);
        final loadedFromJson = ManifestConverter.load(destJson.path);
        expect(loadedFromJson.releaseId, equals('1.0.0'));
      },
    );

    test('downloadMissingChunksToMemory parallelizes multi-chunk coalesced ranges via WorkerPool', () async {
      // Generate a larger file (>512 KB) to produce >8 FastCDC chunks in one coalesced range
      final bigFile = File(p.join(sourceDir.path, 'bin', 'big_snapshot.bin'));
      final bigBytes = Uint8List(600 * 1024);
      int state = 0x12345678;
      for (int i = 0; i < bigBytes.length; i++) {
        state = (state * 1664525 + 1013904223) & 0xFFFFFFFF;
        bigBytes[i] = (state >> 24) & 0xFF;
      }
      bigFile.writeAsBytesSync(bigBytes);

      final casPool = CasPool(Directory(p.join(tempDir.path, 'ci_cas_big')));
      final ciBuilder = CiManifestBuilder(casPool: casPool);
      final manifestPath = p.join(serverDir.path, 'manifest_3.0.0.db');
      final packPath = p.join(serverDir.path, '3.0.0.pack');

      await ciBuilder.buildManifest(
        sourceDir: sourceDir,
        version: '3.0.0',
        outputDbPath: manifestPath,
        outputPackPath: packPath,
      );

      final header = await downloader.fetchPackHeader(
        serverUrl: server.url,
        version: '3.0.0',
        packUrl: '/3.0.0.pack',
      );
      expect(header.entries.length, greaterThan(6));

      final neededHashes = header.entries.map((e) => e.hashHex).toSet();
      final chunks = await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '3.0.0',
        packUrl: '/3.0.0.pack',
        missingHashes: neededHashes,
      );
      for (final h in neededHashes) {
        expect(chunks.containsKey(h), isTrue);
      }
    });

    test('downloadRelease uses Zero-TOC chunkEntries from manifest without fetching Packfile TOC header', () async {
      final zeroTocDb = ClientCasDb.inMemory();
      final zeroTocOutDir = Directory(p.join(tempDir.path, 'zero_toc_out'))
        ..createSync();
      PackDownloadStats? capturedStats;

      final report = await downloader.downloadRelease(
        serverUrl: server.url,
        version: '1.0.0',
        clientDb: zeroTocDb,
        outputDir: zeroTocOutDir,
        onStatus: (step, details) {
          if (step == 'chunks_download_complete' &&
              details is PackDownloadStats) {
            capturedStats = details;
          }
        },
      );

      expect(report.isSuccess, isTrue);
      expect(capturedStats, isNotNull);
      expect(
        capturedStats!.metadata.tocWireBytes,
        equals(0),
        reason: 'downloadRelease must populate Zero-TOC chunkEntries from manifest and avoid downloading the Packfile TOC header',
      );
      expect(downloader.workerPool, isNotNull);
    });

    test('rejects HTTP 200 OK on non-zero Range in fetchPackHeader Step 2 and _downloadRange', () async {
      final packBytes = File(p.join(serverDir.path, '1.0.0.pack'))
          .readAsBytesSync();
      final header = PackfileReader.parseHeader(packBytes);

      // 1. Server that returns 200 OK on non-zero Range for fetchPackHeader Step 2
      final badHeaderServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => badHeaderServer.close(force: true));
      badHeaderServer.listen((HttpRequest req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
        if (range.startsWith('bytes=0-')) {
          // Craft a valid 24-byte prefix claiming compressedTocSize = 80000 (> initial 24 bytes returned)
          final prefix = Uint8List(24);
          prefix.setRange(0, 4, kPackMagic);
          final bd = ByteData.sublistView(prefix);
          bd.setUint32(4, 1, Endian.little);
          bd.setUint32(8, 10, Endian.little);
          bd.setUint32(12, 0, Endian.little);
          bd.setUint32(16, 80000, Endian.little);
          req.response.statusCode = HttpStatus.partialContent;
          req.response.add(prefix);
          await req.response.close();
        } else {
          // Return 200 OK instead of 206 Partial Content for Step 2 non-zero range
          req.response.statusCode = HttpStatus.ok;
          req.response.add(Uint8List(80000));
          await req.response.close();
        }
      });
      final badHeaderUrl = Uri.parse(
        'http://127.0.0.1:${badHeaderServer.port}',
      );
      await expectLater(
        downloader.fetchPackHeader(
          serverUrl: badHeaderUrl,
          version: '1.0.0',
          packUrl: '/1.0.0.pack',
        ),
        throwsStateError,
      );

      // 2. Server that returns 200 OK on non-zero Range in _downloadRange
      final badRangeServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => badRangeServer.close(force: true));
      badRangeServer.listen((HttpRequest req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
        if (range == 'bytes=0-0') {
          req.response.statusCode = HttpStatus.partialContent;
          req.response.add([packBytes[0]]);
          await req.response.close();
        } else {
          // Return 200 OK instead of 206 Partial Content for non-zero chunk range
          req.response.statusCode = HttpStatus.ok;
          req.response.add(packBytes);
          await req.response.close();
        }
      });
      final badRangeUrl = Uri.parse('http://127.0.0.1:${badRangeServer.port}');
      final entry = header.entries.first;
      await expectLater(
        downloader.downloadMissingChunksToMemory(
          serverUrl: badRangeUrl,
          version: '1.0.0',
          packUrl: '/1.0.0.pack',
          missingHashes: {entry.hashHex},
          chunkEntries: {entry.hashHex: entry},
        ),
        throwsStateError,
      );
    });

    test('downloadMissingChunksToMemory throws StateError on missing TOC entry and frees newly allocated off-heap chunks on error when freeOffHeapOnError: true', () async {
      // 1. Missing TOC entry throws StateError
      await expectLater(
        downloader.downloadMissingChunksToMemory(
          serverUrl: server.url,
          version: '1.0.0',
          packUrl: '/1.0.0.pack',
          missingHashes: {'00112233445566778899aabbccddeeff'},
        ),
        throwsStateError,
      );

      // 2. freeOffHeapOnError: true rolls back newly allocated off-heap chunks if a later range fails
      final header = await downloader.fetchPackHeader(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/1.0.0.pack',
      );
      final validEntry = header.entries.first;
      const bogusHex = 'fedcba9876543210fedcba9876543210';
      final bogusEntry = PackEntry(
        hashBlob: hexToBytes(bogusHex),
        offset: validEntry.offset + validEntry.length + 100000,
        length: 64,
      );

      final offHeapOut = <String, OffHeapChunkRef>{};
      await expectLater(
        downloader.downloadMissingChunksToMemory(
          serverUrl: server.url,
          version: '1.0.0',
          packUrl: '/1.0.0.pack',
          missingHashes: {validEntry.hashHex, bogusHex},
          chunkEntries: {validEntry.hashHex: validEntry, bogusHex: bogusEntry},
          offHeapChunksOut: offHeapOut,
          maxConcurrentRequests: 1,
          coalesceGapThreshold: 0,
          freeOffHeapOnError: true,
        ),
        throwsA(anything),
      );
      expect(
        offHeapOut,
        isEmpty,
        reason: 'Newly inserted off-heap chunks must be freed and removed when freeOffHeapOnError is true',
      );
    });

    test(
      'rejects cross-origin packUrl unless allowCrossOriginPackUrl is true',
      () async {
        final crossOriginPackUrl =
            'http://evil.example.com:${server.url.port}/1.0.0.pack';
        await expectLater(
          downloader.fetchPackHeader(
            serverUrl: server.url,
            version: '1.0.0',
            packUrl: crossOriginPackUrl,
          ),
          throwsArgumentError,
        );

        // Same server port but accessed via 127.0.0.1 vs localhost is considered cross-origin unless allowed
        final altOriginPackUrl =
            'http://localhost:${server.url.port}/1.0.0.pack';
        if (server.url.host != 'localhost') {
          await expectLater(
            downloader.fetchPackHeader(
              serverUrl: server.url,
              version: '1.0.0',
              packUrl: altOriginPackUrl,
            ),
            throwsArgumentError,
          );
          final allowedHeader = await downloader.fetchPackHeader(
            serverUrl: server.url,
            version: '1.0.0',
            packUrl: altOriginPackUrl,
            allowCrossOriginPackUrl: true,
          );
          expect(allowedHeader.entryCount, greaterThan(0));
        }
      },
    );

    test('fetchManifest with requireManifestSha256: true fails closed when no SHA-256 is available', () async {
      final destFile = File(
        p.join(clientDir.path, 'unverified_manifest.fb.zst'),
      );
      await expectLater(
        downloader.fetchManifest(
          serverUrl: server.url,
          version: '1.0.0',
          destinationFile: destFile,
          requireManifestSha256: true,
        ),
        throwsA(isA<ManifestVerificationException>()),
      );
      expect(destFile.existsSync(), isFalse);
    });
  });
}
