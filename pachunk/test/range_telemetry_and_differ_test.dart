// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// Regression tests for HTTP Range coalescing wire telemetry in
// `PackDownloader` and wire-size accounting in `ManifestDiffer`.
//
// A few assertions reach new API surface through `dynamic` / `Function.apply`
// so this file compiles against the pre-fix code and each bug fails as an
// individual test instead of as a whole-file load error.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/worker_pool.dart';
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:pachunk/src/cli/pack_cli_runner.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';
import 'package:pachunk/zucchini_process.dart';

Uint8List _randomBytes(int length, int seed) {
  final rng = math.Random(seed);
  return Uint8List.fromList(List.generate(length, (_) => rng.nextInt(256)));
}

/// Waits until [server]'s `bytesServed` counter stops changing, so that
/// server-side accounting that runs after the last body byte is flushed has
/// been applied.
Future<int> _settledBytesServed(PackServer server) async {
  var last = server.bytesServed;
  for (var i = 0; i < 40; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    final now = server.bytesServed;
    if (now == last && i >= 1) return now;
    last = now;
  }
  return last;
}

Future<String> _capturePrints(Future<void> Function() body) async {
  final buffer = StringBuffer();
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) => buffer.writeln(line),
    ),
  );
  return buffer.toString();
}

int? _lastIntMatch(RegExp pattern, String text) {
  final matches = pattern.allMatches(text).toList();
  if (matches.isEmpty) return null;
  return int.parse(matches.last.group(1)!);
}

final RegExp _totalWirePattern = RegExp(
  r'Total Pipeline Wire:\s+[\d.]+ MB \((\d+) bytes\)',
);

List<Uint8List> _cdcSlices(Uint8List bytes, FastCdcConfig cfg) {
  final boundaries = FastCDC.computeBoundaries(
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
  return [
    for (final b in boundaries) Uint8List.sublistView(bytes, b.$1, b.$2 + 1),
  ];
}

/// Expected wire bytes for fetching every unique target chunk that is not
/// already present in [srcBytes]: each chunk is compressed on its own (as
/// stored in a packfile) and shared chunks are fetched only once.
int _expectedPerChunkWire(
  Uint8List? srcBytes,
  Uint8List tgtBytes,
  FastCdcConfig cfg, {
  Set<String>? fetched,
}) {
  final srcHashes = <String>{
    if (srcBytes != null)
      for (final s in _cdcSlices(srcBytes, cfg)) xxh3_128(s).toHex(),
  };
  final seen = fetched ?? <String>{};
  var wire = 0;
  for (final s in _cdcSlices(tgtBytes, cfg)) {
    final hex = xxh3_128(s).toHex();
    if (srcHashes.contains(hex) || !seen.add(hex)) continue;
    wire += TriPathDispatcher.compressZstd(s, level: 9).length;
  }
  return wire;
}

const FastCdcConfig _smallCdc = FastCdcConfig(
  minSize: 256,
  avgSize: 1024,
  maxSize: 4096,
  maskS: 0x3FF,
  maskL: 0xFF,
);

void main() {
  group('PackDownloader HTTP Range wire telemetry', () {
    late Directory tempDir;
    late Directory serverDir;
    late PackServer server;
    late List<PackEntry> entries;
    late Map<String, Uint8List> rawByHash;
    late Map<String, PackEntry> entryMap;

    // Chunk layout (sorted by pack offset): small, 8 KiB, small, 8 KiB, small.
    // Random payloads are incompressible, so each 8 KiB chunk stays ~8 KiB on
    // the wire: below the legacy 16 KiB coalescing default, far above the
    // ~65-byte cost of an extra multiplexed HTTP/2 request.
    const chunkSizes = [1024, 8192, 1024, 8192, 1024];

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('range_telemetry_test_');
      serverDir = Directory(p.join(tempDir.path, 'server'))..createSync();
      final writer = PackfileWriter();
      rawByHash = {};
      for (var i = 0; i < chunkSizes.length; i++) {
        final data = _randomBytes(chunkSizes[i], 1000 + i);
        rawByHash[xxh3_128(data).toHex()] = data;
        writer.addChunkByData(data);
      }
      final packBytes = writer.toBytes();
      File(p.join(serverDir.path, 'packs', '1.0.0.pack'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(packBytes);
      // Same pack exposed only at the second candidate URL (`/<v>.pack`) to
      // exercise candidate failover.
      File(p.join(serverDir.path, '2.0.0.pack')).writeAsBytesSync(packBytes);

      final header = PackfileReader.parseHeader(packBytes);
      entries = header.entries.toList()
        ..sort((a, b) => a.offset.compareTo(b.offset));
      expect(entries, hasLength(chunkSizes.length));
      for (var i = 0; i < entries.length; i++) {
        expect(
          entries[i].hashHex,
          equals(xxh3_128(_randomBytes(chunkSizes[i], 1000 + i)).toHex()),
          reason: 'pack entries must follow insertion order',
        );
      }
      entryMap = {for (final e in entries) e.hashHex: e};
      server = await PackServer.startServer(rootDir: serverDir, port: 0);
    });

    tearDown(() async {
      await server.stop();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    Map<String, PackEntry> subset(List<int> indexes) => {
      for (final i in indexes) entries[i].hashHex: entries[i],
    };

    // Downloaded maps are canonical (they also answer to `xxh128:` aliases),
    // so verify by lookup rather than by comparing key sets.
    void expectChunks(
      Map<String, Uint8List> chunks,
      Map<String, PackEntry> expected,
    ) {
      for (final hash in expected.keys) {
        expect(chunks[hash], equals(rawByHash[hash]), reason: hash);
      }
    }

    test('downloadMissingChunks reports bridged gap bytes so totalWireBytes '
        'equals PackServer bytesServed', () async {
      final downloader = PackDownloader();
      final clientDb = ClientCasDb.open(p.join(tempDir.path, 'cas.db'));
      addTearDown(() {
        downloader.close();
        clientDb.dispose();
      });

      final missing = [
        for (final i in [0, 2])
          MissingChunk(
            hashBlob: entries[i].hashBlob,
            hashHex: entries[i].hashHex,
            size: chunkSizes[i],
          ),
      ];
      final before = await _settledBytesServed(server);
      final stats = await downloader.downloadMissingChunks(
        serverUrl: server.url,
        version: '1.0.0',
        missingChunks: missing,
        clientDb: clientDb,
        packUrl: '/packs/1.0.0.pack',
        chunkEntries: entryMap,
        coalesceGapThreshold: 1024 * 1024,
      );
      final served = await _settledBytesServed(server) - before;

      expect(stats.totalChunks, equals(2));
      expect(stats.httpRequests, equals(1));
      expect(
        served,
        equals(entries[2].offset + entries[2].length - entries[0].offset),
        reason: 'Exactly one coalesced Range request (no probe) is served',
      );
      expect(
        stats.totalWireBytes,
        equals(served),
        reason:
            'totalWireBytes must include the ${entries[1].length} discarded '
            'gap bytes downloaded inside the coalesced Range',
      );
      final dynamic dynStats = stats;
      expect(dynStats.coalescedGapBytes, equals(entries[1].length));
      expect(dynStats.coalescedGapCount, equals(1));
    });

    test('downloadRelease SessionTelemetry wire bytes equal PackServer '
        'bytesServed end-to-end', () async {
      final ciCas = CasPool(Directory(p.join(tempDir.path, 'ci_cas')));
      final builder = CiManifestBuilder(casPool: ciCas);
      final base = _randomBytes(400 * 1024, 7);
      final modified = Uint8List.fromList(base)
        ..setRange(200 * 1024, 202 * 1024, _randomBytes(2048, 8));
      final releases = {'3.0.0': base, '3.1.0': modified};
      for (final MapEntry(key: version, value: bytes) in releases.entries) {
        final src = Directory(p.join(tempDir.path, 'src_$version'));
        File(p.join(src.path, 'bin', 'tools.snapshot'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(bytes);
        File(p.join(src.path, 'README.md'))
            .writeAsStringSync('release $version\n' * 64);
        await builder.buildManifest(
          sourceDir: src,
          version: version,
          outputDbPath: p.join(serverDir.path, 'manifest_$version.db'),
          outputPackPath: p.join(serverDir.path, 'packs', '$version.pack'),
        );
      }

      final downloader = PackDownloader();
      final clientDb = ClientCasDb.open(p.join(tempDir.path, 'e2e_cas.db'));
      addTearDown(() {
        downloader.close();
        clientDb.dispose();
      });

      final seed = await downloader.downloadRelease(
        serverUrl: server.url,
        version: '3.0.0',
        clientDb: clientDb,
        outputDir: Directory(p.join(tempDir.path, 'out_3.0.0')),
      );
      expect(seed.isSuccess, isTrue);

      final before = await _settledBytesServed(server);
      final report = await downloader.downloadRelease(
        serverUrl: server.url,
        version: '3.1.0',
        clientDb: clientDb,
        outputDir: Directory(p.join(tempDir.path, 'out_3.1.0')),
      );
      final served = await _settledBytesServed(server) - before;

      expect(report.isSuccess, isTrue);
      final telemetry = report.telemetry!;
      expect(telemetry.deltaChunks.count, greaterThan(0));
      expect(
        telemetry.totalWireDownloaded,
        equals(served),
        reason:
            'SessionTelemetry must account for every byte transferred over '
            'HTTP (manifest + ranges, no hidden probe or gap bytes)',
      );
      expect(
        telemetry.deltaChunks.wireBytes,
        equals(served - telemetry.metadata.totalWireBytes),
      );
    });

    test('onChunkDownloaded wire bytes sum to bytesServed for in-memory '
        'coalesced downloads', () async {
      final downloader = PackDownloader();
      addTearDown(downloader.close);
      final missing = subset([0, 2, 4]);
      var reportedWire = 0;
      final before = await _settledBytesServed(server);
      final chunks = await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/packs/1.0.0.pack',
        missingHashes: missing.keys.toSet(),
        chunkEntries: missing,
        coalesceGapThreshold: 1024 * 1024,
        onChunkDownloaded: (hash, wire, uncompressed) => reportedWire += wire,
      );
      final served = await _settledBytesServed(server) - before;

      expectChunks(chunks, missing);
      expect(reportedWire, equals(served));
    });

    test('default PackDownloader does not download multi-KiB unchanged '
        'chunks sitting between missing chunks', () async {
      final downloader = PackDownloader();
      addTearDown(downloader.close);
      final missing = subset([0, 2, 4]);
      final beforeBytes = await _settledBytesServed(server);
      final beforeRanges = server.rangeRequestsServed;
      final chunks = await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/packs/1.0.0.pack',
        missingHashes: missing.keys.toSet(),
        chunkEntries: missing,
      );
      final served = await _settledBytesServed(server) - beforeBytes;

      expectChunks(chunks, missing);
      final neededBytes = missing.values.fold<int>(0, (s, e) => s + e.length);
      expect(
        served,
        equals(neededBytes),
        reason:
            'Bridging the ${entries[1].length} B and ${entries[3].length} B '
            'unchanged chunks wastes wire bytes; over multiplexed HTTP/2 a '
            'separate Range costs only ~65 B of HPACK headers',
      );
      expect(server.rangeRequestsServed - beforeRanges, equals(3));
    });

    test('PackDownloader(defaultCoalesceGapThreshold:) sets the default '
        'used when no per-call threshold is passed', () async {
      final downloader = Function.apply(PackDownloader.new, const [], {
        #defaultCoalesceGapThreshold: 1024 * 1024,
      }) as PackDownloader;
      addTearDown(downloader.close);
      final missing = subset([0, 2, 4]);
      final beforeRanges = server.rangeRequestsServed;
      final chunks = await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/packs/1.0.0.pack',
        missingHashes: missing.keys.toSet(),
        chunkEntries: missing,
      );
      expectChunks(chunks, missing);
      expect(server.rangeRequestsServed - beforeRanges, equals(1));
    });

    test('coalesceGapThreshold is an inclusive byte-gap limit: 0 merges '
        'strictly contiguous chunks, -1 disables coalescing', () async {
      final downloader = PackDownloader();
      addTearDown(downloader.close);
      final contiguous = subset([0, 1]);
      expect(
        entries[1].offset,
        equals(entries[0].offset + entries[0].length),
        reason: 'fixture chunks 0 and 1 must be back-to-back (0-byte gap)',
      );

      var beforeRanges = server.rangeRequestsServed;
      await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/packs/1.0.0.pack',
        missingHashes: contiguous.keys.toSet(),
        chunkEntries: contiguous,
        coalesceGapThreshold: 0,
      );
      expect(server.rangeRequestsServed - beforeRanges, equals(1));

      beforeRanges = server.rangeRequestsServed;
      await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/packs/1.0.0.pack',
        missingHashes: contiguous.keys.toSet(),
        chunkEntries: contiguous,
        coalesceGapThreshold: -1,
      );
      expect(server.rangeRequestsServed - beforeRanges, equals(2));
    });

    test('Zero-TOC download skips the extra bytes=0-0 probe RTT', () async {
      final downloader = PackDownloader();
      addTearDown(downloader.close);
      final missing = subset([2]);
      final beforeRanges = server.rangeRequestsServed;
      final chunks = await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/packs/1.0.0.pack',
        missingHashes: missing.keys.toSet(),
        chunkEntries: missing,
      );
      expect(chunks[entries[2].hashHex], equals(rawByHash[entries[2].hashHex]));
      expect(
        server.rangeRequestsServed - beforeRanges,
        equals(1),
        reason: 'Only the real chunk Range request should hit the server',
      );
    });

    test('Zero-TOC download still fails over to later candidate pack URLs '
        'when the primary candidate is missing', () async {
      final downloader = PackDownloader();
      addTearDown(downloader.close);
      final missing = subset([0, 2, 4]);

      // 2.0.0 lives only at `/2.0.0.pack`, the second candidate.
      final viaFallback = await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '2.0.0',
        missingHashes: missing.keys.toSet(),
        chunkEntries: missing,
        maxConcurrentRequests: 3,
      );
      expectChunks(viaFallback, missing);

      // A dead explicit packUrl falls back to the conventional locations.
      final viaMirror = await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/does-not-exist/1.0.0.pack',
        missingHashes: missing.keys.toSet(),
        chunkEntries: missing,
      );
      expectChunks(viaMirror, missing);
    });

    test('TOC-based downloadMissingChunks reports exact header wire bytes so '
        'totalWireBytes + tocWireBytes equals bytesServed', () async {
      final downloader = PackDownloader();
      final clientDb = ClientCasDb.open(p.join(tempDir.path, 'toc_cas.db'));
      addTearDown(() {
        downloader.close();
        clientDb.dispose();
      });
      final missing = [
        for (final i in [0, 2, 4])
          MissingChunk(
            hashBlob: entries[i].hashBlob,
            hashHex: entries[i].hashHex,
            size: chunkSizes[i],
          ),
      ];

      final before = await _settledBytesServed(server);
      final stats = await downloader.downloadMissingChunks(
        serverUrl: server.url,
        version: '1.0.0',
        missingChunks: missing,
        clientDb: clientDb,
        packUrl: '/packs/1.0.0.pack',
      );
      final served = await _settledBytesServed(server) - before;

      expect(stats.totalChunks, equals(3));
      expect(stats.metadata.tocWireBytes, greaterThan(0));
      expect(
        stats.totalWireBytes + stats.metadata.tocWireBytes,
        equals(served),
        reason:
            'Header/TOC bytes must be the exact bytes fetched over HTTP, not '
            'an estimate from compressedTocSize',
      );
      final dynamic dynDownloader = downloader;
      expect(
        dynDownloader.lastTocWireBytes,
        equals(stats.metadata.tocWireBytes),
      );

      // A Zero-TOC download fetches no header and resets the counter.
      await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '1.0.0',
        packUrl: '/packs/1.0.0.pack',
        missingHashes: subset([1]).keys.toSet(),
        chunkEntries: subset([1]),
      );
      expect(dynDownloader.lastTocWireBytes, equals(0));
    });

    test('Zero-TOC is not used when the Zstd dictionary entry is unknown, so '
        'dictionary-compressed chunks still decode', () async {
      final dictBytes = Uint8List.fromList(
        utf8.encode(
          List.generate(
            400,
            (i) => 'flutter engine artifact line $i shared dictionary text\n',
          ).join(),
        ),
      );
      final writer = PackfileWriter()..setDictionary(dictBytes);
      final raw = <Uint8List>[
        for (var i = 0; i < 3; i++)
          Uint8List.fromList(
            utf8.encode(
              List.generate(
                60,
                (j) =>
                    'flutter engine artifact line ${i * 60 + j} '
                    'shared dictionary text\n',
              ).join(),
            ),
          ),
      ];
      raw.forEach(writer.addChunkByData);
      final packBytes = writer.toBytes();
      File(p.join(serverDir.path, 'packs', '9.0.0.pack'))
          .writeAsBytesSync(packBytes);
      final header = PackfileReader.parseHeader(packBytes);
      expect(header.hasZdict, isTrue);
      final dictHex = xxh3_128(dictBytes).toHex();
      final chunkEntries = <String, PackEntry>{
        for (final data in raw)
          xxh3_128(data).toHex(): header.getEntry(xxh3_128(data).toHex())!,
      };

      final downloader = PackDownloader();
      addTearDown(downloader.close);
      final chunks = await downloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '9.0.0',
        packUrl: '/packs/9.0.0.pack',
        dictHash: dictHex,
        missingHashes: chunkEntries.keys.toSet(),
        // Only the content chunks carry Zero-TOC coordinates; the dictionary
        // must then come from the packfile TOC.
        chunkEntries: chunkEntries,
      );
      for (final data in raw) {
        expect(chunks[xxh3_128(data).toHex()], equals(data));
      }
    });

    test('PackDownloader defaults to kDefaultMaxConcurrentRequests = 64 and '
        'reuses a pinned dictionary + DecompressSession across ranges', () async {
      expect(PackDownloader.kDefaultMaxConcurrentRequests, equals(64));
      final defaultDownloader = PackDownloader();
      addTearDown(defaultDownloader.close);
      expect(defaultDownloader.defaultMaxConcurrentRequests, equals(64));

      final customDownloader = PackDownloader(defaultMaxConcurrentRequests: 16);
      addTearDown(customDownloader.close);
      expect(customDownloader.defaultMaxConcurrentRequests, equals(16));

      // Build a dictionary-compressed pack with 40 chunks (20 missing
      // non-contiguous chunks separated by 20 unchanged chunks so gap=64 B
      // produces 20 separate HTTP/2 Range requests).
      final dictBytes = Uint8List.fromList(
        utf8.encode(
          List.generate(
            500,
            (i) => 'shared zstd dictionary symbol line $i for range pool\n',
          ).join(),
        ),
      );
      final writer = PackfileWriter()..setDictionary(dictBytes);
      final rawChunks = <Uint8List>[
        for (var i = 0; i < 40; i++)
          Uint8List.fromList(
            utf8.encode(
              List.generate(
                120,
                (j) =>
                    'chunk_payload_${i}_row_$j: '
                    'shared zstd dictionary symbol line ${(i * 7 + j) % 500} '
                    'for range pool\n',
              ).join(),
            ),
          ),
      ];
      rawChunks.forEach(writer.addChunkByData);
      final packBytes = writer.toBytes();
      File(p.join(serverDir.path, 'packs', '10.0.0.pack'))
          .writeAsBytesSync(packBytes);
      final header = PackfileReader.parseHeader(packBytes);
      final dictHex = xxh3_128(dictBytes).toHex();
      final allEntries = <String, PackEntry>{
        dictHex: header.getEntry(dictHex)!,
        for (final c in rawChunks)
          xxh3_128(c).toHex(): header.getEntry(xxh3_128(c).toHex())!,
      };
      final evenMissing = <String>{
        for (var i = 0; i < rawChunks.length; i += 2)
          xxh3_128(rawChunks[i]).toHex(),
      };

      final beforeRanges = server.rangeRequestsServed;
      final fetched = await defaultDownloader.downloadMissingChunksToMemory(
        serverUrl: server.url,
        version: '10.0.0',
        packUrl: '/packs/10.0.0.pack',
        dictHash: dictHex,
        missingHashes: evenMissing,
        chunkEntries: allEntries,
      );
      // 1 dictionary range + 20 non-contiguous chunk ranges = 21 Range requests
      expect(server.rangeRequestsServed - beforeRanges, equals(21));
      for (var i = 0; i < rawChunks.length; i += 2) {
        final hex = xxh3_128(rawChunks[i]).toHex();
        expect(fetched[hex], equals(rawChunks[i]));
      }
    });
  });

  group('pachunk_patch --coalesce-gap', () {
    late Directory tempDir;
    late Directory serverDir;
    late PackServer server;

    setUpAll(() async {
      tempDir = Directory.systemTemp.createTempSync('coalesce_gap_cli_test_');
      serverDir = Directory(p.join(tempDir.path, 'server'))..createSync();
      final src = Directory(p.join(tempDir.path, 'src'));
      File(p.join(src.path, 'bin', 'tools.snapshot'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(_randomBytes(300 * 1024, 51));
      File(p.join(src.path, 'README.md')).writeAsStringSync('cli\n' * 256);
      await CiManifestBuilder(
        casPool: CasPool(Directory(p.join(tempDir.path, 'ci_cas'))),
      ).buildManifest(
        sourceDir: src,
        version: '5.0.0',
        outputDbPath: p.join(serverDir.path, 'manifest_5.0.0.db'),
        outputPackPath: p.join(serverDir.path, 'packs', '5.0.0.pack'),
      );
      server = await PackServer.startServer(rootDir: serverDir, port: 0);
    });

    tearDownAll(() async {
      await server.stop();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    Future<ProcessResult> runDownload(String name, String gap) {
      return Process.run(Platform.executable, [
        p.join(Directory.current.path, 'bin', 'pachunk_patch.dart'),
        'download',
        '5.0.0',
        p.join(tempDir.path, 'out_$name'),
        '--server=${server.url}',
        '--db=${p.join(tempDir.path, 'cas_$name.db')}',
        '--coalesce-gap=$gap',
      ]);
    }

    test('rejects a non-integer value with a usage error', () async {
      final res = await runDownload('invalid', 'abc');
      expect(res.exitCode, equals(64));
      expect(
        res.stderr as String,
        contains('Invalid --coalesce-gap value "abc"'),
      );
    });

    test('plumbs the gap into PackDownloader range coalescing', () async {
      var before = server.rangeRequestsServed;
      final split = await runDownload('split', '-1');
      expect(split.exitCode, equals(0), reason: '${split.stderr}');
      final splitRanges = server.rangeRequestsServed - before;

      before = server.rangeRequestsServed;
      final merged = await runDownload('merged', '${1024 * 1024}');
      expect(merged.exitCode, equals(0), reason: '${merged.stderr}');
      final mergedRanges = server.rangeRequestsServed - before;

      expect(
        splitRanges,
        greaterThan(mergedRanges),
        reason:
            '--coalesce-gap=-1 must issue one Range per chunk while a 1 MiB '
            'gap coalesces adjacent chunks',
      );
    });

    test('validates and plumbs --max-concurrent-requests', () async {
      final invalid = await Process.run(Platform.executable, [
        p.join(Directory.current.path, 'bin', 'pachunk_patch.dart'),
        'download',
        '5.0.0',
        p.join(tempDir.path, 'out_invalid_conc'),
        '--server=${server.url}',
        '--db=${p.join(tempDir.path, 'cas_invalid_conc.db')}',
        '--max-concurrent-requests=0',
      ]);
      expect(invalid.exitCode, equals(64));
      expect(
        invalid.stderr as String,
        contains('Invalid --max-concurrent-requests value "0"'),
      );

      final valid = await Process.run(Platform.executable, [
        p.join(Directory.current.path, 'bin', 'pachunk_patch.dart'),
        'download',
        '5.0.0',
        p.join(tempDir.path, 'out_valid_conc'),
        '--server=${server.url}',
        '--db=${p.join(tempDir.path, 'cas_valid_conc.db')}',
        '--max-concurrent-requests=32',
      ]);
      expect(valid.exitCode, equals(0), reason: '${valid.stderr}');
    });
  });

  group('ManifestDiffer wire accounting', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('manifest_differ_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    String h(int n) => 'xxh128:${n.toRadixString(16).padLeft(32, '0')}';

    NormalizationMetadata norm(List<ManifestChunk> refsChunks) =>
        NormalizationMetadata(
          engine: 'zucchini',
          skeletonSize: 3 * 4096,
          skeletonHash: h(0xAAA),
          refsSize: 600,
          refsHash: h(0xBBB),
          refsUrl: 'refs/lib/libapp.so.refs.zstd',
          refsChunks: refsChunks,
        );

    test('diffManifests counts normalization.refsChunks and reports '
        'per-chunk packLength wire bytes with coalesced gaps', () async {
      final manifestA = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: 3 * 4096,
        artifacts: [
          ManifestArtifact(
            path: 'lib/libapp.so',
            routingType: 'normalized_cdc',
            finalSize: 3 * 4096,
            finalHash: 'sha256:${'1' * 64}',
            chunks: [
              ManifestChunk(hash: h(1), size: 4096),
              ManifestChunk(hash: h(2), size: 4096),
            ],
            normalization: norm([
              ManifestChunk(hash: h(101), size: 300),
              ManifestChunk(hash: h(102), size: 300),
            ]),
          ),
        ],
      );
      final manifestB = ReleaseManifest(
        releaseId: '1.1.0',
        totalUncompressedSize: 3 * 4096 + 9000,
        artifacts: [
          ManifestArtifact(
            path: 'lib/libapp.so',
            routingType: 'normalized_cdc',
            finalSize: 3 * 4096,
            finalHash: 'sha256:${'2' * 64}',
            chunks: [
              ManifestChunk(
                hash: h(1),
                size: 4096,
                packOffset: 100,
                packLength: 900,
              ),
              ManifestChunk(
                hash: h(3),
                size: 4096,
                packOffset: 1000,
                packLength: 700,
              ),
              // No pack coordinates: falls back to the raw chunk size.
              ManifestChunk(hash: h(4), size: 4096),
            ],
            normalization: norm([
              ManifestChunk(
                hash: h(101),
                size: 300,
                packOffset: 4000,
                packLength: 150,
              ),
              // 20-byte gap after chunk h(3): bridged by the 64 B default.
              ManifestChunk(
                hash: h(103),
                size: 300,
                packOffset: 1720,
                packLength: 300,
              ),
            ]),
          ),
          ManifestArtifact(
            path: 'data/blob.bin',
            routingType: 'blob',
            finalSize: 9000,
            finalHash: 'sha256:${'3' * 64}',
            blob: BlobMetadata(
              compressedSize: 2000,
              compressionAlgorithm: 'zstd',
              blobHash: h(0xB10B),
              blobUrl: 'blobs/data/blob.bin.zstd',
              blobPackOffset: 5000,
              blobPackLength: 2000,
            ),
          ),
        ],
      );
      final fileA = File(p.join(tempDir.path, 'manifest_a.json'))
        ..writeAsStringSync(manifestA.toPrettyJson());
      final fileB = File(p.join(tempDir.path, 'manifest_b.json'))
        ..writeAsStringSync(manifestB.toPrettyJson());

      final out = await _capturePrints(
        () => ManifestDiffer.diffManifests(fileA, fileB, jsonOutput: true),
      );
      final json = jsonDecode(out) as Map<String, dynamic>;
      final delta = json['delta'] as Map<String, dynamic>;
      expect(
        delta['newUniqueChunks'],
        equals(3),
        reason: 'h(3), h(4) and refs chunk h(103) are new',
      );
      expect(delta['sharedUniqueChunks'], equals(2));
      expect(delta['removedUniqueChunks'], equals(2));
      expect(
        (json['manifestB'] as Map<String, dynamic>)['uniqueChunks'],
        equals(5),
      );

      final wire = json['wire'] as Map<String, dynamic>?;
      expect(wire, isNotNull, reason: 'JSON report must expose wire bytes');
      expect(wire!['newChunkWireBytes'], equals(700 + 300 + 4096));
      expect(wire['chunksWithoutPackLength'], equals(1));
      expect(wire['newBlobWireBytes'], equals(2000));
      expect(wire['manifestWireBytes'], equals(fileB.lengthSync()));
      expect(wire['coalesceGapThreshold'], equals(64));
      expect(wire['coalescedGapBytes'], equals(20));
      expect(wire['coalescedGapCount'], equals(1));
      expect(wire['httpRangeRequests'], equals(2));
      expect(
        wire['totalWireBytes'],
        equals(700 + 300 + 4096 + 2000 + 20 + fileB.lengthSync()),
      );
    });

    test('diffSingleFiles sums per-chunk compressed wire for unique missing '
        'chunks instead of one concatenated Zstd stream', () async {
      final base = _randomBytes(96 * 1024, 21);
      final newBlock = _randomBytes(24 * 1024, 22);
      final tgt = BytesBuilder(copy: false)
        ..add(Uint8List.sublistView(base, 0, 48 * 1024))
        ..add(newBlock)
        ..add(newBlock)
        ..add(newBlock)
        ..add(Uint8List.sublistView(base, 48 * 1024));
      final tgtBytes = tgt.takeBytes();
      final srcFile = File(p.join(tempDir.path, 'a', 'notes.txt'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(base);
      final tgtFile = File(p.join(tempDir.path, 'b', 'notes.txt'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(tgtBytes);

      final out = await _capturePrints(
        () => ManifestDiffer.diffSingleFiles(
          srcFile,
          tgtFile,
          fastCdcConfig: _smallCdc,
        ),
      );
      expect(
        _lastIntMatch(_totalWirePattern, out),
        equals(_expectedPerChunkWire(base, tgtBytes, _smallCdc)),
      );
    });

    test('diffSingleFiles routes extension-less executables by magic bytes '
        'and keeps refs <= 256 KiB as one whole blob', () async {
      final srcPath = File('/bin/cp');
      final tgtPath = File('/bin/ls');
      if (!Platform.isLinux || !srcPath.existsSync() || !tgtPath.existsSync()) {
        markTestSkipped('requires Linux ELF binaries /bin/cp and /bin/ls');
        return;
      }
      final srcBytes = srcPath.readAsBytesSync();
      final tgtBytes = tgtPath.readAsBytesSync();
      final srcSplit = ZucchiniRunner.splitBytes(srcBytes);
      final tgtSplit = ZucchiniRunner.splitBytes(tgtBytes);
      if (!srcSplit.success ||
          !tgtSplit.success ||
          tgtSplit.refsBytes == null ||
          srcSplit.refsBytes == null) {
        markTestSkipped('Zucchini cannot split the host ELF binaries');
        return;
      }
      final tgtRefs = tgtSplit.refsBytes!;
      expect(tgtRefs.length, lessThanOrEqualTo(262144));
      expect(tgtRefs.length, greaterThan(4096));

      final srcFile = File(p.join(tempDir.path, 'a', 'tool'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(srcBytes);
      final tgtFile = File(p.join(tempDir.path, 'b', 'tool'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(tgtBytes);

      final out = await _capturePrints(
        () => ManifestDiffer.diffSingleFiles(
          srcFile,
          tgtFile,
          fastCdcConfig: _smallCdc,
        ),
      );
      expect(
        out,
        contains('NORMALIZED CDC'),
        reason: 'ELF magic must route to normalized_cdc like CI ingestion',
      );
      final skelChunks = _lastIntMatch(
        RegExp(r'Skeleton Machine Code:\s*[\d.]+ MB \((\d+) chunks\)'),
        out,
      );
      expect(
        skelChunks,
        equals(_cdcSlices(tgtSplit.skeletonBytes!, _smallCdc).length),
        reason: 'skeleton must be chunked with the provided FastCdcConfig',
      );
      final refsChunks = _lastIntMatch(
        RegExp(r'Pointer Relocation Table:\s*[\d.]+ MB \((\d+) chunks\)'),
        out,
      );
      expect(
        refsChunks,
        equals(1),
        reason: 'refs <= 256 KiB are stored as one whole blob by CI',
      );
      final expectedWire =
          _expectedPerChunkWire(
            srcSplit.skeletonBytes!,
            tgtSplit.skeletonBytes!,
            _smallCdc,
          ) +
          TriPathDispatcher.compressZstd(tgtRefs, level: 9).length;
      expect(_lastIntMatch(_totalWirePattern, out), equals(expectedWire));
    });

    test('diffDirectories honours FastCdcConfig and reports wire bytes for '
        'modified and new files', () async {
      final srcDir = Directory(p.join(tempDir.path, 'src'))..createSync();
      final tgtDir = Directory(p.join(tempDir.path, 'tgt'))..createSync();
      final base = _randomBytes(40 * 1024, 31);
      final changed = Uint8List.fromList(base)
        ..setRange(20 * 1024, 21 * 1024, _randomBytes(1024, 32));
      final added = _randomBytes(6 * 1024, 33);
      final same = _randomBytes(5 * 1024, 34);
      File(p.join(srcDir.path, 'data.txt')).writeAsBytesSync(base);
      File(p.join(srcDir.path, 'same.txt')).writeAsBytesSync(same);
      File(p.join(tgtDir.path, 'data.txt')).writeAsBytesSync(changed);
      File(p.join(tgtDir.path, 'same.txt')).writeAsBytesSync(same);
      File(p.join(tgtDir.path, 'new.txt')).writeAsBytesSync(added);

      final out = await _capturePrints(
        () => ManifestDiffer.diffDirectories(
          srcDir,
          tgtDir,
          fastCdcConfig: _smallCdc,
        ),
      );
      final fetched = <String>{};
      final expectedWire =
          _expectedPerChunkWire(base, changed, _smallCdc, fetched: fetched) +
          _expectedPerChunkWire(null, added, _smallCdc, fetched: fetched);
      expect(_lastIntMatch(_totalWirePattern, out), equals(expectedWire));
    });

    test('diffManifests does not coalesce the dedicated Zstd dictionary fetch with data chunk ranges', () async {
      final manifestA = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: 0,
        artifacts: const [],
      );
      final manifestB = ReleaseManifest(
        releaseId: '1.1.0',
        totalUncompressedSize: 4096,
        dictHash: h(0xD1C7),
        dictOffset: 100,
        dictLength: 1000,
        artifacts: [
          ManifestArtifact(
            path: 'lib/data.bin',
            routingType: 'cdc',
            finalSize: 4096,
            finalHash: 'sha256:${'a' * 64}',
            chunks: [
              // 20-byte gap after dict (100..1099), within the 64 B threshold,
              // but PackDownloader fetches the dictionary in a dedicated Range!
              ManifestChunk(
                hash: h(10),
                size: 4096,
                packOffset: 1120,
                packLength: 500,
              ),
            ],
          ),
        ],
      );
      final fileA = File(p.join(tempDir.path, 'dict_a.json'))
        ..writeAsStringSync(manifestA.toPrettyJson());
      final fileB = File(p.join(tempDir.path, 'dict_b.json'))
        ..writeAsStringSync(manifestB.toPrettyJson());

      final out = await _capturePrints(
        () => ManifestDiffer.diffManifests(fileA, fileB, jsonOutput: true),
      );
      final wire =
          (jsonDecode(out) as Map<String, dynamic>)['wire']
              as Map<String, dynamic>;
      expect(wire['dictWireBytes'], equals(1000));
      expect(wire['newChunkWireBytes'], equals(500));
      expect(wire['coalescedGapCount'], equals(0));
      expect(wire['coalescedGapBytes'], equals(0));
      expect(wire['httpRangeRequests'], equals(2));
    });

    test('diffSingleFiles and diffDirectories treat blob-routed .sym files as whole compressed blobs', () async {
      final srcSym = _randomBytes(40 * 1024, 41);
      final tgtSym = Uint8List.fromList(srcSym)..[0] ^= 0xFF;
      final srcDir = Directory(p.join(tempDir.path, 'sym_src'))..createSync();
      final tgtDir = Directory(p.join(tempDir.path, 'sym_tgt'))..createSync();
      final srcFile = File(p.join(srcDir.path, 'engine.sym'))
        ..writeAsBytesSync(srcSym);
      final tgtFile = File(p.join(tgtDir.path, 'engine.sym'))
        ..writeAsBytesSync(tgtSym);

      final expectedBlobWire = TriPathDispatcher.compressZstd(
        tgtSym,
        level: 9,
      ).length;
      final singleOut = await _capturePrints(
        () => ManifestDiffer.diffSingleFiles(
          srcFile,
          tgtFile,
          fastCdcConfig: _smallCdc,
        ),
      );
      expect(
        _lastIntMatch(_totalWirePattern, singleOut),
        equals(expectedBlobWire),
      );

      final dirOut = await _capturePrints(
        () => ManifestDiffer.diffDirectories(
          srcDir,
          tgtDir,
          fastCdcConfig: _smallCdc,
        ),
      );
      expect(
        _lastIntMatch(_totalWirePattern, dirOut),
        equals(expectedBlobWire),
      );
    });

    test('DiffCommand and ManifestDiffSubcommand wire --coalesce-gap and --no-zucchini', () async {
      final manifestA = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: 0,
        artifacts: const [],
      );
      final manifestB = ReleaseManifest(
        releaseId: '1.1.0',
        totalUncompressedSize: 8192,
        artifacts: [
          ManifestArtifact(
            path: 'lib/a.bin',
            routingType: 'cdc',
            finalSize: 8192,
            finalHash: 'sha256:${'b' * 64}',
            chunks: [
              ManifestChunk(
                hash: h(20),
                size: 4096,
                packOffset: 100,
                packLength: 400,
              ),
              ManifestChunk(
                hash: h(21),
                size: 4096,
                packOffset: 520,
                packLength: 400,
              ),
            ],
          ),
        ],
      );
      final fileA = File(p.join(tempDir.path, 'cli_a.json'))
        ..writeAsStringSync(manifestA.toPrettyJson());
      final fileB = File(p.join(tempDir.path, 'cli_b.json'))
        ..writeAsStringSync(manifestB.toPrettyJson());

      final runner = CommandRunner<void>('pachunk_pack', 'test');
      addPackCommands(runner);
      final splitOut = await _capturePrints(
        () => runner.run([
          'manifest',
          'diff',
          fileA.path,
          fileB.path,
          '--json',
          '--coalesce-gap=-1',
        ]),
      );
      final splitWire =
          (jsonDecode(splitOut) as Map<String, dynamic>)['wire']
              as Map<String, dynamic>;
      expect(splitWire['coalesceGapThreshold'], equals(-1));
      expect(splitWire['httpRangeRequests'], equals(2));
      expect(splitWire['coalescedGapCount'], equals(0));
    });
  });

  group('DecompressSession lifecycle & off-heap safety', () {
    test('unstarted session closes cleanly and multi-batch returnOffHeap session decompresses accurately', () async {
      final idle = WorkerPool(concurrency: 2).createDecompressSession();
      await idle.close();
      expect(idle.hasUncleanWorkerExit, isFalse);

      final session = WorkerPool(concurrency: 2).createDecompressSession();
      try {
        final payloads = [
          for (var i = 0; i < 6; i++) _randomBytes(8192 + i * 512, 100 + i),
        ];
        final hashes = [for (final p in payloads) xxh3_128(p).toHex()];
        final jobs = [
          for (var i = 0; i < payloads.length; i++)
            ChunkDecompressJob(
              compressedData: TriPathDispatcher.compressZstd(
                payloads[i],
                level: 3,
              ),
              expectedHash: hashes[i],
              returnOffHeap: true,
            ),
        ];
        final results = await Future.wait<List<ChunkDecompressResult>>([
          session.decompress(jobs.sublist(0, 3)),
          session.decompress(jobs.sublist(3, 6)),
        ]);
        final flat = <ChunkDecompressResult>[...results[0], ...results[1]];
        try {
          for (var i = 0; i < flat.length; i++) {
            expect(flat[i].success, isTrue, reason: flat[i].error);
            expect(flat[i].offHeapRef, isNotNull);
            expect(flat[i].hash, equals(hashes[i]));
            expect(flat[i].offHeapRef!.asTypedList(), equals(payloads[i]));
          }
        } finally {
          for (final r in flat) {
            r.offHeapRef?.free();
          }
        }
      } finally {
        await session.close();
      }
      expect(session.hasUncleanWorkerExit, isFalse);
    });

    test('corrupt chunk failure in one batch does not poison subsequent batches on the session', () async {
      final session = WorkerPool(concurrency: 2).createDecompressSession();
      try {
        final validRaw = _randomBytes(4096, 201);
        final badBatch = await session.decompress([
          ChunkDecompressJob(
            compressedData: Uint8List.fromList([1, 2, 3, 4, 5]),
            expectedHash: 'deadbeef' * 4,
            returnOffHeap: true,
          ),
        ]);
        expect(badBatch.single.success, isFalse);
        expect(badBatch.single.offHeapRef, isNull);

        final goodBatch = await session.decompress([
          ChunkDecompressJob(
            compressedData: TriPathDispatcher.compressZstd(validRaw, level: 3),
            expectedHash: xxh3_128(validRaw).toHex(),
            returnOffHeap: true,
          ),
        ]);
        try {
          expect(goodBatch.single.success, isTrue);
          expect(goodBatch.single.offHeapRef!.asTypedList(), equals(validRaw));
        } finally {
          goodBatch.single.offHeapRef?.free();
        }
      } finally {
        await session.close();
      }
    });
  });
}
