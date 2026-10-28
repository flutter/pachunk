import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http2/http2.dart' as h2;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/off_heap_arena.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/common/sharded_manifest_codec.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:pachunk/src/ffi/zstd_ffi.dart';
import 'package:pachunk/xxh3_128.dart';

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

    test('HTTP/2 transport falls back to HTTP/1.1 when h2ConnectionFactory returns null and reconnects on mid-flight GOAWAY/503', () async {
      final h1Server = await PackServer.startServer(
        rootDir: serverDir,
        useHttp2: false,
      );
      addTearDown(h1Server.stop);

      // 1a. Fallback to HTTP/1.1 when h2ConnectionFactory returns null
      int factoryCalls = 0;
      final fallbackDownloader = PackDownloader(
        h2ConnectionFactory: (_) async {
          factoryCalls++;
          return null;
        },
      );
      addTearDown(fallbackDownloader.close);

      final fallbackOut = Directory(p.join(tempDir.path, 'fallback_out'))
        ..createSync();
      final fallbackReport = await fallbackDownloader.downloadRelease(
        serverUrl: h1Server.url,
        version: '1.0.0',
        clientDb: clientDb,
        outputDir: fallbackOut,
      );
      expect(fallbackReport.isSuccess, isTrue);
      expect(
        factoryCalls,
        equals(1),
        reason: 'Origin fallback to HTTP/1.1 should be cached after first negotiation',
      );

      // 1b. Automatic cleartext h2c -> HTTP/1.1 fallback when PackServer has useHttp2: false
      final autoFallbackDownloader = PackDownloader();
      addTearDown(autoFallbackDownloader.close);
      final autoFallbackOut = Directory(
        p.join(tempDir.path, 'auto_fallback_out'),
      )..createSync();
      final autoFallbackDb = ClientCasDb.open(
        p.join(tempDir.path, 'auto_fallback_cas.db'),
      );
      addTearDown(autoFallbackDb.dispose);
      final autoReport = await autoFallbackDownloader.downloadRelease(
        serverUrl: h1Server.url,
        version: '1.0.0',
        clientDb: autoFallbackDb,
        outputDir: autoFallbackOut,
      );
      expect(autoReport.isSuccess, isTrue);
      expect(
        autoFallbackDownloader.isOriginFallbackHttp1(h1Server.url),
        isTrue,
      );
      expect(
        autoFallbackDownloader.isOriginConfirmedHttp2(h1Server.url),
        isFalse,
      );
      expect(h1Server.h2ConnectionsCount, equals(0));
      expect(h1Server.requestsServed, greaterThan(0));

      // 2. Reconnects and retries when HTTP/2 stream returns 503 or connection terminates
      final packBytes = File(p.join(serverDir.path, '1.0.0.pack'))
          .readAsBytesSync();
      final header = PackfileReader.parseHeader(packBytes);
      final entry = header.entries.first;

      int h2ConnCount = 0;
      int rangeAttempts = 0;
      final serverConns = <h2.ServerTransportConnection>[];
      final sockets = <Socket>[];
      final h2Server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        for (final c in serverConns) {
          unawaited(c.terminate().catchError((_) {}));
        }
        for (final s in sockets) {
          try {
            s.destroy();
          } catch (_) {}
        }
        await h2Server.close();
      });

      h2Server.listen((Socket socket) {
        h2ConnCount++;
        sockets.add(socket);
        final conn = h2.ServerTransportConnection.viaSocket(socket);
        serverConns.add(conn);
        conn.incomingStreams.listen((h2.ServerTransportStream stream) async {
          String? rangeHeader;
          await for (final msg in stream.incomingMessages) {
            if (msg is h2.HeadersStreamMessage) {
              for (final hdr in msg.headers) {
                final name = ascii
                    .decode(hdr.name, allowInvalid: true)
                    .toLowerCase();
                if (name == 'range') {
                  rangeHeader = ascii
                      .decode(hdr.value, allowInvalid: true)
                      .trim();
                }
              }
              break;
            }
          }
          if (rangeHeader == 'bytes=0-0') {
            stream.sendHeaders([
              h2.Header.ascii(':status', '206'),
              h2.Header.ascii('content-length', '1'),
            ]);
            stream.sendData([packBytes[0]], endStream: true);
            return;
          }
          if (rangeHeader != null && rangeAttempts == 0) {
            rangeAttempts++;
            // Simulate transient 503 + GOAWAY on first range attempt
            stream.sendHeaders([
              h2.Header.ascii(':status', '503'),
            ], endStream: true);
            unawaited(conn.finish().catchError((_) {}));
            return;
          }
          if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
            rangeAttempts++;
            final parts = rangeHeader.substring(6).split('-');
            final start = int.parse(parts[0]);
            final end = int.parse(parts[1]);
            final slice = Uint8List.sublistView(packBytes, start, end + 1);
            stream.sendHeaders([
              h2.Header.ascii(':status', '206'),
              h2.Header.ascii('content-length', '${slice.length}'),
            ]);
            stream.sendData(slice, endStream: true);
          }
        });
      });

      final retryDownloader = PackDownloader(
        h2ConnectionFactory: (uri) async {
          final s = await Socket.connect(uri.host, uri.port);
          sockets.add(s);
          return h2.ClientTransportConnection.viaSocket(s);
        },
      );
      addTearDown(retryDownloader.close);

      final h2Url = Uri.parse('https://127.0.0.1:${h2Server.port}');
      final chunks = await retryDownloader.downloadMissingChunksToMemory(
        serverUrl: h2Url,
        version: '1.0.0',
        packUrl: '/1.0.0.pack',
        missingHashes: {entry.hashHex},
        chunkEntries: {entry.hashHex: entry},
      );
      expect(chunks.containsKey(entry.hashHex), isTrue);
      expect(h2ConnCount, equals(2));
      expect(rangeAttempts, equals(2));
    });

    test('HTTP/2 transport follows 302 redirects, queues on SETTINGS_MAX_CONCURRENT_STREAMS, and survives single-stream RST_STREAM without connection eviction', () async {
      final packBytes = File(p.join(serverDir.path, '1.0.0.pack'))
          .readAsBytesSync();
      final header = PackfileReader.parseHeader(packBytes);
      final testEntries = header.entries.take(4).toList();
      expect(testEntries.length, greaterThanOrEqualTo(2));

      int h2ConnCount = 0;
      int redirectCount = 0;
      bool rstInjected = false;
      final serverConns = <h2.ServerTransportConnection>[];
      final sockets = <Socket>[];
      final h2Server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        for (final c in serverConns) {
          unawaited(c.terminate().catchError((_) {}));
        }
        for (final s in sockets) {
          try {
            s.destroy();
          } catch (_) {}
        }
        await h2Server.close();
      });

      h2Server.listen((Socket socket) {
        h2ConnCount++;
        sockets.add(socket);
        final conn = h2.ServerTransportConnection.viaSocket(
          socket,
          settings: const h2.ServerSettings(concurrentStreamLimit: 2),
        );
        serverConns.add(conn);
        conn.incomingStreams.listen((h2.ServerTransportStream stream) async {
          String reqPath = '/';
          String? rangeHeader;
          await for (final msg in stream.incomingMessages) {
            if (msg is h2.HeadersStreamMessage) {
              for (final hdr in msg.headers) {
                final name = ascii
                    .decode(hdr.name, allowInvalid: true)
                    .toLowerCase();
                final val = ascii.decode(hdr.value, allowInvalid: true).trim();
                if (name == ':path') reqPath = val;
                if (name == 'range') rangeHeader = val;
              }
              break;
            }
          }
          if (reqPath == '/redirect.pack') {
            redirectCount++;
            stream.sendHeaders([
              h2.Header.ascii(':status', '302'),
              h2.Header.ascii('location', '/real.pack'),
            ], endStream: true);
            return;
          }
          if (rangeHeader == 'bytes=0-0') {
            stream.sendHeaders([
              h2.Header.ascii(':status', '206'),
              h2.Header.ascii('content-length', '1'),
            ]);
            stream.sendData([packBytes[0]], endStream: true);
            return;
          }
          if (rangeHeader != null && !rstInjected) {
            rstInjected = true;
            stream.terminate();
            return;
          }
          if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
            final parts = rangeHeader.substring(6).split('-');
            final start = int.parse(parts[0]);
            final end = int.parse(parts[1]);
            final slice = Uint8List.sublistView(packBytes, start, end + 1);
            stream.sendHeaders([
              h2.Header.ascii(':status', '206'),
              h2.Header.ascii('content-length', '${slice.length}'),
            ]);
            stream.sendData(slice);
            await stream.outgoingMessages.close();
          }
        });
      });

      final h2Downloader = PackDownloader(
        h2ConnectionFactory: (uri) async {
          final s = await Socket.connect(uri.host, uri.port);
          sockets.add(s);
          return h2.ClientTransportConnection.viaSocket(
            s,
            settings: PackDownloader.defaultH2ClientSettings,
          );
        },
      );
      addTearDown(h2Downloader.close);

      final h2Url = Uri.parse('https://127.0.0.1:${h2Server.port}');
      final entryMap = {for (final e in testEntries) e.hashHex: e};
      final chunks = await h2Downloader.downloadMissingChunksToMemory(
        serverUrl: h2Url,
        version: '1.0.0',
        packUrl: '/redirect.pack',
        dictHash: header.hasZdict ? header.entries.first.hashHex : null,
        missingHashes: entryMap.keys.toSet(),
        chunkEntries: entryMap,
        maxConcurrentRequests: 4,
        // The test entries are back-to-back in the pack; -1 keeps one stream
        // per entry so SETTINGS_MAX_CONCURRENT_STREAMS queueing is exercised.
        coalesceGapThreshold: -1,
      );
      for (final e in testEntries) {
        expect(chunks.containsKey(e.hashHex), isTrue);
      }
      expect(redirectCount, greaterThan(0));
      expect(rstInjected, isTrue);
      expect(
        h2ConnCount,
        equals(1),
        reason: 'Single-stream RST_STREAM and concurrentStreamLimit: 2 queueing must not evict or duplicate the H2 connection',
      );
    });

    test('HTTP/2 defaultH2ClientSettings sends stream-0 WINDOW_UPDATE and transfers >64 KiB burst without connection-window stall', () async {
      // 1. Inspect raw wire frames produced by defaultH2ClientSettings
      final rawServer = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final clientFrames =
          <({int type, int flags, int streamId, Uint8List payload})>[];
      final windowUpdateSeen = Completer<void>();
      Socket? rawServerSocket;
      Socket? rawClientSocket;
      h2.ClientTransportConnection? rawClientConn;

      addTearDown(() async {
        if (rawClientConn != null) {
          unawaited(rawClientConn.terminate().catchError((_) {}));
        }
        rawClientSocket?.destroy();
        rawServerSocket?.destroy();
        await rawServer.close();
      });

      rawServer.listen((Socket socket) {
        rawServerSocket = socket;
        final buffer = BytesBuilder(copy: false);
        var prefaceSeen = false;
        socket.listen((List<int> chunk) {
          buffer.add(chunk);
          var bytes = buffer.takeBytes();
          if (!prefaceSeen) {
            if (bytes.length < 24) {
              buffer.add(bytes);
              return;
            }
            bytes = Uint8List.sublistView(bytes, 24);
            prefaceSeen = true;
          }
          var offset = 0;
          while (bytes.length - offset >= 9) {
            final length =
                (bytes[offset] << 16) |
                (bytes[offset + 1] << 8) |
                bytes[offset + 2];
            if (bytes.length - offset < 9 + length) break;
            final type = bytes[offset + 3];
            final flags = bytes[offset + 4];
            final streamId =
                ByteData.sublistView(
                  bytes,
                  offset + 5,
                  offset + 9,
                ).getUint32(0) &
                0x7fffffff;
            final payload = Uint8List.fromList(
              Uint8List.sublistView(bytes, offset + 9, offset + 9 + length),
            );
            clientFrames.add((
              type: type,
              flags: flags,
              streamId: streamId,
              payload: payload,
            ));
            if (type == 0x8 && streamId == 0 && !windowUpdateSeen.isCompleted) {
              windowUpdateSeen.complete();
            }
            offset += 9 + length;
          }
          if (offset < bytes.length) {
            buffer.add(Uint8List.sublistView(bytes, offset));
          }
        });
      });

      rawClientSocket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        rawServer.port,
      );
      rawClientConn = h2.ClientTransportConnection.viaSocket(
        rawClientSocket,
        settings: PackDownloader.defaultH2ClientSettings,
      );
      await windowUpdateSeen.future.timeout(const Duration(seconds: 5));

      expect(clientFrames.length, greaterThanOrEqualTo(2));
      final settingsFrame = clientFrames[0];
      expect(settingsFrame.type, equals(0x4));
      expect(settingsFrame.streamId, equals(0));
      final settingsMap = <int, int>{};
      final settingsView = ByteData.sublistView(settingsFrame.payload);
      for (var i = 0; i + 6 <= settingsFrame.payload.length; i += 6) {
        settingsMap[settingsView.getUint16(i)] = settingsView.getUint32(i + 2);
      }
      // SETTINGS_INITIAL_WINDOW_SIZE (0x4) and SETTINGS_MAX_FRAME_SIZE (0x5)
      expect(
        settingsMap[0x4],
        equals(PackDownloader.kDefaultH2StreamWindowSize),
      );
      expect(settingsMap[0x5], equals(PackDownloader.kDefaultH2MaxFrameSize));

      final windowUpdateFrame = clientFrames[1];
      expect(windowUpdateFrame.type, equals(0x8));
      expect(windowUpdateFrame.streamId, equals(0));
      final increment =
          ByteData.sublistView(windowUpdateFrame.payload).getUint32(0) &
          0x7fffffff;
      expect(
        increment,
        equals(PackDownloader.kDefaultH2ConnectionWindowSize - 65535),
      );

      // 2. Verify end-to-end PackDownloader transfer of > 65,535 bytes on a single H2 connection
      var rng = 0x12345678;
      final rawBigChunk = Uint8List(100000);
      for (var i = 0; i < rawBigChunk.length; i++) {
        rng ^= (rng << 13) & 0xffffffff;
        rng ^= (rng >>> 17) & 0xffffffff;
        rng ^= (rng << 5) & 0xffffffff;
        rawBigChunk[i] = rng & 0xff;
      }
      final bigDigest = xxh3_128(rawBigChunk);
      final compressedBig = ZstdFfi.compress(rawBigChunk, level: 1);
      final packBytes = Uint8List(64 + compressedBig.length);
      packBytes.setRange(0, 4, kPackMagic);
      packBytes.setRange(64, 64 + compressedBig.length, compressedBig);
      expect(
        compressedBig.length,
        greaterThan(65535),
        reason: 'Compressed chunk wire size must exceed the 65,535-byte default HTTP/2 connection window',
      );
      final bigEntry = PackEntry(
        hashBlob: bigDigest.toBytes(),
        offset: 64,
        length: compressedBig.length,
      );
      final allEntries = <String, PackEntry>{bigEntry.hashHex: bigEntry};

      final h2Server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>[];
      final serverConns = <h2.ServerTransportConnection>[];
      addTearDown(() async {
        for (final c in serverConns) {
          unawaited(c.terminate().catchError((_) {}));
        }
        for (final s in sockets) {
          try {
            s.destroy();
          } catch (_) {}
        }
        await h2Server.close();
      });

      h2Server.listen((Socket socket) {
        sockets.add(socket);
        final conn = h2.ServerTransportConnection.viaSocket(socket);
        serverConns.add(conn);
        conn.incomingStreams.listen((h2.ServerTransportStream stream) async {
          String? rangeHeader;
          await for (final msg in stream.incomingMessages) {
            if (msg is h2.HeadersStreamMessage) {
              for (final hdr in msg.headers) {
                final name = ascii
                    .decode(hdr.name, allowInvalid: true)
                    .toLowerCase();
                if (name == 'range') {
                  rangeHeader = ascii
                      .decode(hdr.value, allowInvalid: true)
                      .trim();
                }
              }
              break;
            }
          }
          if (rangeHeader == 'bytes=0-0') {
            stream.sendHeaders([
              h2.Header.ascii(':status', '206'),
              h2.Header.ascii('content-length', '1'),
            ]);
            stream.sendData([packBytes[0]], endStream: true);
            return;
          }
          if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
            final parts = rangeHeader.substring(6).split('-');
            final start = int.parse(parts[0]);
            final end = int.parse(parts[1]);
            final slice = Uint8List.sublistView(packBytes, start, end + 1);
            stream.sendHeaders([
              h2.Header.ascii(':status', '206'),
              h2.Header.ascii('content-length', '${slice.length}'),
            ]);
            stream.sendData(slice, endStream: true);
          }
        });
      });

      final h2WindowDownloader = PackDownloader(
        h2ConnectionFactory: (uri) async {
          final s = await Socket.connect(uri.host, uri.port);
          sockets.add(s);
          return h2.ClientTransportConnection.viaSocket(
            s,
            settings: PackDownloader.defaultH2ClientSettings,
          );
        },
      );
      addTearDown(h2WindowDownloader.close);

      final h2Url = Uri.parse('https://127.0.0.1:${h2Server.port}');
      final downloaded = await h2WindowDownloader.downloadMissingChunksToMemory(
        serverUrl: h2Url,
        version: '1.0.0',
        packUrl: '/1.0.0.pack',
        missingHashes: allEntries.keys.toSet(),
        chunkEntries: allEntries,
        coalesceGapThreshold: 1024 * 1024,
      );
      expect(downloaded.containsKey(bigEntry.hashHex), isTrue);
      expect(downloaded[bigEntry.hashHex], equals(rawBigChunk));
    });

    test('PackServer (useHttp2: true) serves status, single-range, multi-range, HEAD, OPTIONS, 404, and 416 over h2c', () async {
      final h2PackServer = await PackServer.startServer(
        rootDir: serverDir,
        useHttp2: true,
      );
      addTearDown(h2PackServer.stop);

      final defaultDownloader = PackDownloader();
      addTearDown(defaultDownloader.close);
      final h2OutDir = Directory(p.join(tempDir.path, 'h2c_pack_server_out'))
        ..createSync();
      final h2CasDb = ClientCasDb.open(p.join(tempDir.path, 'h2c_cas.db'));
      addTearDown(h2CasDb.dispose);

      final report = await defaultDownloader.downloadRelease(
        serverUrl: h2PackServer.url,
        version: '1.0.0',
        clientDb: h2CasDb,
        outputDir: h2OutDir,
      );
      expect(report.isSuccess, isTrue);
      expect(
        defaultDownloader.isOriginConfirmedHttp2(h2PackServer.url),
        isTrue,
      );
      expect(
        defaultDownloader.isOriginFallbackHttp1(h2PackServer.url),
        isFalse,
      );
      expect(h2PackServer.h2ConnectionsCount, equals(1));
      expect(h2PackServer.h2StreamsServed, greaterThan(1));
      expect(h2PackServer.rangeRequestsServed, greaterThan(0));

      // Verify transient TCP ECONNREFUSED on an unstarted port does NOT pin origin to HTTP/1.1
      final probeSocket = await ServerSocket.bind('127.0.0.1', 0);
      final closedPort = probeSocket.port;
      await probeSocket.close();
      final unreachableUri = Uri.parse('http://127.0.0.1:$closedPort');
      await expectLater(
        defaultDownloader.downloadMissingChunksToMemory(
          serverUrl: unreachableUri,
          version: '1.0.0',
          missingHashes: const {
            '0000000000000000000000000000000000000000000000000000000000000000',
          },
        ),
        throwsA(anything),
      );
      expect(
        defaultDownloader.isOriginFallbackHttp1(unreachableUri),
        isFalse,
        reason:
            'TCP connect failure must not permanently pin origin to HTTP/1.1',
      );

      // Verify /status, multi-range, HEAD, OPTIONS, 404, and 416 over raw h2c stream
      final socket = await Socket.connect(h2PackServer.host, h2PackServer.port);
      addTearDown(socket.destroy);
      final conn = h2.ClientTransportConnection.viaSocket(
        socket,
        settings: PackDownloader.defaultH2ClientSettings,
      );
      addTearDown(conn.terminate);

      Future<({int status, Map<String, String> headers, Uint8List body})>
      requestH2(String method, String path, {String? range}) async {
        final stream = conn.makeRequest([
          h2.Header.ascii(':method', method),
          h2.Header.ascii(':path', path),
          h2.Header.ascii(':scheme', 'http'),
          h2.Header.ascii(
            ':authority',
            '${h2PackServer.host}:${h2PackServer.port}',
          ),
          if (range != null) h2.Header.ascii('range', range),
        ], endStream: true);
        int status = 0;
        final headers = <String, String>{};
        final body = BytesBuilder(copy: false);
        await for (final msg in stream.incomingMessages) {
          if (msg is h2.HeadersStreamMessage) {
            for (final h in msg.headers) {
              final k = ascii.decode(h.name, allowInvalid: true).toLowerCase();
              final v = ascii.decode(h.value, allowInvalid: true);
              if (k == ':status') {
                status = int.parse(v);
              } else {
                headers[k] = v;
              }
            }
          } else if (msg is h2.DataStreamMessage) {
            body.add(msg.bytes);
          }
        }
        return (status: status, headers: headers, body: body.takeBytes());
      }

      final statusRes = await requestH2('GET', '/status');
      expect(statusRes.status, equals(HttpStatus.ok));
      final statusJson =
          jsonDecode(utf8.decode(statusRes.body)) as Map<String, dynamic>;
      expect(statusJson['protocol'], equals('h2c'));
      expect(statusJson['h2Connections'], equals(2));

      final multiRes = await requestH2(
        'GET',
        '/1.0.0.pack',
        range: 'bytes=0-3,4-7',
      );
      expect(multiRes.status, equals(HttpStatus.partialContent));
      expect(
        multiRes.headers['content-type'],
        startsWith('multipart/byteranges; boundary='),
      );

      final headRes = await requestH2('HEAD', '/1.0.0.pack');
      expect(headRes.status, equals(HttpStatus.ok));
      expect(headRes.body, isEmpty);

      final optionsRes = await requestH2('OPTIONS', '/1.0.0.pack');
      expect(optionsRes.status, equals(HttpStatus.ok));

      final notFoundRes = await requestH2('GET', '/nonexistent.pack');
      expect(notFoundRes.status, equals(HttpStatus.notFound));

      final unsatRes = await requestH2(
        'GET',
        '/1.0.0.pack',
        range: 'bytes=999999999-999999999',
      );
      expect(unsatRes.status, equals(HttpStatus.requestedRangeNotSatisfiable));
    });

    group('Track 3: Sharded Multi-Frame .fb.zst HTTP Range Fetching', () {
      late Directory t3TempDir;
      late Directory t3ServerDir;
      late PackServer t3Server;
      late PackDownloader t3Downloader;
      late ReleaseManifest t3Manifest;
      late Uint8List t3FullShardedBytes;
      late String t3FullSha256;
      late String t3IndexSha256;

      setUp(() async {
        t3TempDir = Directory.systemTemp.createTempSync(
          'track3_range_fetch_test_',
        );
        t3ServerDir = Directory(p.join(t3TempDir.path, 'server'))
          ..createSync(recursive: true);

        final artifacts = <ManifestArtifact>[];
        // 5 universal files
        for (var i = 0; i < 5; i++) {
          artifacts.add(
            ManifestArtifact(
              path: 'universal/file_$i.txt',
              routingType: 'cdc',
              finalHash: 'hash_u_$i',
              finalSize: 500,
              component: 'universal',
              hostOs: 'any',
              hostArch: 'any',
              targetAbi: 'any',
              chunks: [
                ManifestChunk(
                  hash: 'xxh128:${i.toString().padLeft(32, '0')}',
                  size: 500,
                ),
              ],
            ),
          );
        }
        // 5 android files
        for (var i = 0; i < 5; i++) {
          artifacts.add(
            ManifestArtifact(
              path: 'android/bin/libflutter_$i.so',
              routingType: 'cdc',
              finalHash: 'hash_a_$i',
              finalSize: 5000,
              component: 'android',
              hostOs: 'linux',
              hostArch: 'x64',
              targetAbi: 'arm64',
              chunks: [
                ManifestChunk(
                  hash: 'xxh128:${(10 + i).toString().padLeft(32, '0')}',
                  size: 5000,
                ),
              ],
            ),
          );
        }
        // 5 windows files
        for (var i = 0; i < 5; i++) {
          artifacts.add(
            ManifestArtifact(
              path: 'windows/bin/flutter_$i.dll',
              routingType: 'cdc',
              finalHash: 'hash_w_$i',
              finalSize: 8000,
              component: 'windows',
              hostOs: 'windows',
              hostArch: 'x64',
              targetAbi: 'x64',
              chunks: [
                ManifestChunk(
                  hash: 'xxh128:${(20 + i).toString().padLeft(32, '0')}',
                  size: 8000,
                ),
              ],
            ),
          );
        }

        t3Manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '2.0.0',
          engineRevision: 'eng_rev_200',
          totalUncompressedSize: 67500,
          artifacts: artifacts,
        );

        t3FullShardedBytes = ShardedManifestCodec.encode(t3Manifest);
        t3FullSha256 = crypto.sha256.convert(t3FullShardedBytes).toString();

        File(p.join(t3ServerDir.path, 'manifest_2.0.0.fb.zst'))
            .writeAsBytesSync(t3FullShardedBytes);

        // Also write releases.json with manifest_index_sha256
        t3IndexSha256 = crypto.sha256
            .convert(Uint8List.sublistView(t3FullShardedBytes, 0, 4096))
            .toString();
        final releasesJson = {
          'releases': [
            {
              'version': '2.0.0',
              'sha256': t3FullSha256,
              'manifest_index_sha256': t3IndexSha256,
              'archive': 'manifest_2.0.0.fb.zst',
            },
          ],
        };
        File(p.join(t3ServerDir.path, 'releases.json'))
            .writeAsStringSync(jsonEncode(releasesJson));

        t3Server = await PackServer.startServer(rootDir: t3ServerDir, port: 0);
        t3Downloader = PackDownloader();
      });

      tearDown(() async {
        await t3Server.stop();
        t3Downloader.close();
        t3TempDir.deleteSync(recursive: true);
      });

      test('HTTP Range fetch downloads only 4 KiB index + matching shard frames and sets lastManifestWireBytes', () async {
        final dest = File(
          p.join(t3TempDir.path, 'client', 'downloaded.fb.zst'),
        );
        final filter = ComponentFilter.all().copyWith(
          components: {'android'},
          hostOs: 'linux',
          hostArch: 'x64',
          targetAbis: {'arm64'},
        );

        final result = await t3Downloader.fetchManifest(
          serverUrl: Uri.parse('http://${t3Server.host}:${t3Server.port}'),
          version: '2.0.0',
          destinationFile: dest,
          expectedIndexSha256: t3IndexSha256,
          filter: filter,
        );

        expect(result.path, equals(dest.path));
        expect(dest.existsSync(), isTrue);

        // Verify that wire bytes matches 4096 + expected selected shard bytes
        final dir = ShardedManifestCodec.parseDirectory(
          Uint8List.sublistView(t3FullShardedBytes, 0, 4096),
        );
        final selected = dir.selectShards(filter);
        var expectedBytes = dir.indexFrameBytes;
        for (final s in selected) {
          expectedBytes += s.byteLength;
        }
        expect(t3Downloader.lastManifestWireBytes, equals(expectedBytes));
        expect(
          t3Downloader.lastManifestWireBytes,
          lessThan(t3FullShardedBytes.length),
        );

        // The downloaded subset file must be a valid PMSI multi-frame .fb.zst
        final subsetBytes = dest.readAsBytesSync();
        expect(ShardedManifestCodec.isSkippablePmsiFrame(subsetBytes), isTrue);

        // Load the manifest and verify artifacts: must have universal + android, but no windows
        final loaded = ManifestConverter.load(dest.path);
        expect(loaded.releaseId, equals('2.0.0'));
        expect(loaded.artifacts.length, equals(10));
        expect(loaded.artifacts.every((a) => a.component != 'windows'), isTrue);
      });

      test('Forged PMSI manifest against legitimate releases.json throws PackDownloadIntegrityException', () async {
        final forgedManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '2.0.0',
          engineRevision: 'forged_engine',
          totalUncompressedSize: 5000,
          artifacts: [
            ManifestArtifact(
              path: 'universal/forged.txt',
              routingType: 'cdc',
              finalHash: 'forged_hash',
              finalSize: 5000,
              component: 'universal',
              hostOs: 'any',
              hostArch: 'any',
              targetAbi: 'any',
              chunks: [
                ManifestChunk(
                  hash: 'xxh128:99999999999999999999999999999999',
                  size: 5000,
                ),
              ],
            ),
          ],
        );
        final forgedBytes = ShardedManifestCodec.encode(forgedManifest);

        // Put forged manifest on server, but leave legitimate releases.json with legitimate index SHA
        File(p.join(t3ServerDir.path, 'manifest_2.0.0.fb.zst'))
            .writeAsBytesSync(forgedBytes);

        final dest = File(p.join(t3TempDir.path, 'client', 'forged.fb.zst'));
        final filter = ComponentFilter.all().copyWith(
          components: {'android'},
          hostOs: 'linux',
          hostArch: 'x64',
          targetAbis: {'arm64'},
        );

        expect(
          () => t3Downloader.fetchManifest(
            serverUrl: Uri.parse('http://${t3Server.host}:${t3Server.port}'),
            version: '2.0.0',
            destinationFile: dest,
            filter: filter,
          ),
          throwsA(isA<PackDownloadIntegrityException>()),
        );
      });

      test('SEC2: Forged manifest_index_sha256 with no sha256 in releases.json throws ManifestVerificationException when caller pins expectedSha256', () async {
        final forgedManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '2.0.0',
          engineRevision: 'forged_sec2',
          totalUncompressedSize: 8000,
          artifacts: [
            ManifestArtifact(
              path: 'android/bin/libforged.so',
              routingType: 'cdc',
              finalHash: 'forged_lib_hash',
              finalSize: 8000,
              component: 'android',
              hostOs: 'linux',
              hostArch: 'x64',
              targetAbi: 'arm64',
              chunks: [
                ManifestChunk(
                  hash: 'xxh128:88888888888888888888888888888888',
                  size: 8000,
                ),
              ],
            ),
          ],
        );
        final forgedBytes = ShardedManifestCodec.encode(forgedManifest);
        final forgedIndexSha = crypto.sha256
            .convert(Uint8List.sublistView(forgedBytes, 0, 4096))
            .toString();

        File(p.join(t3ServerDir.path, 'manifest_2.0.0.fb.zst'))
            .writeAsBytesSync(forgedBytes);

        // SEC2: server's releases.json has forged manifest_index_sha256 and NO sha256
        final forgedReleasesJson = {
          'releases': [
            {
              'version': '2.0.0',
              'manifest_index_sha256': forgedIndexSha,
              'archive': 'manifest_2.0.0.fb.zst',
            },
          ],
        };
        File(p.join(t3ServerDir.path, 'releases.json'))
            .writeAsStringSync(jsonEncode(forgedReleasesJson));

        final dest = File(
          p.join(t3TempDir.path, 'client', 'forged_sec2.fb.zst'),
        );
        final filter = ComponentFilter.all().copyWith(
          components: {'android'},
          hostOs: 'linux',
          hostArch: 'x64',
          targetAbis: {'arm64'},
        );

        expect(
          () => t3Downloader.fetchManifest(
            serverUrl: Uri.parse('http://${t3Server.host}:${t3Server.port}'),
            version: '2.0.0',
            destinationFile: dest,
            expectedSha256: t3FullSha256,
            requireManifestSha256: true,
            filter: filter,
          ),
          throwsA(isA<ManifestVerificationException>()),
        );
      });

      test('SEC5: Server copies real sha256 alongside forged manifest_index_sha256 throws ManifestVerificationException when caller pins expectedSha256', () async {
        final forgedManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '2.0.0',
          engineRevision: 'forged_sec5',
          totalUncompressedSize: 8000,
          artifacts: [
            ManifestArtifact(
              path: 'android/bin/libforged.so',
              routingType: 'cdc',
              finalHash: 'forged_lib_hash',
              finalSize: 8000,
              component: 'android',
              hostOs: 'linux',
              hostArch: 'x64',
              targetAbi: 'arm64',
              chunks: [
                ManifestChunk(
                  hash: 'xxh128:88888888888888888888888888888888',
                  size: 8000,
                ),
              ],
            ),
          ],
        );
        final forgedBytes = ShardedManifestCodec.encode(forgedManifest);
        final forgedIndexSha = crypto.sha256
            .convert(Uint8List.sublistView(forgedBytes, 0, 4096))
            .toString();

        File(p.join(t3ServerDir.path, 'manifest_2.0.0.fb.zst'))
            .writeAsBytesSync(forgedBytes);

        // SEC5: attacker copies the real sha256 alongside the forged manifest_index_sha256
        final forgedReleasesJson = {
          'releases': [
            {
              'version': '2.0.0',
              'sha256': t3FullSha256,
              'manifest_index_sha256': forgedIndexSha,
              'archive': 'manifest_2.0.0.fb.zst',
            },
          ],
        };
        File(p.join(t3ServerDir.path, 'releases.json'))
            .writeAsStringSync(jsonEncode(forgedReleasesJson));

        final dest = File(
          p.join(t3TempDir.path, 'client', 'forged_sec5.fb.zst'),
        );
        final filter = ComponentFilter.all().copyWith(
          components: {'android'},
          hostOs: 'linux',
          hostArch: 'x64',
          targetAbis: {'arm64'},
        );

        expect(
          () => t3Downloader.fetchManifest(
            serverUrl: Uri.parse('http://${t3Server.host}:${t3Server.port}'),
            version: '2.0.0',
            destinationFile: dest,
            expectedSha256: t3FullSha256,
            requireManifestSha256: true,
            filter: filter,
          ),
          throwsA(isA<ManifestVerificationException>()),
        );
      });

      test(
        'Corrupted shard frame throws PackDownloadIntegrityException',
        () async {
          // Corrupt the server file's shard bytes
          final corruptedBytes = Uint8List.fromList(t3FullShardedBytes);
          // Find shard 1 offset from directory and tamper
          final dir = ShardedManifestCodec.parseDirectory(
            Uint8List.sublistView(t3FullShardedBytes, 0, 4096),
          );
          final shard1 = dir.shards.firstWhere(
            (s) => s.key.component == 'android',
          );
          corruptedBytes[shard1.byteOffset + 15] ^= 0xFF;

          File(p.join(t3ServerDir.path, 'manifest_2.0.0.fb.zst'))
              .writeAsBytesSync(corruptedBytes);

          final dest = File(
            p.join(t3TempDir.path, 'client', 'corrupted.fb.zst'),
          );
          final filter = ComponentFilter.all().copyWith(
            components: {'android'},
            hostOs: 'linux',
            hostArch: 'x64',
            targetAbis: {'arm64'},
          );

          expect(
            () => t3Downloader.fetchManifest(
              serverUrl: Uri.parse('http://${t3Server.host}:${t3Server.port}'),
              version: '2.0.0',
              destinationFile: dest,
              expectedIndexSha256: t3IndexSha256,
              filter: filter,
            ),
            throwsA(isA<PackDownloadIntegrityException>()),
          );
        },
      );

      test('Seamless fallback to monolithic single-frame manifest', () async {
        // Write a legacy monolithic .fb.zst (starts with 0xFD2FB528)
        final legacyFile = File(
          p.join(t3ServerDir.path, 'manifest_3.0.0.fb.zst'),
        );
        ManifestConverter.save(t3Manifest, legacyFile.path, sharded: false);
        final legacyBytes = legacyFile.readAsBytesSync();
        final legacySha = crypto.sha256.convert(legacyBytes).toString();

        final dest = File(p.join(t3TempDir.path, 'client', 'legacy.fb.zst'));
        final filter = ComponentFilter.all().copyWith(
          components: {'android'},
          hostOs: 'linux',
          hostArch: 'x64',
          targetAbis: {'arm64'},
        );

        final result = await t3Downloader.fetchManifest(
          serverUrl: Uri.parse('http://${t3Server.host}:${t3Server.port}'),
          version: '3.0.0',
          destinationFile: dest,
          expectedSha256: legacySha,
          filter: filter,
        );

        expect(result.path, equals(dest.path));
        expect(dest.existsSync(), isTrue);
        expect(t3Downloader.lastManifestWireBytes, equals(legacyBytes.length));

        final loaded = ManifestConverter.load(dest.path);
        expect(loaded.releaseId, equals(t3Manifest.releaseId));
      });
    });
  });
}
