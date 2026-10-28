// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// End-to-end regression tests for FastCDC parameter plumbing across the CI
/// builder, the incremental updater, the `pachunk_pack` CLI, the
/// `ingest_flutter_sdk.dart` example, and the client `ZeroCasEngine`.
///
/// Ledger coverage: L92 (documented ~24 KiB mean, constants unchanged),
/// #3/L93 (CI builder and `BuildInfoBlock` plumbing), #4/L94 (incremental
/// updates), #6/L96 (manifest zstd level, canonical archive level), #7/L97
/// (client config identity, `.fast_cache.fb`, cross-config re-chunking),
/// #8 (dotted semver output names, `--cdc-*` flags), and #9a (`.wasm`
/// routing).
///
/// APIs that do not exist before the fix are reached through
/// `Function.apply` or `dynamic`, so this file compiles against the pre-fix
/// code and every regression fails at runtime with a precise assertion.
///
/// Several tests ingest or upgrade 50-129 MiB payloads, so the file allows
/// more than the default 30 s per test when the whole suite runs in parallel.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/ci/manifest_pipeline_core.dart';
import 'package:pachunk/ci/manifest_updater.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/binary_partition_util.dart';
import 'package:pachunk/common/fast_path_cache.dart';
import 'package:pachunk/common/index_worker_pool.dart';
import 'package:pachunk/common/ingest_worker_pool.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/common/tracing.dart';
import 'package:pachunk/common/worker_pool.dart';
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/cli/pack_cli_runner.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';
import 'package:pachunk/zucchini_process.dart';

import '../example/ingest_flutter_sdk.dart';

/// The `c8k` sweep profile from the FastCDC test plan (NC-2 masks around a
/// 8 KiB target with a calibrated 6,737-byte normalization point).
const FastCdcConfig _c8k = FastCdcConfig(
  minSize: 2048,
  avgSize: 6737,
  maxSize: 32768,
  maskS: 0x7FFF,
  maskL: 0x07FF,
);

/// Canonical `info_block` strings for [_c8k], written out by hand so this
/// file compiles before `FastCdcConfig.toInfoBlockEntries()` exists.
const Map<String, String> _c8kInfoBlock = {
  'fastcdc.version': 'fastcdc64-gear-v1',
  'fastcdc.gear_seed': '0x853c49e6748fea9b',
  'fastcdc.min_size': '2048',
  'fastcdc.avg_size': '6737',
  'fastcdc.max_size': '32768',
  'fastcdc.mask_s': '0x7fff',
  'fastcdc.mask_l': '0x07ff',
  'fastcdc.shift': '16',
  'fastcdc.pdb_page_size': '4096',
};

/// The eight FastCDC parameters that must round-trip through `info_block`.
const List<String> _fastCdcKeys = [
  'fastcdc.gear_seed',
  'fastcdc.min_size',
  'fastcdc.avg_size',
  'fastcdc.max_size',
  'fastcdc.mask_s',
  'fastcdc.mask_l',
  'fastcdc.shift',
  'fastcdc.pdb_page_size',
];

const int _kMiB = 1024 * 1024;

final Expando<Map<FastCdcConfig, List<ManifestChunk>>> _chunkMemo = Expando();

/// A 129 MiB donor, just over the 128 MiB cap of the legacy no-source
/// fallback, shared (and its chunk lists memoized) by every test that needs
/// one.
final Uint8List _big129 = _randomBytes(129 * _kMiB, 52);

Directory _tempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    if (dir.existsSync()) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });
  return dir;
}

/// Deterministic xorshift64 bytes.
Uint8List _randomBytes(int length, int seed) {
  final out = Uint8List(length);
  var x = seed * 0x9E3779B97F4A7C15 + 0x632BE59BD9B4E019;
  final wordCount = length ~/ 8;
  final words = out.buffer.asUint64List(0, wordCount);
  for (var i = 0; i < wordCount; i++) {
    x ^= x << 13;
    x ^= x >>> 7;
    x ^= x << 17;
    words[i] = x;
  }
  for (var i = wordCount * 8; i < length; i++) {
    x ^= x << 13;
    x ^= x >>> 7;
    x ^= x << 17;
    out[i] = x & 0xFF;
  }
  return out;
}

/// Deterministic, highly compressible pseudo-prose.
Uint8List _textBytes(int length, int seed) {
  const words = [
    'flutter', 'engine', 'chunk', 'boundary', 'release', 'manifest', //
    'packfile', 'delta', 'archive', 'member', 'gear', 'rolling', 'hash',
    'normalized', 'skeleton', 'refs', 'upgrade', 'client', 'server', 'zstd',
  ];
  final sb = StringBuffer();
  var x = seed + 1;
  var line = 0;
  while (sb.length < length) {
    x = (x * 1103515245 + 12345) & 0x7FFFFFFF;
    sb.write(words[x % words.length]);
    sb.write((x >> 8) % 7 == 0 ? '.\n${line++} ' : ' ');
  }
  return Uint8List.fromList(utf8.encode(sb.toString().substring(0, length)));
}

Uint8List _wasmBytes(int length, int seed) {
  final bytes = _randomBytes(length, seed);
  bytes.setRange(0, 8, const [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]);
  return bytes;
}

Uint8List _insert(Uint8List base, int at, Uint8List extra) =>
    Uint8List.fromList([...base.sublist(0, at), ...extra, ...base.sublist(at)]);

Uint8List _concat(Uint8List a, Uint8List b) => Uint8List.fromList([...a, ...b]);

Uint8List _pe(int variant) => SampleReleaseGenerator.createSyntheticPe32Plus(
  variant: variant,
  codeSize: _kMiB,
  callStride: 16,
);

Uint8List _zip(Map<String, Uint8List> members, {int level = 9}) =>
    ArchiveUtil.createDeterministicZip([
      for (final e in members.entries) ArchiveEntry(name: e.key, data: e.value),
    ], level: level);

({int finalSize, String finalHash}) _zipSummary(
  Map<String, Uint8List> members,
  int level,
) => ArchiveUtil.computeDeterministicZipSummary([
  for (final e in members.entries) ArchiveEntry(name: e.key, data: e.value),
], level: level);

String _sha256(Uint8List bytes) => 'sha256:${crypto.sha256.convert(bytes)}';

String _clean(String hash) => cleanHashPrefix(hash).toLowerCase();

List<(int, int)> _boundaries(Uint8List bytes, FastCdcConfig c) =>
    FastCDC.computeBoundaries(
      bytes,
      minSize: c.minSize,
      avgSize: c.avgSize,
      maxSize: c.maxSize,
      maskS: c.maskS,
      maskL: c.maskL,
      gearSeed: c.gearSeed,
      shift: c.shift,
    );

List<int> _cdcSizes(Uint8List bytes, FastCdcConfig c) => [
  for (final (start, stop) in _boundaries(bytes, c)) stop - start + 1,
];

List<ManifestChunk> _chunksFor(Uint8List bytes, FastCdcConfig c) {
  final perBytes = _chunkMemo[bytes] ??= <FastCdcConfig, List<ManifestChunk>>{};
  return perBytes[c] ??= [
    for (final (start, stop) in _boundaries(bytes, c))
      ManifestChunk(
        hash: xxh3_128(Uint8List.sublistView(bytes, start, stop + 1))
            .toString(),
        size: stop - start + 1,
      ),
  ];
}

Set<String> _hashSet(Iterable<Uint8List> contents, FastCdcConfig c) => {
  for (final b in contents)
    for (final chunk in _chunksFor(b, c)) _clean(chunk.hash),
};

/// Raw chunk payloads of [contents] under [c], minus every hash in [exclude].
Map<String, Uint8List> _chunkPayloads(
  Iterable<Uint8List> contents,
  FastCdcConfig c, {
  Set<String> exclude = const {},
}) {
  final out = <String, Uint8List>{};
  for (final b in contents) {
    for (final (start, stop) in _boundaries(b, c)) {
      final slice = Uint8List.fromList(b.sublist(start, stop + 1));
      final hash = _clean(xxh3_128(slice).toString());
      if (!exclude.contains(hash)) out[hash] = slice;
    }
  }
  return out;
}

/// Every chunk / pointer-table / blob hash a client may need for [m].
Set<String> _manifestHashes(ReleaseManifest m) {
  final out = <String>{};
  void add(String? h) {
    if (h != null && h.isNotEmpty) out.add(_clean(h));
  }

  for (final a in m.artifacts) {
    for (final c in a.chunks ?? const <ManifestChunk>[]) {
      add(c.hash);
    }
    final norm = a.normalization;
    if (norm != null) {
      final refsChunks = norm.refsChunks;
      if (refsChunks != null && refsChunks.isNotEmpty) {
        for (final c in refsChunks) {
          add(c.hash);
        }
      } else {
        add(norm.refsHash);
      }
    }
    add(a.blob?.blobHash);
  }
  return out;
}

Map<String, Uint8List> _preloadFromCas(CasPool cas, Set<String> hashes) => {
  for (final h in hashes)
    h: cas.getByHash(h) ?? (throw StateError('chunk $h missing from CI CAS')),
};

void _writeTree(Directory root, Map<String, Uint8List> files) {
  for (final e in files.entries) {
    final f = File(p.joinAll([root.path, ...e.key.split('/')]));
    f.parent.createSync(recursive: true);
    f.writeAsBytesSync(e.value);
  }
}

void _expectTreeMatches(Directory root, Map<String, Uint8List> expected) {
  for (final e in expected.entries) {
    final f = File(p.joinAll([root.path, ...e.key.split('/')]));
    expect(f.existsSync(), isTrue, reason: 'missing ${e.key}');
    expect(
      _sha256(f.readAsBytesSync()),
      _sha256(e.value),
      reason: 'content mismatch for ${e.key}',
    );
  }
}

/// Every regular top-level file of [m] exists under [root] with the manifest's
/// SHA-256 (archives are compared against their canonical re-rolled bytes).
void _expectTreeMatchesManifest(Directory root, ReleaseManifest m) {
  for (final a in m.artifacts) {
    if (isArchivePath(a.path) ||
        a.routingType == 'dir' ||
        a.routingType == 'symlink') {
      continue;
    }
    final f = File(p.joinAll([root.path, ...a.path.split('/')]));
    expect(f.existsSync(), isTrue, reason: 'missing ${a.path}');
    expect(
      _sha256(f.readAsBytesSync()),
      a.finalHash,
      reason: 'content mismatch for ${a.path}',
    );
  }
}

void _expectFastCdcInfo(
  Map<String, String> info,
  Map<String, String> expected,
  String label,
) {
  for (final k in _fastCdcKeys) {
    expect(info[k], expected[k], reason: '$label: $k');
  }
}

ManifestArtifact _artifact(ReleaseManifest m, String path) =>
    m.artifacts.firstWhere((a) => a.path == path);

List<int> _sizes(List<ManifestChunk>? chunks) => [
  for (final c in chunks ?? const <ManifestChunk>[]) c.size,
];

/// A hand-built release whose `cdc` files and archive members are chunked with
/// [cfg] and whose info block carries [cdcInfo] on top of the canonical
/// defaults (archives are canonical level-9 ZIPs).
ReleaseManifest _handManifest(
  String version,
  FastCdcConfig cfg,
  Map<String, String> cdcInfo, {
  Map<String, Uint8List> files = const {},
  Map<String, Map<String, Uint8List>> archives = const {},
}) {
  final artifacts = <ManifestArtifact>[];
  var total = 0;
  for (final e in files.entries) {
    artifacts.add(
      ManifestArtifact(
        path: e.key,
        routingType: 'cdc',
        finalSize: e.value.length,
        finalHash: _sha256(e.value),
        chunks: _chunksFor(e.value, cfg),
      ),
    );
    total += e.value.length;
  }
  for (final archive in archives.entries) {
    final zip = _zip(archive.value);
    artifacts.add(
      ManifestArtifact(
        path: archive.key,
        routingType: 'archive',
        finalSize: zip.length,
        finalHash: _sha256(zip),
      ),
    );
    total += zip.length;
    for (final member in archive.value.entries) {
      artifacts.add(
        ManifestArtifact(
          path: encodeArchivePath(archive.key, member.key),
          routingType: 'cdc',
          finalSize: member.value.length,
          finalHash: _sha256(member.value),
          chunks: _chunksFor(member.value, cfg),
        ),
      );
    }
  }
  artifacts.sort((a, b) => a.path.compareTo(b.path));
  return ReleaseManifest(
    releaseId: version,
    totalUncompressedSize: total,
    artifacts: artifacts,
    infoBlock: {...BuildInfoBlock.createDefault(), ...cdcInfo},
  );
}

Future<InPlaceUpgradeResult> _upgrade(
  Directory dir,
  ReleaseManifest target, {
  ReleaseManifest? source,
  Map<String, Uint8List>? preloaded,
  File? pack,
  TraceRecorder? tracer,
}) => ZeroCasEngine(tracer: tracer).upgrade(
  targetDir: dir,
  targetManifest: target,
  sourceManifest: source,
  profile: ProjectProfile.pachunk,
  preloadedChunks: preloaded,
  localPackFile: pack,
);

/// Constructs a [CiManifestBuilder], passing `fastCdcConfig` only when given
/// (the named parameter does not exist before the L93 fix).
CiManifestBuilder _builder(
  CasPool casPool, {
  FastCdcConfig? fastCdcConfig,
  CompressionLevel compression = CompressionLevel.fast,
  TraceRecorder? tracer,
}) => Function.apply(CiManifestBuilder.new, const [], <Symbol, Object?>{
  #casPool: casPool,
  #profile: ProjectProfile.pachunk,
  #compression: compression,
  #tracer: ?tracer,
  #fastCdcConfig: ?fastCdcConfig,
}) as CiManifestBuilder;

typedef _Built = ({ReleaseManifest manifest, File manifestFile, File packFile});

Future<_Built> _build(
  CiManifestBuilder builder,
  Directory sdk,
  String version,
  Directory out,
) async {
  out.createSync(recursive: true);
  final packPath = p.join(out.path, '$version.pack');
  final res = await builder.buildManifest(
    sourceDir: sdk,
    version: version,
    outputDbPath: p.join(out.path, 'manifest_$version.fb.zst'),
    outputPackPath: packPath,
  );
  return (
    manifest: res.manifest,
    manifestFile: File(res.manifestPath),
    packFile: File(packPath),
  );
}

/// Rewrites the manifest info block so it declares [cdcInfo], simulating a
/// release produced by a correctly-plumbed FastCDC build.
void _restampManifest(File manifestFile, Map<String, String> cdcInfo) {
  final m = ManifestConverter.load(manifestFile.path);
  ManifestPipelineCore.writeManifestAtomically(
    manifest: ReleaseManifest(
      manifestVersion: m.manifestVersion,
      releaseId: m.releaseId,
      totalUncompressedSize: m.totalUncompressedSize,
      artifacts: m.artifacts,
      dictHash: m.dictHash,
      dictSize: m.dictSize,
      packUrl: m.packUrl,
      dictOffset: m.dictOffset,
      dictLength: m.dictLength,
      engineRevision: m.engineRevision,
      upstreamArtifacts: m.upstreamArtifacts,
      sourcePackages: m.sourcePackages,
      infoBlock: {...m.infoBlock, ...cdcInfo},
    ),
    requestedPath: manifestFile.path,
    zstdLevel: 3,
  );
}

ReleaseManifest _syntheticManifest(int artifactCount) {
  final hashBytes = _randomBytes(artifactCount * 3 * 16, 77);
  var h = 0;
  String nextHash() {
    final digest = Uint8List.sublistView(hashBytes, h * 16, (h + 1) * 16);
    h++;
    return 'xxh128:${bytesToHex(digest)}';
  }

  return ReleaseManifest(
    releaseId: '9.9.9',
    totalUncompressedSize: artifactCount * 3 * 8192,
    infoBlock: BuildInfoBlock.createDefault(),
    artifacts: [
      for (var i = 0; i < artifactCount; i++)
        ManifestArtifact(
          path: 'packages/pkg_${i ~/ 10}/lib/src/file_$i.dart',
          routingType: 'cdc',
          finalSize: 3 * 8192,
          finalHash: 'sha256:${'${i.toRadixString(16)}0'.padLeft(64, 'a')}',
          chunks: [
            for (var c = 0; c < 3; c++)
              ManifestChunk(
                hash: nextHash(),
                size: 8192,
                packOffset: (i * 3 + c) * 4096,
                packLength: 4096,
              ),
          ],
        ),
    ],
  );
}

/// The `///` doc block immediately preceding the first line containing [decl].
String _docCommentFor(List<String> lines, String decl) {
  final idx = lines.indexWhere((l) => l.contains(decl));
  expect(idx, greaterThanOrEqualTo(0), reason: 'declaration $decl not found');
  final doc = <String>[];
  for (var i = idx - 1; i >= 0 && lines[i].trimLeft().startsWith('///'); i--) {
    doc.insert(0, lines[i].trimLeft().substring(3).trim());
  }
  return doc.join(' ');
}

void main() {
  group('L92: FastCDC production defaults', () {
    test('default constants are unchanged and documented as an intentional ~24 KiB empirical mean', () async {
      expect(FastCDC.defaultMinSize, 4096);
      expect(FastCDC.defaultAvgSize, 32768);
      expect(FastCDC.defaultMaxSize, 262144);
      expect(FastCDC.defaultMaskS, 0x7FFF);
      expect(FastCDC.defaultMaskL, 0x0FFF);
      expect(FastCDC.defaultShift, 16);
      expect(FastCDC.defaultGearSeed, 0x853c49e6748fea9b);
      expect(FastCDC.kGearSeedHex, '0x853c49e6748fea9b');

      // The 15-bit small-phase mask makes the empirical mean ~24 KiB, not the
      // 32 KiB normalization point. That is the intended production baseline.
      final data = _randomBytes(8 * _kMiB, 401);
      final mean = data.length / FastCDC.computeBoundaries(data).length;
      expect(mean, inInclusiveRange(22 * 1024, 27 * 1024));

      final uri = await Isolate.resolvePackageUri(
        Uri.parse('package:pachunk/fastcdc.dart'),
      );
      final lines = File.fromUri(uri!).readAsLinesSync();
      final avgDoc = _docCommentFor(lines, 'static const int defaultAvgSize');
      expect(avgDoc, contains('24 KiB'), reason: 'defaultAvgSize dartdoc');
      expect(avgDoc, contains('0x7fff'), reason: 'defaultAvgSize dartdoc');
      expect(avgDoc.toLowerCase(), contains('intentional'));
      final maskDoc = _docCommentFor(lines, 'static const int defaultMaskS');
      expect(maskDoc, contains('24 KiB'), reason: 'defaultMaskS dartdoc');
    });
  });

  group('#3 / L93: FastCdcConfig value semantics and BuildInfoBlock', () {
    test('FastCdcConfig instances parsed from identical info blocks are == with equal hashCode and a descriptive toString', () {
      final infoBlock = {...BuildInfoBlock.createDefault(), ..._c8kInfoBlock};
      final a = FastCdcConfig.fromInfoBlock(infoBlock);
      final b = FastCdcConfig.fromInfoBlock(Map.of(infoBlock));
      expect(identical(a, b), isFalse);
      expect(a == b, isTrue, reason: 'FastCdcConfig needs value equality');
      expect(a.hashCode, b.hashCode);
      expect(a, equals(_c8k));
      expect(<FastCdcConfig>{a, b, _c8k}, hasLength(1));
      expect(FastCdcConfig.fromJson(a.toJson()), equals(a));
      expect(
        FastCdcConfig.fromInfoBlock(BuildInfoBlock.createDefault()),
        equals(const FastCdcConfig()),
      );
      expect(a == const FastCdcConfig(), isFalse);

      const variants = [
        FastCdcConfig(minSize: 1024),
        FastCdcConfig(avgSize: 16384),
        FastCdcConfig(maxSize: 131072),
        FastCdcConfig(maskS: 0x3FFF),
        FastCdcConfig(maskL: 0x07FF),
        FastCdcConfig(gearSeed: 0x0123456789abcdef),
        FastCdcConfig(shift: 20),
        FastCdcConfig(pdbPageSize: 8192),
      ];
      for (final v in variants) {
        expect(v == const FastCdcConfig(), isFalse, reason: '$v');
      }

      expect(
        a.toString(),
        allOf(
          contains('2048'),
          contains('6737'),
          contains('32768'),
          contains('0x7fff'),
          contains('0x07ff'),
          contains('16'),
        ),
      );
    });

    test('FastCdcConfig.toInfoBlockEntries() emits all 8 keys with canonical lowercase hex and round-trips', () {
      final defaults = BuildInfoBlock.createDefault();
      final entries =
          (const FastCdcConfig() as dynamic).toInfoBlockEntries()
              as Map<String, String>;
      for (final k in _fastCdcKeys) {
        expect(entries[k], defaults[k], reason: k);
      }
      expect(entries['fastcdc.mask_s'], '0x7fff');
      expect(entries['fastcdc.mask_l'], '0x0fff');
      expect(entries['fastcdc.gear_seed'], '0x853c49e6748fea9b');

      final c8kEntries =
          (_c8k as dynamic).toInfoBlockEntries() as Map<String, String>;
      _expectFastCdcInfo(c8kEntries, _c8kInfoBlock, 'c8k');
      expect(FastCdcConfig.fromInfoBlock(c8kEntries), equals(_c8k));
    });

    test('BuildInfoBlock.createDefault(fastCdcConfig:) serializes every FastCDC field from the config', () {
      const exotic = FastCdcConfig(
        minSize: 1024,
        avgSize: 3369,
        maxSize: 16384,
        maskS: 0x3FFF,
        maskL: 0x03FF,
        gearSeed: 0x0123456789abcdef,
        shift: 20,
        pdbPageSize: 8192,
      );
      final info = Function.apply(BuildInfoBlock.createDefault, const [], {
        #fastCdcConfig: exotic,
      }) as Map<String, String>;
      _expectFastCdcInfo(info, {
        'fastcdc.gear_seed': '0x0123456789abcdef',
        'fastcdc.min_size': '1024',
        'fastcdc.avg_size': '3369',
        'fastcdc.max_size': '16384',
        'fastcdc.mask_s': '0x3fff',
        'fastcdc.mask_l': '0x03ff',
        'fastcdc.shift': '20',
        'fastcdc.pdb_page_size': '8192',
      }, 'exotic');
      expect(FastCdcConfig.fromInfoBlock(info), equals(exotic));

      final c8kInfo = Function.apply(BuildInfoBlock.createDefault, const [], {
        #fastCdcConfig: _c8k,
      }) as Map<String, String>;
      _expectFastCdcInfo(c8kInfo, _c8kInfoBlock, 'c8k');
    });

    test('BuildInfoBlock.createDefault() stays byte-identical for the production defaults', () {
      final info = BuildInfoBlock.createDefault();
      expect(info['fastcdc.version'], 'fastcdc64-gear-v1');
      expect(info['fastcdc.gear_seed'], '0x853c49e6748fea9b');
      expect(info['fastcdc.min_size'], '4096');
      expect(info['fastcdc.avg_size'], '32768');
      expect(info['fastcdc.max_size'], '262144');
      expect(info['fastcdc.mask_s'], '0x7fff');
      expect(info['fastcdc.mask_l'], '0x0fff');
      expect(info['fastcdc.shift'], '16');
      expect(info['fastcdc.pdb_page_size'], '4096');
    });

    test('custom sizes never leave stale hard-coded T0 masks; explicit masks are kept verbatim', () {
      final sizesOnly = BuildInfoBlock.createDefault(
        fastCdcMinSize: FastCDC.fastCdc4kMinSize,
        fastCdcAvgSize: FastCDC.fastCdc4kAvgSize,
        fastCdcMaxSize: FastCDC.fastCdc4kMaxSize,
      );
      final cfg4k = FastCdcConfig.fromInfoBlock(sizesOnly);
      expect(cfg4k.maskS, FastCDC.fastCdc4kMaskS, reason: 'derived mask_s');
      expect(cfg4k.maskL, FastCDC.fastCdc4kMaskL, reason: 'derived mask_l');

      final cfg64k = FastCdcConfig.fromInfoBlock(
        BuildInfoBlock.createDefault(
          fastCdcMinSize: FastCDC.fastCdc64kMinSize,
          fastCdcAvgSize: FastCDC.fastCdc64kAvgSize,
          fastCdcMaxSize: FastCDC.fastCdc64kMaxSize,
        ),
      );
      expect(cfg64k.maskS, FastCDC.fastCdc64kMaskS);
      expect(cfg64k.maskL, FastCDC.fastCdc64kMaskL);

      final missingMasks = FastCdcConfig.fromInfoBlock(const {
        'fastcdc.min_size': '1024',
        'fastcdc.avg_size': '4096',
        'fastcdc.max_size': '16384',
      });
      expect(missingMasks.maskS, FastCDC.fastCdc4kMaskS);
      expect(missingMasks.maskL, FastCDC.fastCdc4kMaskL);

      final explicit = FastCdcConfig.fromInfoBlock(_c8kInfoBlock);
      expect(explicit.maskS, 0x7FFF);
      expect(explicit.maskL, 0x07FF);

      // Explicit 0x7ff8 / 0x3ff8 masks round-trip on stamped v1 info blocks,
      // while unstamped legacy blocks map 0x7ff8 / 0x3ff8 to canonical 0x7fff / 0x0fff.
      const custom7ff8 = FastCdcConfig(maskS: 0x7ff8, maskL: 0x3ff8);
      expect(
        FastCdcConfig.fromInfoBlock(custom7ff8.toInfoBlockEntries()),
        equals(custom7ff8),
      );
      final legacyUnstamped = FastCdcConfig.fromInfoBlock(const {
        'fastcdc.mask_s': '0x7ff8',
        'fastcdc.mask_l': '0x3ff8',
      });
      expect(legacyUnstamped.maskS, FastCDC.defaultMaskS);
      expect(legacyUnstamped.maskL, FastCDC.defaultMaskL);

      // Out-of-bounds or zero masks in fromInfoBlock / fromJson are sanitized
      // so validationError is always null, and fromJson derives masks from avgSize.
      expect(
        FastCdcConfig.fromInfoBlock(const {
          'fastcdc.mask_s': '0',
          'fastcdc.mask_l': '-5',
        }).validationError,
        isNull,
      );
      final json4k = FastCdcConfig.fromJson(const {
        'minSize': FastCDC.fastCdc4kMinSize,
        'avgSize': FastCDC.fastCdc4kAvgSize,
        'maxSize': FastCDC.fastCdc4kMaxSize,
      });
      expect(json4k.maskS, FastCDC.fastCdc4kMaskS);
      expect(json4k.maskL, FastCDC.fastCdc4kMaskL);
      expect(json4k.validationError, isNull);

      expect(
        () => FastCDC.computeBoundaries(Uint8List(8192), maskS: 0),
        throwsArgumentError,
      );
      expect(
        () => FastCDC.computeBoundaries(Uint8List(8192), maskL: 0),
        throwsArgumentError,
      );
    });
  });

  group('#9: WebAssembly Zucchini routing and corrupt-payload fallback', () {
    test('hasBinaryExecutableMagic includes Wasm so .wasm routes to normalizedCdc alongside ELF', () {
      final wasm = _wasmBytes(64, 1);
      expect(isWasmMagic(wasm), isTrue);
      expect(hasBinaryExecutableMagic(wasm), isTrue);
      expect(TriPathDispatcher.hasExecutableMagic(wasm), isTrue);
      expect(
        TriPathDispatcher.classifyRoutingTypeEnum(
          'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
          headerBytes: wasm,
        ),
        RoutingType.normalizedCdc,
      );
      expect(
        const ConventionArtifactClassifier().classifyRoutingType(
          'web/skwasm.wasm',
          headerBytes: wasm,
        ),
        RoutingType.normalizedCdc,
      );

      final elf = Uint8List(64)
        ..setRange(0, 7, const [0x7F, 0x45, 0x4C, 0x46, 2, 1, 1]);
      ByteData.sublistView(elf).setUint16(16, 2, Endian.little);
      expect(hasBinaryExecutableMagic(elf), isTrue);
      expect(
        const ConventionArtifactClassifier().classifyRoutingType(
          'linux-x64/bin/tool',
          headerBytes: elf,
        ),
        RoutingType.normalizedCdc,
      );
    });

    test('CI ingest attempts Zucchini split on .wasm and gracefully falls back to raw CDC when corrupt', () async {
      final dir = _tempDir('cdc_wasm_ci_');
      final sdk = Directory(p.join(dir.path, 'sdk'));
      final wasm = _wasmBytes(96 * 1024, 2);
      _writeTree(sdk, {'web/app.wasm': wasm, 'lib/engine.dll': _pe(8)});
      final tracer = TraceRecorder();
      final built = await _build(
        _builder(CasPool(Directory(p.join(dir.path, 'cas'))), tracer: tracer),
        sdk,
        '1.0.0',
        Directory(p.join(dir.path, 'out')),
      );

      final splitPaths = [
        for (final e in tracer.events)
          if (e.name == 'zucchini_split') e.args?['path'] as String?,
      ];
      expect(splitPaths, contains('lib/engine.dll'), reason: 'trace sanity');
      expect(
        splitPaths,
        contains('web/app.wasm'),
        reason: '.wasm must attempt CA-WasmZucchini normalization',
      );
      final art = _artifact(built.manifest, 'web/app.wasm');
      expect(art.routingType, 'cdc');
      expect(_sizes(art.chunks), _cdcSizes(wasm, const FastCdcConfig()));
    });

    test('client fallback indexing re-chunks local .wasm donors instead of dropping them after a failed Zucchini split', () async {
      final dir = _tempDir('cdc_wasm_client_');
      final install = Directory(p.join(dir.path, 'install'))..createSync();
      final wasm = _wasmBytes(200 * 1024, 3);
      _writeTree(install, {'web/app_v1.wasm': wasm});
      final target = _handManifest(
        '2.0.0',
        const FastCdcConfig(),
        const {},
        files: {'web/app_v2.wasm': wasm},
      );

      final result = await _upgrade(install, target);
      expect(
        result.isSuccess,
        isTrue,
        reason: 'local .wasm bytes must be reusable: ${result.errors}',
      );
      expect(result.downloadedChunks, 0);
      _expectTreeMatches(install, {'web/app_v2.wasm': wasm});
    });
  });

  group('#6 / L96: manifest and archive compression levels', () {
    test(
      'writeManifestAtomically compresses .fb.zst at max(zstdLevel, 19)',
      () {
        final dir = _tempDir('cdc_l19_');
        final manifest = _syntheticManifest(400);
        for (final (requested, effective) in const [
          (9, 19),
          (15, 19),
          (22, 22),
        ]) {
          final written = ManifestPipelineCore.writeManifestAtomically(
            manifest: manifest,
            requestedPath: p.join(
              dir.path,
              'L$requested',
              'manifest_9.9.9.fb.zst',
            ),
            zstdLevel: requested,
            sharded: false,
          );
          final fb = File(written.fbPath).readAsBytesSync();
          final zst = File(written.fbZstPath).readAsBytesSync();
          final expected = TriPathDispatcher.compressZstd(fb, level: effective);
          if (requested != effective) {
            expect(
              _sha256(TriPathDispatcher.compressZstd(fb, level: requested)),
              isNot(_sha256(expected)),
              reason: 'precondition: L$requested and L$effective differ',
            );
          }
          expect(
            _sha256(zst),
            _sha256(expected),
            reason: 'zstdLevel $requested must be raised to L$effective',
          );
          expect(
            written.manifestSha256Hex,
            crypto.sha256.convert(zst).toString(),
          );
          expect(
            ManifestFlatBuffer.deserialize(
              TriPathDispatcher.decompressZstd(zst),
            ).artifacts,
            hasLength(manifest.artifacts.length),
          );
        }
      },
    );

    test('every compression profile canonicalizes .jar members at L9 and records zip.compression_level=9 in the manifest and .pack header', () async {
      final dir = _tempDir('cdc_zip_level_');
      final sdk = Directory(p.join(dir.path, 'sdk'));
      final members = {
        'docs/readme.txt': _textBytes(96 * 1024, 11),
        'res/blob.bin': _randomBytes(32 * 1024, 12),
      };
      _writeTree(sdk, {
        'lib/app.jar': _zip(members),
        'lib/data.bin': _randomBytes(64 * 1024, 13),
      });
      // Clients always re-roll archives at L9 (`zip.canonical_spec` v1), so
      // the build must canonicalize at L9 and say so in its info blocks.
      final canonical = _zipSummary(members, 9);
      for (final level in CompressionLevel.values) {
        final built = await _build(
          _builder(
            CasPool(Directory(p.join(dir.path, 'cas_${level.name}'))),
            compression: level,
          ),
          sdk,
          '1.0.0',
          Directory(p.join(dir.path, 'out_${level.name}')),
        );
        final jar = _artifact(built.manifest, 'lib/app.jar');
        expect(
          jar.finalHash,
          canonical.finalHash,
          reason: '${level.name}: archives are canonicalized at L9',
        );
        expect(jar.finalSize, canonical.finalSize, reason: level.name);
        final infoBlocks = {
          'manifest': built.manifest.infoBlock,
          '.pack header': PackfileReader.readHeaderFromFileSync(built.packFile)
              .infoBlock,
        };
        for (final MapEntry(key: where, value: info) in infoBlocks.entries) {
          expect(
            info[BuildInfoBlock.kZipCompressionLevel],
            '9',
            reason:
                '${level.name} $where must record the canonical archive '
                'level L9, not the profile libdeflate level '
                'L${level.libdeflateLevel}',
          );
          expect(
            info[BuildInfoBlock.kZipCanonicalSpec],
            'v1',
            reason: '${level.name} $where',
          );
        }

        final install = Directory(p.join(dir.path, 'install_${level.name}'))
          ..createSync();
        final result = await _upgrade(
          install,
          built.manifest,
          pack: built.packFile,
        );
        expect(
          result.isSuccess,
          isTrue,
          reason: '${level.name}: ${result.errors}',
        );
        expect(
          _sha256(
            File(p.join(install.path, 'lib', 'app.jar')).readAsBytesSync(),
          ),
          canonical.finalHash,
          reason: '${level.name}: the client re-rolls the archive bit-exactly',
        );
      }
    });

    test('ManifestUpdater.buildMergedInfoBlock records the canonical archive level L9 for every profile', () {
      final existing = BuildInfoBlock.createDefault();
      for (final level in CompressionLevel.values) {
        final merged = ManifestUpdater.buildMergedInfoBlock(
          existingManifest: ReleaseManifest(
            releaseId: '1.0.0',
            totalUncompressedSize: 0,
            artifacts: const [],
            infoBlock: existing,
          ),
          oldHeader: PackfileHeader(
            version: kPackfileVersion,
            entryCount: 0,
            compressedTocSize: 0,
            headerSize: 32,
            entries: const [],
            sourcePackages: const [],
            infoBlock: existing,
          ),
          effectiveCompression: level,
          zdict: Uint8List(0),
        );
        expect(
          merged[BuildInfoBlock.kZipCompressionLevel],
          '9',
          reason:
              '${level.name}: updated releases still re-roll archives at L9, '
              'not at the profile libdeflate level L${level.libdeflateLevel}',
        );
        expect(merged[BuildInfoBlock.kZipCanonicalSpec], 'v1');
        expect(merged[BuildInfoBlock.kZstdChunkLevel], '${level.zstdLevel}');
      }
    });

    test('upgrading across compression profiles (balanced -> fast) reconstructs archives bit-exactly', () async {
      final dir = _tempDir('cdc_zip_cross_level_');
      final readme = _textBytes(64 * 1024, 21);
      final blobV1 = _randomBytes(96 * 1024, 22);
      final blobV2 = _insert(blobV1, 40 * 1024, _randomBytes(700, 23));
      final sdkV1 = Directory(p.join(dir.path, 'sdk_v1'));
      final sdkV2 = Directory(p.join(dir.path, 'sdk_v2'));
      _writeTree(sdkV1, {
        'lib/app.jar': _zip({
          'docs/readme.txt': readme,
          'res/blob.bin': blobV1,
        }),
      });
      _writeTree(sdkV2, {
        'lib/app.jar': _zip({
          'docs/readme.txt': readme,
          'res/blob.bin': blobV2,
        }),
      });
      final cas = CasPool(Directory(p.join(dir.path, 'cas')));
      final v1 = await _build(
        _builder(cas, compression: CompressionLevel.balanced),
        sdkV1,
        '1.0.0',
        Directory(p.join(dir.path, 'out_v1')),
      );
      final v2 = await _build(
        _builder(cas, compression: CompressionLevel.fast),
        sdkV2,
        '2.0.0',
        Directory(p.join(dir.path, 'out_v2')),
      );

      final install = Directory(p.join(dir.path, 'install'))..createSync();
      final r1 = await _upgrade(install, v1.manifest, pack: v1.packFile);
      expect(r1.isSuccess, isTrue, reason: '${r1.errors}');
      final r2 = await _upgrade(
        install,
        v2.manifest,
        source: v1.manifest,
        pack: v2.packFile,
      );
      expect(r2.isSuccess, isTrue, reason: '${r2.errors}');

      final installedJar = File(p.join(install.path, 'lib', 'app.jar'))
          .readAsBytesSync();
      expect(
        _sha256(installedJar),
        _artifact(v2.manifest, 'lib/app.jar').finalHash,
      );
      final entries = ArchiveUtil.unrollArchive(installedJar);
      try {
        final byName = {for (final e in entries) e.name: e.data};
        expect(_sha256(byName['docs/readme.txt']!), _sha256(readme));
        expect(_sha256(byName['res/blob.bin']!), _sha256(blobV2));
      } finally {
        for (final e in entries) {
          e.free();
        }
      }
    });
  });

  group('#3 / L93: CI builder threads FastCdcConfig end-to-end', () {
    test('CiManifestBuilder(fastCdcConfig: C8K) records all 8 fastcdc.* keys in the manifest and .pack header and chunks every route with C8K', () async {
      final dir = _tempDir('cdc_ci_c8k_');
      final sdk = Directory(p.join(dir.path, 'sdk'));
      final data = _randomBytes(320 * 1024, 31);
      final blob = _randomBytes(192 * 1024, 32);
      final tarball = _randomBytes(150 * 1024, 33);
      final wasm = _wasmBytes(96 * 1024, 34);
      final pe = _pe(8);
      _writeTree(sdk, {
        'lib/data.bin': data,
        'lib/app.jar': _zip({
          'a/blob.bin': blob,
          'docs/readme.txt': _textBytes(48 * 1024, 35),
        }),
        'lib/engine.dll': pe,
        'tools/bundle.tar.gz': tarball,
        'web/app.wasm': wasm,
      });

      final built = await _build(
        _builder(
          CasPool(Directory(p.join(dir.path, 'cas'))),
          fastCdcConfig: _c8k,
        ),
        sdk,
        '1.0.0',
        Directory(p.join(dir.path, 'out')),
      );

      _expectFastCdcInfo(built.manifest.infoBlock, _c8kInfoBlock, 'manifest');
      final reloaded = ManifestConverter.load(built.manifestFile.path);
      _expectFastCdcInfo(reloaded.infoBlock, _c8kInfoBlock, 'reloaded');
      final header = PackfileReader.readHeaderFromFileSync(built.packFile);
      _expectFastCdcInfo(header.infoBlock, _c8kInfoBlock, '.pack header');
      expect(FastCdcConfig.fromInfoBlock(reloaded.infoBlock), equals(_c8k));

      expect(
        _sizes(_artifact(built.manifest, 'lib/data.bin').chunks),
        _cdcSizes(data, _c8k),
      );
      expect(
        _sizes(_artifact(built.manifest, 'tools/bundle.tar.gz').chunks),
        _cdcSizes(tarball, _c8k),
      );
      expect(
        _sizes(
          _artifact(
            built.manifest,
            encodeArchivePath('lib/app.jar', 'a/blob.bin'),
          ).chunks,
        ),
        _cdcSizes(blob, _c8k),
      );
      final wasmArt = _artifact(built.manifest, 'web/app.wasm');
      expect(wasmArt.routingType, 'cdc');
      expect(_sizes(wasmArt.chunks), _cdcSizes(wasm, _c8k));

      final split = ZucchiniRunner.splitBytes(pe);
      expect(split.success, isTrue);
      expect(split.refsBytes!.length, greaterThan(kRefsCdcThresholdBytes));
      final dll = _artifact(built.manifest, 'lib/engine.dll');
      expect(dll.routingType, 'normalized_cdc');
      expect(_sizes(dll.chunks), _cdcSizes(split.skeletonBytes!, _c8k));
      expect(
        _sizes(dll.normalization!.refsChunks),
        _cdcSizes(split.refsBytes!, _c8k),
      );
    });
  });

  group(
    '#4 / L94: incremental updates preserve the release FastCDC config',
    () {
      test('buildMergedInfoBlock keeps the existing fastcdc.* keys instead of overwriting them with defaults', () {
        final c8kInfo = {...BuildInfoBlock.createDefault(), ..._c8kInfoBlock};
        final merged = ManifestUpdater.buildMergedInfoBlock(
          existingManifest: ReleaseManifest(
            releaseId: '1.0.0',
            totalUncompressedSize: 0,
            artifacts: const [],
            infoBlock: c8kInfo,
          ),
          oldHeader: PackfileHeader(
            version: kPackfileVersion,
            entryCount: 0,
            compressedTocSize: 0,
            headerSize: 32,
            entries: const [],
            sourcePackages: const [],
            infoBlock: c8kInfo,
          ),
          effectiveCompression: CompressionLevel.balanced,
          zdict: Uint8List(0),
        );
        _expectFastCdcInfo(merged, _c8kInfoBlock, 'merged');
        expect(merged[BuildInfoBlock.kZstdChunkLevel], '15');
      });

      test('ManifestUpdater chunks added files with the existing release config and stamps it on the manifest and .pack header', () async {
        final dir = _tempDir('cdc_update_c8k_');
        final sdk = Directory(p.join(dir.path, 'sdk'));
        _writeTree(sdk, {'lib/base.bin': _randomBytes(128 * 1024, 41)});
        final cas = CasPool(Directory(p.join(dir.path, 'cas')));
        final v1 = await _build(
          _builder(cas),
          sdk,
          '1.0.0',
          Directory(p.join(dir.path, 'out')),
        );
        _restampManifest(v1.manifestFile, _c8kInfoBlock);

        final extra = Directory(p.join(dir.path, 'extra'));
        final payload = _randomBytes(256 * 1024, 42);
        _writeTree(extra, {'payload.bin': payload});
        final result =
            await ManifestUpdater(
              casPool: cas,
              profile: ProjectProfile.pachunk,
            ).update(
              manifestFile: v1.manifestFile,
              packFile: v1.packFile,
              addDirectories: [DirectoryAddition(extra, targetPrefix: 'extra')],
              version: '1.0.1',
            );

        expect(
          _sizes(_artifact(result.manifest, 'extra/payload.bin').chunks),
          _cdcSizes(payload, _c8k),
          reason: 'added files must be chunked with the release C8K config',
        );
        _expectFastCdcInfo(
          result.manifest.infoBlock,
          _c8kInfoBlock,
          'manifest',
        );
        _expectFastCdcInfo(
          ManifestConverter.load(result.manifestPath).infoBlock,
          _c8kInfoBlock,
          'reloaded manifest',
        );
        _expectFastCdcInfo(
          PackfileReader.readHeaderFromFileSync(File(result.packPath))
              .infoBlock,
          _c8kInfoBlock,
          'updated .pack header',
        );
      });
    },
  );

  group('#7 / L97: ZeroCasEngine honors FastCDC config identity', () {
    test('cross-config T0 -> C8K upgrade re-chunks local files (incl. >= 128 MiB) and .jar members with the target config', () async {
      final dir = _tempDir('cdc_cross_cfg_');
      final install = Directory(p.join(dir.path, 'install'))..createSync();
      final data = _randomBytes(300 * 1024, 51);
      final big = _big129;
      final blobV1 = _randomBytes(160 * 1024, 53);
      final blobV2 = _insert(blobV1, 70 * 1024, _randomBytes(500, 54));
      final readme = _textBytes(40 * 1024, 55);
      final v1Archive = {'a/blob.bin': blobV1, 'docs/readme.txt': readme};
      final v2Archive = {'a/blob.bin': blobV2, 'docs/readme.txt': readme};
      _writeTree(install, {
        'old/data.bin': data,
        'big/big.bin': big,
        'lib/app.jar': _zip(v1Archive),
      });

      final source = _handManifest(
        '1.0.0',
        const FastCdcConfig(),
        const {},
        files: {'old/data.bin': data, 'big/big.bin': big},
        archives: {'lib/app.jar': v1Archive},
      );
      final targetFiles = {'new/data.bin': data, 'big/big_v2.bin': big};
      final target = _handManifest(
        '2.0.0',
        _c8k,
        _c8kInfoBlock,
        files: targetFiles,
        archives: {'lib/app.jar': v2Archive},
      );
      // Only bytes that exist nowhere on the client are supplied.
      final preloaded = _chunkPayloads(
        [blobV2],
        _c8k,
        exclude: _hashSet([data, big, blobV1, readme], _c8k),
      );
      expect(preloaded, isNotEmpty);

      final result = await _upgrade(
        install,
        target,
        source: source,
        preloaded: preloaded,
      );
      expect(
        result.isSuccess,
        isTrue,
        reason:
            'cross-config upgrade must re-chunk local donors with C8K: ${result.errors}',
      );
      expect(result.downloadedChunks, 0);
      _expectTreeMatches(install, {
        ...targetFiles,
        'lib/app.jar': _zip(v2Archive),
      });
    });

    test('.fast_cache.fb records the FastCDC config so a non-default C8K config keeps cache acceleration on the next C8K upgrade', () async {
      final dir = _tempDir('cdc_cache_same_cfg_');
      final install = Directory(p.join(dir.path, 'install'))..createSync();
      final keep = _randomBytes(256 * 1024, 61);
      _writeTree(install, {'keep.bin': keep});
      final keepHashes = _hashSet([keep], _c8k);

      // Upgrade #1 (no source manifest): fallback indexing re-chunks keep.bin
      // with C8K and caches its coordinates. other.bin shares no bytes with
      // keep.bin, so keep.bin stays the only donor for later upgrades.
      final other = _randomBytes(48 * 1024, 62);
      final r1 = await _upgrade(
        install,
        _handManifest(
          '2.0.0',
          _c8k,
          _c8kInfoBlock,
          files: {'keep.bin': keep, 'other.bin': other},
        ),
        preloaded: _chunkPayloads([other], _c8k),
      );
      expect(r1.isSuccess, isTrue, reason: '${r1.errors}');
      final cacheFile = File(p.join(install.path, '.fast_cache.fb'));
      expect(
        FastPathCache.loadFromFile(cacheFile).getEntry('keep.bin')?.chunkCoords,
        isNotEmpty,
      );

      // Force the fallback path (no source manifest) for the next upgrade.
      File(p.join(install.path, '.version_manifest.fb.zst')).deleteSync();
      final new3 = _concat(keep, _randomBytes(2500, 63));
      final tracer = TraceRecorder();
      final r2 = await _upgrade(
        install,
        _handManifest(
          '3.0.0',
          _c8k,
          _c8kInfoBlock,
          files: {'keep.bin': keep, 'new3.bin': new3},
        ),
        preloaded: _chunkPayloads([new3], _c8k, exclude: keepHashes),
        tracer: tracer,
      );
      expect(r2.isSuccess, isTrue, reason: '${r2.errors}');
      final reindexed = [
        for (final e in tracer.events)
          if (e.name == 'local_index_file' && e.args?['path'] == 'keep.bin') e,
      ];
      expect(
        reindexed,
        isEmpty,
        reason: 'same-config C8K upgrade must reuse cached chunk coordinates',
      );
      _expectTreeMatches(install, {'keep.bin': keep, 'new3.bin': new3});
      expect(
        (FastPathCache.loadFromFile(cacheFile) as dynamic).fastCdcConfig,
        equals(_c8k),
      );
    });

    test('a FastCDC config change (C8K -> T0) invalidates stale .fast_cache.fb coordinates instead of trusting them', () async {
      final dir = _tempDir('cdc_cache_cfg_change_');
      final install = Directory(p.join(dir.path, 'install'))..createSync();
      final keep = _randomBytes(256 * 1024, 71);
      _writeTree(install, {'keep.bin': keep});

      final other = _randomBytes(48 * 1024, 72);
      final r1 = await _upgrade(
        install,
        _handManifest(
          '2.0.0',
          _c8k,
          _c8kInfoBlock,
          files: {'keep.bin': keep, 'other.bin': other},
        ),
        preloaded: _chunkPayloads([other], _c8k),
      );
      expect(r1.isSuccess, isTrue, reason: '${r1.errors}');
      expect(
        FastPathCache.loadFromFile(File(p.join(install.path, '.fast_cache.fb')))
            .getEntry('keep.bin')
            ?.chunkCoords,
        isNotEmpty,
        reason: 'precondition: keep.bin has cached C8K coordinates',
      );

      // keep.bin is the only donor for new4.bin's T0 chunks.
      File(p.join(install.path, '.version_manifest.fb.zst')).deleteSync();
      const t0 = FastCdcConfig();
      final new4 = _concat(keep, _randomBytes(2500, 73));
      final r2 = await _upgrade(
        install,
        _handManifest(
          '4.0.0',
          t0,
          const {},
          files: {'keep.bin': keep, 'new4.bin': new4},
        ),
        preloaded: _chunkPayloads([new4], t0, exclude: _hashSet([keep], t0)),
      );
      expect(
        r2.isSuccess,
        isTrue,
        reason:
            'stale C8K coordinates must be re-chunked with T0: ${r2.errors}',
      );
      expect(r2.downloadedChunks, 0);
      _expectTreeMatches(install, {'keep.bin': keep, 'new4.bin': new4});
    });

    test('no-source cross-config T0 -> C8K upgrade (unpacked SDK, no .fast_cache.fb) re-chunks >= 128 MiB donors and every .jar member, including renamed ones', () async {
      final dir = _tempDir('cdc_nosrc_t0_c8k_');
      final install = Directory(p.join(dir.path, 'install'))..createSync();
      final big = _big129;
      final oldBlob = _randomBytes(160 * 1024, 151);
      final newBlob = _insert(oldBlob, 70 * 1024, _randomBytes(500, 152));
      final readme = _textBytes(40 * 1024, 153);
      // An SDK unpacked from a zip or tarball: no source manifest, no cache.
      _writeTree(install, {
        'big/big.bin': big,
        'lib/app.jar': _zip({'a/old.bin': oldBlob, 'docs/readme.txt': readme}),
      });
      final v2Archive = {'a/new.bin': newBlob, 'docs/readme.txt': readme};
      final target = _handManifest(
        '2.0.0',
        _c8k,
        _c8kInfoBlock,
        files: {'big/big_v2.bin': big},
        archives: {'lib/app.jar': v2Archive},
      );
      // Only bytes that exist nowhere on the client are supplied.
      final preloaded = _chunkPayloads(
        [newBlob],
        _c8k,
        exclude: _hashSet([big, oldBlob, readme], _c8k),
      );
      expect(preloaded, isNotEmpty);

      final result = await _upgrade(install, target, preloaded: preloaded);
      expect(
        result.isSuccess,
        isTrue,
        reason:
            'unstamped local files count as T0, so a C8K target must re-chunk '
            'the 129 MiB donor and unroll lib/app.jar (incl. the renamed '
            'a/old.bin): ${result.errors}',
      );
      expect(result.downloadedChunks, 0);
      _expectTreeMatches(install, {
        'big/big_v2.bin': big,
        'lib/app.jar': _zip(v2Archive),
      });
    });

    test('no-source cross-config C8K -> T0 upgrade (stamped .fast_cache.fb) re-chunks >= 128 MiB donors and every .jar member, including renamed ones', () async {
      final dir = _tempDir('cdc_nosrc_c8k_t0_');
      final install = Directory(p.join(dir.path, 'install'))..createSync();
      final big = _big129;
      final oldBlob = _randomBytes(160 * 1024, 161);
      final newBlob = _insert(oldBlob, 70 * 1024, _randomBytes(500, 162));
      final readme = _textBytes(40 * 1024, 163);
      final extra = _randomBytes(24 * 1024, 164);
      final v1Archive = {'a/old.bin': oldBlob, 'docs/readme.txt': readme};
      _writeTree(install, {'big/big.bin': big, 'lib/app.jar': _zip(v1Archive)});

      // Upgrade #1 is a same-config C8K upgrade with a source manifest; it
      // leaves a C8K install whose .fast_cache.fb records C8K.
      final v1 = _handManifest(
        '1.0.0',
        _c8k,
        _c8kInfoBlock,
        files: {'big/big.bin': big},
        archives: {'lib/app.jar': v1Archive},
      );
      final v1b = _handManifest(
        '1.0.1',
        _c8k,
        _c8kInfoBlock,
        files: {'big/big.bin': big, 'extra.bin': extra},
        archives: {'lib/app.jar': v1Archive},
      );
      final r1 = await _upgrade(
        install,
        v1b,
        source: v1,
        preloaded: _chunkPayloads([extra], _c8k),
      );
      expect(r1.isSuccess, isTrue, reason: 'precondition: ${r1.errors}');

      // Upgrade #2 has no source manifest: only the cache stamp records that
      // the local files were chunked with C8K.
      File(p.join(install.path, '.version_manifest.fb.zst')).deleteSync();
      const t0 = FastCdcConfig();
      final v2Archive = {'a/new.bin': newBlob, 'docs/readme.txt': readme};
      final target = _handManifest(
        '2.0.0',
        t0,
        const {},
        files: {'big/big_v2.bin': big, 'extra.bin': extra},
        archives: {'lib/app.jar': v2Archive},
      );
      final preloaded = _chunkPayloads(
        [newBlob],
        t0,
        exclude: _hashSet([big, oldBlob, readme, extra], t0),
      );
      expect(preloaded, isNotEmpty);

      final r2 = await _upgrade(install, target, preloaded: preloaded);
      expect(
        r2.isSuccess,
        isTrue,
        reason:
            'a C8K-stamped install upgrading to T0 must re-chunk the 129 MiB '
            'donor and unroll lib/app.jar (incl. the renamed a/old.bin): '
            '${r2.errors}',
      );
      expect(r2.downloadedChunks, 0);
      _expectTreeMatches(install, {
        'big/big_v2.bin': big,
        'extra.bin': extra,
        'lib/app.jar': _zip(v2Archive),
      });
    });

    test('fallback archive donors (no source artifact) extract every local member and re-chunk it from scratch with the job config', () async {
      final dir = _tempDir('cdc_fallback_archive_');
      final changedV1 = _randomBytes(160 * 1024, 171);
      final changedV2 = _insert(changedV1, 70 * 1024, _randomBytes(500, 172));
      final renamed = _randomBytes(96 * 1024, 173);
      final jar = File(p.join(dir.path, 'app.jar'))
        ..writeAsBytesSync(
          _zip({
            // Same name in the target, but the target inserted 500 bytes.
            'a/blob.bin': changedV1,
            // Renamed to a/new.bin in the target.
            'a/old.bin': renamed,
            // Unknown to the target, and a Zucchini-routable executable.
            'lib/old.dll': _pe(8),
          }),
        );
      ManifestArtifact targetMember(String name, Uint8List bytes) =>
          ManifestArtifact(
            path: encodeArchivePath('lib/app.jar', name),
            routingType: 'cdc',
            finalSize: bytes.length,
            finalHash: _sha256(bytes),
            chunks: _chunksFor(bytes, _c8k),
          );

      final results = await WorkerPool(concurrency: 1).indexFilesParallel([
        LocalIndexingJob(
          fileIndex: 0,
          filePath: jar.path,
          relativePath: 'lib/app.jar',
          routingType: RoutingType.archive.value,
          childArtifacts: [
            targetMember('a/blob.bin', changedV2),
            targetMember('a/new.bin', renamed),
          ],
          neededHashes: _hashSet([changedV2, renamed], _c8k),
          fastCdcConfig: _c8k,
        ),
      ]);
      final result = results.single;
      expect(result.success, isTrue, reason: result.error);
      final members = result.archiveMembers ?? const <String, FastPathEntry>{};
      List<(int, int, String)> coordsOf(String name) => [
        for (final c
            in members[name]?.chunkCoords ?? const <FastPathChunkCoord>[])
          (c.offset, c.length, _clean(c.hash)),
      ];
      List<(int, int, String)> c8kCoords(Uint8List bytes) => [
        for (final (start, stop) in _boundaries(bytes, _c8k))
          (
            start,
            stop - start + 1,
            _clean(
              xxh3_128(Uint8List.sublistView(bytes, start, stop + 1))
                  .toString(),
            ),
          ),
      ];

      expect(
        coordsOf('a/blob.bin'),
        c8kCoords(changedV1),
        reason:
            'a changed member gets complete C8K coordinates for its local '
            'bytes, not the prefix that matches the target chunk list',
      );
      expect(
        coordsOf('a/old.bin'),
        c8kCoords(renamed),
        reason: 'a renamed member must still be extracted and chunked',
      );
      expect(
        {for (final h in result.chunks.keys) _clean(h)},
        containsAll(_hashSet([renamed], _c8k)),
        reason: 'the renamed member donates its chunks to a/new.bin',
      );
      expect(
        members['lib/old.dll']?.refsHash,
        isNotNull,
        reason: 'executable members unknown to the target are Zucchini-split',
      );
      expect(coordsOf('lib/old.dll'), isNotEmpty);
    });
  });

  group('#3 / #4 / #7 end-to-end chain', () {
    test('C8K build v1 -> incremental update -> C8K build v2 -> same-config C8K->C8K and cross-config T0->C8K client upgrades reuse every local chunk', () async {
      final dir = _tempDir('cdc_e2e_chain_');
      final data = _randomBytes(320 * 1024, 81);
      final blob = _randomBytes(192 * 1024, 82);
      final readme = _textBytes(48 * 1024, 83);
      final wasm = _wasmBytes(96 * 1024, 84);
      Map<String, Uint8List> sdkFiles(int variant) => {
        'bin/tool.txt': Uint8List.fromList(
          utf8.encode('tool version $variant\n' * 64),
        ),
        'lib/data.bin': variant == 1
            ? data
            : _insert(data, 150 * 1024, _randomBytes(777, 85)),
        'lib/app.jar': _zip({
          'a/blob.bin': variant == 1
              ? blob
              : _insert(blob, 90 * 1024, _randomBytes(333, 86)),
          'docs/readme.txt': readme,
        }),
        'lib/engine.dll': _pe(variant == 1 ? 8 : 9),
        'web/app.wasm': wasm,
      };
      final v1Files = sdkFiles(1);
      final v2Files = sdkFiles(2);
      final sdkV1 = Directory(p.join(dir.path, 'sdk_v1'));
      final sdkV2 = Directory(p.join(dir.path, 'sdk_v2'));
      _writeTree(sdkV1, v1Files);
      _writeTree(sdkV2, v2Files);

      // 1. C8K release v1.
      final cas = CasPool(Directory(p.join(dir.path, 'cas')));
      final v1 = await _build(
        _builder(cas, fastCdcConfig: _c8k),
        sdkV1,
        '1.0.0',
        Directory(p.join(dir.path, 'served_v1')),
      );
      _expectFastCdcInfo(v1.manifest.infoBlock, _c8kInfoBlock, 'v1');

      // 2. Incremental update (no explicit config: must inherit C8K).
      final extra = Directory(p.join(dir.path, 'extra'));
      final payload = _randomBytes(200 * 1024, 87);
      _writeTree(extra, {'payload.bin': payload});
      final v1u =
          await ManifestUpdater(
            casPool: cas,
            profile: ProjectProfile.pachunk,
          ).update(
            manifestFile: v1.manifestFile,
            packFile: v1.packFile,
            addDirectories: [DirectoryAddition(extra, targetPrefix: 'extra')],
            version: '1.0.1',
            outputManifestPath: p.join(
              dir.path,
              'served_v1u',
              'manifest_1.0.1.fb.zst',
            ),
            outputPackPath: p.join(dir.path, 'served_v1u', '1.0.1.pack'),
          );
      _expectFastCdcInfo(v1u.manifest.infoBlock, _c8kInfoBlock, 'v1u');
      _expectFastCdcInfo(
        PackfileReader.readHeaderFromFileSync(File(v1u.packPath)).infoBlock,
        _c8kInfoBlock,
        'v1u .pack header',
      );
      expect(
        _sizes(_artifact(v1u.manifest, 'extra/payload.bin').chunks),
        _cdcSizes(payload, _c8k),
      );

      // 3. C8K release v2.
      final v2 = await _build(
        _builder(cas, fastCdcConfig: _c8k),
        sdkV2,
        '2.0.0',
        Directory(p.join(dir.path, 'served_v2')),
      );
      final v2Hashes = _manifestHashes(v2.manifest);

      // 4. Same-config C8K -> C8K upgrade: only chunks absent from v1u ship.
      final sameInstall = Directory(p.join(dir.path, 'install_same'));
      _writeTree(sameInstall, {...v1Files, 'extra/payload.bin': payload});
      final same = await _upgrade(
        sameInstall,
        v2.manifest,
        source: v1u.manifest,
        preloaded: _preloadFromCas(
          cas,
          v2Hashes.difference(_manifestHashes(v1u.manifest)),
        ),
      );
      expect(same.isSuccess, isTrue, reason: '${same.errors}');
      expect(same.downloadedChunks, 0);
      _expectTreeMatchesManifest(sameInstall, v2.manifest);
      expect(
        (FastPathCache.loadFromFile(
          File(p.join(sameInstall.path, '.fast_cache.fb')),
        ) as dynamic).fastCdcConfig,
        equals(_c8k),
      );

      // 5. Cross-config T0 -> C8K upgrade from a production-default v1.
      final v1T0 = await _build(
        _builder(CasPool(Directory(p.join(dir.path, 'cas_t0')))),
        sdkV1,
        '1.0.0',
        Directory(p.join(dir.path, 'served_v1_t0')),
      );
      expect(
        FastCdcConfig.fromInfoBlock(v1T0.manifest.infoBlock),
        equals(const FastCdcConfig()),
      );
      final crossInstall = Directory(p.join(dir.path, 'install_cross'));
      _writeTree(crossInstall, v1Files);
      final cross = await _upgrade(
        crossInstall,
        v2.manifest,
        source: v1T0.manifest,
        preloaded: _preloadFromCas(
          cas,
          v2Hashes.difference(_manifestHashes(v1.manifest)),
        ),
      );
      expect(
        cross.isSuccess,
        isTrue,
        reason:
            'cross-config must re-chunk local v1 files with C8K: ${cross.errors}',
      );
      expect(cross.downloadedChunks, 0);
      _expectTreeMatchesManifest(crossInstall, v2.manifest);
    });
  });

  group('#8: pachunk_pack CLI naming and --cdc-* flags', () {
    Uint8List cliData() => _randomBytes(96 * 1024, 91);

    Directory cliSdk(Directory dir) {
      final sdk = Directory(p.join(dir.path, 'sdk'));
      _writeTree(sdk, {
        'bin/tool.txt': Uint8List.fromList(utf8.encode('tool\n' * 32)),
        'lib/data.bin': cliData(),
      });
      return sdk;
    }

    test('build keeps dotted semver names: manifest_3.47.5.json and 3.47.5.pack (never manifest_3.47.*)', () async {
      final dir = _tempDir('cdc_cli_names_');
      final sdk = cliSdk(dir);
      final out = Directory(p.join(dir.path, 'out'))..createSync();
      final manifestPath = p.join(out.path, 'manifest_3.47.5.fb.zst');
      final runner = CommandRunner<void>('pachunk_pack', 'test')
        ..addCommand(BuildCommand());
      await runner.run([
        'build',
        '3.47.5',
        sdk.path,
        manifestPath,
        '--format',
        'json',
        '--profile',
        'pachunk',
        '--cas-pool',
        p.join(dir.path, 'cas'),
      ]);

      expect(
        File(p.join(out.path, 'manifest_3.47.5.json')).existsSync(),
        isTrue,
        reason: '--format json must keep the full 3.47.5 version',
      );
      expect(
        File(p.join(out.path, '3.47.5.pack')).existsSync(),
        isTrue,
        reason: 'default .pack path must be <version>.pack',
      );
      for (final wrong in const [
        'manifest_3.47.json',
        'manifest_3.47.pack',
        '3.47.pack',
        'manifest_3.47.5.pack',
      ]) {
        expect(
          File(p.join(out.path, wrong)).existsSync(),
          isFalse,
          reason: wrong,
        );
      }
      expect(ManifestConverter.load(manifestPath).packUrl, '3.47.5.pack');
    });

    test('build/ingest/inject/update/diff accept --cdc-profile and --cdc-* overrides', () {
      final runner = CommandRunner<void>('pachunk_pack', 'test');
      addPackCommands(runner);
      for (final command in const [
        'build',
        'ingest',
        'inject',
        'update',
        'diff',
      ]) {
        final parser = runner.argParser.commands[command];
        expect(parser, isNotNull, reason: command);
        final results = parser!.parse(const [
          '--cdc-profile',
          'c8k',
          '--cdc-min',
          '2048',
          '--cdc-avg',
          '6737',
          '--cdc-max',
          '32768',
          '--cdc-mask-s',
          '0x7fff',
          '--cdc-mask-l',
          '0x07ff',
          '--cdc-shift',
          '16',
        ]);
        expect(results['cdc-profile'], 'c8k', reason: command);
        expect(results['cdc-mask-l'], '0x07ff', reason: command);
      }
    });

    test('diff --cdc-profile c8k chunks both files with C8K', () async {
      final dir = _tempDir('cdc_cli_diff_');
      final source = _randomBytes(96 * 1024, 95);
      final target = _insert(source, 40 * 1024, _randomBytes(700, 96));
      final sourceFile = File(p.join(dir.path, 'a.bin'))
        ..writeAsBytesSync(source);
      final targetFile = File(p.join(dir.path, 'b.bin'))
        ..writeAsBytesSync(target);
      final c8kChunks = _cdcSizes(target, _c8k).length;
      expect(
        c8kChunks,
        isNot(_cdcSizes(target, const FastCdcConfig()).length),
        reason: 'precondition: C8K and T0 cut the target differently',
      );

      final lines = <String>[];
      final runner = CommandRunner<void>('pachunk_pack', 'test')
        ..addCommand(DiffCommand());
      await runZoned(
        () => runner.run([
          'diff',
          sourceFile.path,
          targetFile.path,
          '--cdc-profile',
          'c8k',
        ]),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => lines.add(line),
        ),
      );
      expect(
        lines,
        contains(matches(RegExp('Target Chunks: +$c8kChunks total chunks'))),
      );
    });

    test('build --cdc-profile c8k produces a C8K manifest, .pack header, and C8K chunk boundaries', () async {
      final dir = _tempDir('cdc_cli_profile_');
      final sdk = cliSdk(dir);
      final manifestPath = p.join(dir.path, 'out', 'manifest_3.47.6.fb.zst');
      final packPath = p.join(dir.path, 'out', 'c8k.pack');
      final runner = CommandRunner<void>('pachunk_pack', 'test')
        ..addCommand(BuildCommand());
      await runner.run([
        'build',
        '3.47.6',
        sdk.path,
        manifestPath,
        '-p',
        packPath,
        '--cdc-profile',
        'c8k',
        '--profile',
        'pachunk',
        '--cas-pool',
        p.join(dir.path, 'cas'),
      ]);

      final m = ManifestConverter.load(manifestPath);
      _expectFastCdcInfo(m.infoBlock, _c8kInfoBlock, 'manifest');
      _expectFastCdcInfo(
        PackfileReader.readHeaderFromFileSync(File(packPath)).infoBlock,
        _c8kInfoBlock,
        '.pack header',
      );
      expect(
        _sizes(_artifact(m, 'lib/data.bin').chunks),
        _cdcSizes(cliData(), _c8k),
      );
    });

    test('explicit --cdc-* overrides apply on top of a profile and invalid combinations are rejected', () async {
      final dir = _tempDir('cdc_cli_overrides_');
      final sdk = cliSdk(dir);
      final manifestPath = p.join(dir.path, 'out', 'manifest_3.47.7.fb.zst');
      final packPath = p.join(dir.path, 'out', 'custom.pack');
      final runner = CommandRunner<void>('pachunk_pack', 'test')
        ..addCommand(BuildCommand());
      await runner.run([
        'build',
        '3.47.7',
        sdk.path,
        manifestPath,
        '-p',
        packPath,
        '--cdc-profile',
        'c16k',
        '--cdc-min',
        '1024',
        '--cdc-avg',
        '6000',
        '--cdc-max',
        '24576',
        '--cdc-mask-s',
        '0x3fff',
        '--cdc-mask-l',
        '0x03ff',
        '--cdc-shift',
        '20',
        '--profile',
        'pachunk',
        '--cas-pool',
        p.join(dir.path, 'cas'),
      ]);

      const custom = FastCdcConfig(
        minSize: 1024,
        avgSize: 6000,
        maxSize: 24576,
        maskS: 0x3FFF,
        maskL: 0x03FF,
        shift: 20,
      );
      final m = ManifestConverter.load(manifestPath);
      _expectFastCdcInfo(m.infoBlock, const {
        'fastcdc.gear_seed': '0x853c49e6748fea9b',
        'fastcdc.min_size': '1024',
        'fastcdc.avg_size': '6000',
        'fastcdc.max_size': '24576',
        'fastcdc.mask_s': '0x3fff',
        'fastcdc.mask_l': '0x03ff',
        'fastcdc.shift': '20',
        'fastcdc.pdb_page_size': '4096',
      }, 'manifest');
      expect(
        _sizes(_artifact(m, 'lib/data.bin').chunks),
        _cdcSizes(cliData(), custom),
      );

      for (final bad in const [
        ['--cdc-profile', 'bogus'],
        ['--cdc-min', '9000', '--cdc-avg', '4096'],
        ['--cdc-mask-s', 'zzz'],
      ]) {
        await expectLater(
          runner.run([
            'build',
            '3.47.8',
            sdk.path,
            p.join(dir.path, 'bad', 'manifest_3.47.8.fb.zst'),
            ...bad,
            '--profile',
            'pachunk',
            '--cas-pool',
            p.join(dir.path, 'cas'),
          ]),
          throwsA(isA<UsageException>()),
          reason: '$bad',
        );
      }
    });

    test(
      'update without --cdc-* flags preserves the release FastCDC config',
      () async {
        final dir = _tempDir('cdc_cli_update_');
        final sdk = Directory(p.join(dir.path, 'sdk'));
        _writeTree(sdk, {'lib/base.bin': _randomBytes(128 * 1024, 93)});
        final v1 = await _build(
          _builder(CasPool(Directory(p.join(dir.path, 'cas_build')))),
          sdk,
          '1.0.0',
          Directory(p.join(dir.path, 'out')),
        );
        _restampManifest(v1.manifestFile, _c8kInfoBlock);

        final extra = Directory(p.join(dir.path, 'extra'));
        final payload = _randomBytes(200 * 1024, 94);
        _writeTree(extra, {'payload.bin': payload});
        final runner = CommandRunner<void>('pachunk_pack', 'test')
          ..addCommand(UpdateCommand());
        await runner.run([
          'update',
          '1.0.0',
          '--manifest',
          v1.manifestFile.path,
          '--pack',
          v1.packFile.path,
          '--add-dir',
          extra.path,
          '--prefix',
          'extra',
          '--profile',
          'pachunk',
          '--cas-pool',
          p.join(dir.path, 'cas'),
        ]);

        final m = ManifestConverter.load(v1.manifestFile.path);
        _expectFastCdcInfo(m.infoBlock, _c8kInfoBlock, 'manifest');
        expect(
          _sizes(_artifact(m, 'extra/payload.bin').chunks),
          _cdcSizes(payload, _c8k),
        );

        // Partial --cdc-max override on update layers on top of the release's
        // existing C8K config instead of resetting min/avg/masks to T0.
        await runner.run([
          'update',
          '1.0.0',
          '--manifest',
          v1.manifestFile.path,
          '--pack',
          v1.packFile.path,
          '--add-dir',
          extra.path,
          '--prefix',
          'extra2',
          '--cdc-max',
          '65536',
          '--profile',
          'pachunk',
          '--cas-pool',
          p.join(dir.path, 'cas2'),
        ]);
        final m2 = ManifestConverter.load(v1.manifestFile.path);
        expect(m2.infoBlock['fastcdc.min_size'], '2048');
        expect(m2.infoBlock['fastcdc.avg_size'], '6737');
        expect(m2.infoBlock['fastcdc.max_size'], '65536');
        expect(m2.infoBlock['fastcdc.mask_s'], '0x7fff');
        expect(m2.infoBlock['fastcdc.mask_l'], '0x07ff');
      },
    );

    test('ingest_flutter_sdk.dart forwards --cdc-profile and --cdc-* overrides to pachunk_pack ingest', () async {
      final dir = _tempDir('cdc_ingest_example_');
      final repo = Directory(p.join(dir.path, 'flutter'))..createSync();
      ProcessResult git(List<String> args) =>
          Process.runSync('git', args, workingDirectory: repo.path);
      git(['init', '-b', 'master']);
      git(['config', 'user.email', 'test@flutter.dev']);
      git(['config', 'user.name', 'Flutter Test']);
      File(p.join(repo.path, 'version')).writeAsStringSync('3.47.5\n');
      git(['add', '.']);
      git(['commit', '-m', 'release 3.47.5']);
      git(['tag', '3.47.5']);

      Future<String> dryRun(List<String> extraArgs) async {
        final out = StringBuffer();
        final err = StringBuffer();
        final code = await runIngestFlutterSdk(
          [
            '--sdk-dir=${repo.path}',
            '--output-dir=${p.join(dir.path, 'served')}',
            '--dry-run',
            ...extraArgs,
            '3.47.5',
          ],
          out: out,
          err: err,
        );
        expect(code, 0, reason: 'stderr: $err');
        return out
            .toString()
            .split('\n')
            .firstWhere((l) => l.contains('[DRY-RUN] pachunk_pack ingest'));
      }

      const flags = [
        '--cdc-profile=c8k',
        '--cdc-min=2048',
        '--cdc-avg=6737',
        '--cdc-max=32768',
        '--cdc-mask-s=0x7fff',
        '--cdc-mask-l=0x07ff',
        '--cdc-shift=16',
      ];
      final forwarded = await dryRun(flags);
      for (final flag in flags) {
        expect(forwarded, contains(flag));
      }
      expect(await dryRun(const []), isNot(contains('--cdc-')));
    });

    group(
      'Track 1: Top-Level YAML cdc_profile & FastCDC Precedence Plumbing',
      () {
        File writeYamlProfile(
          Directory dir, {
          required String id,
          String? cdcProfile,
        }) {
          final file = File(p.join(dir.path, '$id.yaml'))
            ..createSync(recursive: true);
          file.writeAsStringSync('''
id: $id
name: Custom $id Profile
${cdcProfile != null ? 'cdc_profile: $cdcProfile' : ''}
''');
          return file;
        }

        test('CiManifestBuilder with custom YAML profile cdc_profile: c8k uses c8k when fastCdcConfig is omitted', () async {
          final dir = _tempDir('cdc_track1_ci_');
          final profileFile = writeYamlProfile(
            dir,
            id: 'custom_c8k',
            cdcProfile: 'c8k',
          );
          final profile = YamlProjectProfile.fromFile(profileFile);
          expect(profile.defaultFastCdcConfig, equals(_c8k));

          final sdk = Directory(p.join(dir.path, 'sdk'));
          final data = _randomBytes(128 * 1024, 71);
          _writeTree(sdk, {'lib/data.bin': data});

          final builder = CiManifestBuilder(
            casPool: CasPool(Directory(p.join(dir.path, 'cas'))),
            profile: profile,
          );
          expect(builder.fastCdcConfig, equals(_c8k));

          final built = await _build(
            builder,
            sdk,
            '1.0.0',
            Directory(p.join(dir.path, 'out')),
          );

          _expectFastCdcInfo(
            built.manifest.infoBlock,
            _c8kInfoBlock,
            'manifest',
          );
          final header = PackfileReader.readHeaderFromFileSync(built.packFile);
          _expectFastCdcInfo(header.infoBlock, _c8kInfoBlock, '.pack header');
          expect(
            _sizes(_artifact(built.manifest, 'lib/data.bin').chunks),
            _cdcSizes(data, _c8k),
          );

          // Explicit fastCdcConfig parameter on CiManifestBuilder overrides the YAML profile
          final c4kBuilder = CiManifestBuilder(
            casPool: CasPool(Directory(p.join(dir.path, 'cas_c4k'))),
            profile: profile,
            fastCdcConfig: FastCdcConfig.c4k,
          );
          expect(c4kBuilder.fastCdcConfig, equals(FastCdcConfig.c4k));
          final builtC4k = await _build(
            c4kBuilder,
            sdk,
            '2.0.0',
            Directory(p.join(dir.path, 'out_c4k')),
          );
          final c4kEntries = FastCdcConfig.c4k.toInfoBlockEntries();
          _expectFastCdcInfo(
            builtC4k.manifest.infoBlock,
            c4kEntries,
            'manifest c4k',
          );
          expect(
            _sizes(_artifact(builtC4k.manifest, 'lib/data.bin').chunks),
            _cdcSizes(data, FastCdcConfig.c4k),
          );
        });

        test('CLI build with --profile <c8k_profile.yaml> and no --cdc-* flags uses FastCdcConfig.c8k', () async {
          final dir = _tempDir('cdc_track1_build_c8k_');
          final profileFile = writeYamlProfile(
            dir,
            id: 'c8k_prof',
            cdcProfile: 'c8k',
          );
          final sdk = cliSdk(dir);
          final manifestPath = p.join(dir.path, 'out', 'manifest_1.0.0.fb.zst');
          final packPath = p.join(dir.path, 'out', '1.0.0.pack');
          final runner = CommandRunner<void>('pachunk_pack', 'test')
            ..addCommand(BuildCommand());
          await runner.run([
            'build',
            '1.0.0',
            sdk.path,
            manifestPath,
            '-p',
            packPath,
            '--profile',
            profileFile.path,
            '--cas-pool',
            p.join(dir.path, 'cas'),
          ]);

          final m = ManifestConverter.load(manifestPath);
          _expectFastCdcInfo(m.infoBlock, _c8kInfoBlock, 'manifest');
          final header = PackfileReader.readHeaderFromFileSync(File(packPath));
          _expectFastCdcInfo(header.infoBlock, _c8kInfoBlock, '.pack header');
          expect(
            _sizes(_artifact(m, 'lib/data.bin').chunks),
            _cdcSizes(cliData(), _c8k),
          );
        });

        test('CLI build with --profile <c8k_profile.yaml> --cdc-profile c4k overrides YAML profile with c4k', () async {
          final dir = _tempDir('cdc_track1_build_override_');
          final profileFile = writeYamlProfile(
            dir,
            id: 'c8k_prof',
            cdcProfile: 'c8k',
          );
          final sdk = cliSdk(dir);
          final manifestPath = p.join(dir.path, 'out', 'manifest_1.0.0.fb.zst');
          final packPath = p.join(dir.path, 'out', '1.0.0.pack');
          final runner = CommandRunner<void>('pachunk_pack', 'test')
            ..addCommand(BuildCommand());
          await runner.run([
            'build',
            '1.0.0',
            sdk.path,
            manifestPath,
            '-p',
            packPath,
            '--profile',
            profileFile.path,
            '--cdc-profile',
            'c4k',
            '--cas-pool',
            p.join(dir.path, 'cas'),
          ]);

          final m = ManifestConverter.load(manifestPath);
          final c4k = FastCdcConfig.c4k;
          final c4kEntries = c4k.toInfoBlockEntries();
          _expectFastCdcInfo(m.infoBlock, c4kEntries, 'manifest');
          final header = PackfileReader.readHeaderFromFileSync(File(packPath));
          _expectFastCdcInfo(header.infoBlock, c4kEntries, '.pack header');
          expect(
            _sizes(_artifact(m, 'lib/data.bin').chunks),
            _cdcSizes(cliData(), c4k),
          );
        });

        test('CLI build with --profile <c8k_profile.yaml> --cdc-max 65536 inherits c8k and overrides only max', () async {
          final dir = _tempDir('cdc_track1_build_partial_');
          final profileFile = writeYamlProfile(
            dir,
            id: 'c8k_prof',
            cdcProfile: 'c8k',
          );
          final sdk = cliSdk(dir);
          final manifestPath = p.join(dir.path, 'out', 'manifest_1.0.0.fb.zst');
          final packPath = p.join(dir.path, 'out', '1.0.0.pack');
          final runner = CommandRunner<void>('pachunk_pack', 'test')
            ..addCommand(BuildCommand());
          await runner.run([
            'build',
            '1.0.0',
            sdk.path,
            manifestPath,
            '-p',
            packPath,
            '--profile',
            profileFile.path,
            '--cdc-max',
            '65536',
            '--cas-pool',
            p.join(dir.path, 'cas'),
          ]);

          final m = ManifestConverter.load(manifestPath);
          expect(m.infoBlock['fastcdc.min_size'], '2048');
          expect(m.infoBlock['fastcdc.avg_size'], '6737');
          expect(m.infoBlock['fastcdc.max_size'], '65536');
          expect(m.infoBlock['fastcdc.mask_s'], '0x7fff');
          expect(m.infoBlock['fastcdc.mask_l'], '0x07ff');
          expect(m.infoBlock['fastcdc.shift'], '16');

          const expectedConfig = FastCdcConfig(
            minSize: 2048,
            avgSize: 6737,
            maxSize: 65536,
            maskS: 0x7fff,
            maskL: 0x07ff,
            shift: 16,
          );
          expect(
            _sizes(_artifact(m, 'lib/data.bin').chunks),
            _cdcSizes(cliData(), expectedConfig),
          );
        });

        test('ManifestUpdater and CLI update precedence: existing release config preserved, unrecorded falls back to profile, CLI overrides both', () async {
          final dir = _tempDir('cdc_track1_update_precedence_');
          final c8kProfileFile = writeYamlProfile(
            dir,
            id: 'c8k_prof',
            cdcProfile: 'c8k',
          );

          final sdk = Directory(p.join(dir.path, 'sdk'));
          _writeTree(sdk, {'lib/base.bin': _randomBytes(128 * 1024, 88)});

          // Build base release v1 with c16k
          final v1 = await _build(
            _builder(
              CasPool(Directory(p.join(dir.path, 'cas_build'))),
              fastCdcConfig: FastCdcConfig.c16k,
            ),
            sdk,
            '1.0.0',
            Directory(p.join(dir.path, 'out')),
          );

          final extra = Directory(p.join(dir.path, 'extra'));
          final payload = _randomBytes(200 * 1024, 89);
          _writeTree(extra, {'payload.bin': payload});

          final runner = CommandRunner<void>('pachunk_pack', 'test')
            ..addCommand(UpdateCommand());

          // 1. Existing release with recorded info_block (c16k) updated with a c8k YAML profile
          // and no --cdc-* flags PRESERVES the existing release's c16k config.
          await runner.run([
            'update',
            '1.0.0',
            '--manifest',
            v1.manifestFile.path,
            '--pack',
            v1.packFile.path,
            '--add-dir',
            extra.path,
            '--prefix',
            'extra_c16k',
            '--profile',
            c8kProfileFile.path,
            '--cas-pool',
            p.join(dir.path, 'cas'),
          ]);

          final mPreserved = ManifestConverter.load(v1.manifestFile.path);
          final c16kEntries = FastCdcConfig.c16k.toInfoBlockEntries();
          _expectFastCdcInfo(
            mPreserved.infoBlock,
            c16kEntries,
            'manifest after update',
          );
          final headerPreserved = PackfileReader.readHeaderFromFileSync(
            v1.packFile,
          );
          _expectFastCdcInfo(
            headerPreserved.infoBlock,
            c16kEntries,
            '.pack header after update',
          );
          expect(
            _sizes(_artifact(mPreserved, 'extra_c16k/payload.bin').chunks),
            _cdcSizes(payload, FastCdcConfig.c16k),
          );

          // 2. Existing release with UNRECORDED fastcdc.* keys updated with a c8k YAML profile
          // and no --cdc-* flags falls back to profile's FastCdcConfig.c8k.
          final sdkUnrec = Directory(p.join(dir.path, 'sdk_unrec'));
          _writeTree(sdkUnrec, {'lib/base.bin': _randomBytes(128 * 1024, 77)});
          final unrec = await _build(
            _builder(CasPool(Directory(p.join(dir.path, 'cas_unrec')))),
            sdkUnrec,
            '2.0.0',
            Directory(p.join(dir.path, 'out_unrec')),
          );

          final mUnrecBefore = ManifestConverter.load(unrec.manifestFile.path);
          final unrecInfo = Map<String, String>.from(mUnrecBefore.infoBlock)
            ..removeWhere((k, _) => k.startsWith('fastcdc.'));
          ManifestPipelineCore.writeManifestAtomically(
            manifest: ReleaseManifest(
              manifestVersion: mUnrecBefore.manifestVersion,
              releaseId: mUnrecBefore.releaseId,
              totalUncompressedSize: mUnrecBefore.totalUncompressedSize,
              artifacts: mUnrecBefore.artifacts,
              dictHash: mUnrecBefore.dictHash,
              dictSize: mUnrecBefore.dictSize,
              packUrl: mUnrecBefore.packUrl,
              dictOffset: mUnrecBefore.dictOffset,
              dictLength: mUnrecBefore.dictLength,
              engineRevision: mUnrecBefore.engineRevision,
              upstreamArtifacts: mUnrecBefore.upstreamArtifacts,
              sourcePackages: mUnrecBefore.sourcePackages,
              infoBlock: unrecInfo,
            ),
            requestedPath: unrec.manifestFile.path,
            zstdLevel: 3,
          );

          final oldHeaderUnrec = PackfileReader.readHeaderFromFileSync(
            unrec.packFile,
          );
          final packWriterUnrec = PackfileWriter(infoBlock: unrecInfo);
          final rafUnrec = unrec.packFile.openSync();
          try {
            for (final entry in oldHeaderUnrec.entries) {
              rafUnrec.setPositionSync(entry.offset);
              final comp = rafUnrec.readSync(entry.length);
              packWriterUnrec.addChunk(
                entry.hashBlob,
                null,
                compressedData: comp,
              );
            }
          } finally {
            rafUnrec.closeSync();
          }
          packWriterUnrec.writeToSync(unrec.packFile);

          final extraUnrec = Directory(p.join(dir.path, 'extra_unrec'));
          final payloadUnrec = _randomBytes(200 * 1024, 91);
          _writeTree(extraUnrec, {'payload.bin': payloadUnrec});

          await runner.run([
            'update',
            '2.0.0',
            '--manifest',
            unrec.manifestFile.path,
            '--pack',
            unrec.packFile.path,
            '--add-dir',
            extraUnrec.path,
            '--prefix',
            'extra_unrec',
            '--profile',
            c8kProfileFile.path,
            '--cas-pool',
            p.join(dir.path, 'cas_unrec_update'),
          ]);

          final mUnrecUpdated = ManifestConverter.load(unrec.manifestFile.path);
          _expectFastCdcInfo(
            mUnrecUpdated.infoBlock,
            _c8kInfoBlock,
            'manifest after unrecorded update with c8k profile',
          );
          final headerUnrecUpdated = PackfileReader.readHeaderFromFileSync(
            unrec.packFile,
          );
          _expectFastCdcInfo(
            headerUnrecUpdated.infoBlock,
            _c8kInfoBlock,
            '.pack header after unrecorded update with c8k profile',
          );
          expect(
            _sizes(_artifact(mUnrecUpdated, 'extra_unrec/payload.bin').chunks),
            _cdcSizes(payloadUnrec, FastCdcConfig.c8k),
          );

          // 2b. Partial --cdc-max override on c16k release inherits c16k base parameters
          // (not c8k from profile), updating only maxSize.
          final extraPartial = Directory(p.join(dir.path, 'extra_partial'));
          final payloadPartial = _randomBytes(200 * 1024, 92);
          _writeTree(extraPartial, {'payload.bin': payloadPartial});

          await runner.run([
            'update',
            '1.0.0',
            '--manifest',
            v1.manifestFile.path,
            '--pack',
            v1.packFile.path,
            '--add-dir',
            extraPartial.path,
            '--prefix',
            'extra_partial',
            '--profile',
            c8kProfileFile.path,
            '--cdc-max',
            '131072',
            '--cas-pool',
            p.join(dir.path, 'cas_partial'),
          ]);

          final mPartial = ManifestConverter.load(v1.manifestFile.path);
          const expectedPartial = FastCdcConfig(
            minSize: 4096,
            avgSize: 13474,
            maxSize: 131072,
            maskS: 0xffff,
            maskL: 0x0fff,
            shift: 16,
          );
          final expectedPartialEntries = expectedPartial.toInfoBlockEntries();
          _expectFastCdcInfo(
            mPartial.infoBlock,
            expectedPartialEntries,
            'manifest after partial update override',
          );
          final headerPartial = PackfileReader.readHeaderFromFileSync(
            v1.packFile,
          );
          _expectFastCdcInfo(
            headerPartial.infoBlock,
            expectedPartialEntries,
            '.pack header after partial update override',
          );
          expect(
            _sizes(_artifact(mPartial, 'extra_partial/payload.bin').chunks),
            _cdcSizes(payloadPartial, expectedPartial),
          );

          // 3. Explicit CLI --cdc-profile c4k on update overrides both recorded info_block and YAML profile.
          final extraC4k = Directory(p.join(dir.path, 'extra_c4k'));
          final payloadC4k = _randomBytes(200 * 1024, 93);
          _writeTree(extraC4k, {'payload.bin': payloadC4k});

          await runner.run([
            'update',
            '1.0.0',
            '--manifest',
            v1.manifestFile.path,
            '--pack',
            v1.packFile.path,
            '--add-dir',
            extraC4k.path,
            '--prefix',
            'extra_c4k',
            '--profile',
            c8kProfileFile.path,
            '--cdc-profile',
            'c4k',
            '--cas-pool',
            p.join(dir.path, 'cas_c4k'),
          ]);

          final mOverridden = ManifestConverter.load(v1.manifestFile.path);
          final c4k = FastCdcConfig.c4k;
          final c4kEntries = c4k.toInfoBlockEntries();
          _expectFastCdcInfo(
            mOverridden.infoBlock,
            c4kEntries,
            'manifest after explicit c4k update',
          );
          final headerC4k = PackfileReader.readHeaderFromFileSync(v1.packFile);
          _expectFastCdcInfo(
            headerC4k.infoBlock,
            c4kEntries,
            '.pack header after explicit c4k update',
          );
          expect(
            _sizes(_artifact(mOverridden, 'extra_c4k/payload.bin').chunks),
            _cdcSizes(payloadC4k, c4k),
          );
        });
      },
    );
  });

  group(
    'ingest_worker_pool audit: every chunking path honors FastCdcConfig',
    () {
      test('raw CDC files, unrolled .jar members, and Zucchini skeleton + refs > 256 KiB use the job config across isolates', () async {
        final dir = _tempDir('cdc_pool_audit_');
        final data = _randomBytes(300 * 1024, 101);
        final blob = _randomBytes(150 * 1024, 102);
        final pe = _pe(8);
        _writeTree(dir, {
          'lib/data.bin': data,
          'lib/app.jar': _zip({
            'a/blob.bin': blob,
            'b.txt': _textBytes(8192, 3),
          }),
          'lib/engine.dll': pe,
        });
        FileIngestJob job(int index, String rel) => FileIngestJob(
          fileIndex: index,
          filePath: p.joinAll([dir.path, ...rel.split('/')]),
          relativePath: rel,
          cdnBaseUrl: 'https://cdn.example',
          version: '1.0.0',
          zstdLevel: 1,
          profileId: 'pachunk',
          fastCdcConfig: _c8k,
        );
        final results = await WorkerPool(concurrency: 3).processFilesParallel([
          job(0, 'lib/data.bin'),
          job(1, 'lib/app.jar'),
          job(2, 'lib/engine.dll'),
        ]);
        ProcessedArtifactPayload payload(String path) => results
            .expand((r) => r.artifacts)
            .firstWhere((a) => a.path == path);
        List<int> sizes(List<ProcessedChunk>? chunks) => [
          for (final c in chunks ?? const <ProcessedChunk>[]) c.size,
        ];

        expect(sizes(payload('lib/data.bin').chunks), _cdcSizes(data, _c8k));
        expect(
          sizes(payload(encodeArchivePath('lib/app.jar', 'a/blob.bin')).chunks),
          _cdcSizes(blob, _c8k),
        );
        final split = ZucchiniRunner.splitBytes(pe);
        final dll = payload('lib/engine.dll');
        expect(dll.routingType, 'normalized_cdc');
        expect(sizes(dll.chunks), _cdcSizes(split.skeletonBytes!, _c8k));
        expect(sizes(dll.refsChunks), _cdcSizes(split.refsBytes!, _c8k));
      });

      test(
        '>= 50 MiB partitioned binaries are sliced with the job config',
        () async {
          final dir = _tempDir('cdc_pool_large_');
          final pe = SampleReleaseGenerator.createSyntheticPe32Plus(
            codeSize: 52 * _kMiB,
            callStride: 1 << 16,
          );
          expect(
            pe.length,
            greaterThanOrEqualTo(BinaryPartitionUtil.kLargeBinaryThreshold),
          );
          final file = File(p.join(dir.path, 'huge.dll'))..writeAsBytesSync(pe);
          final results = await WorkerPool(concurrency: 4)
              .processFilesParallel([
                FileIngestJob(
                  fileIndex: 0,
                  filePath: file.path,
                  relativePath: 'bin/huge.dll',
                  cdnBaseUrl: 'https://cdn.example',
                  version: '1.0.0',
                  zstdLevel: 1,
                  profileId: 'pachunk',
                  fastCdcConfig: _c8k,
                ),
              ]);
          final art = results.single.artifacts.single;
          final split = ZucchiniRunner.splitBytes(pe);
          final skeleton = split.success ? split.skeletonBytes! : pe;
          expect([
            for (final c in art.chunks!) c.size,
          ], _cdcSizes(skeleton, _c8k));
        },
      );
    },
  );
}
