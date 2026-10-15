import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/src/ffi/zstd_ffi.dart';
import 'package:pachunk/zucchini_process.dart';

/// Helper to create realistic test data with high bit-entropy
Uint8List _generateTestData(int length, {int seed = 12345}) {
  final data = Uint8List(length);
  int state = seed;
  for (int i = 0; i < length; i++) {
    state = (state * 1664525 + 1013904223) & 0xFFFFFFFF;
    data[i] = (state >> 16) & 0xFF;
  }
  return data;
}

/// Helper to create a synthetic MSF 7.0 PDB for testing
Uint8List _createSyntheticMsfPdb({int numPages = 64, int pageSize = 4096}) {
  final totalBytes = numPages * pageSize;
  final buffer = Uint8List(totalBytes);
  final bd = ByteData.sublistView(buffer);

  // MSF 7.0 Magic (32 bytes)
  const magic = [
    0x4D, 0x69, 0x63, 0x72, 0x6F, 0x73, 0x6F, 0x66, 0x74, 0x20, // Microsoft
    0x43, 0x2F, 0x43, 0x2B, 0x2B, 0x20, // C/C++
    0x4D, 0x53, 0x46, 0x20, // MSF
    0x37, 0x2E, 0x30, 0x30, // 7.00
    0x0D, 0x0A, 0x1A, 0x44, 0x53, 0x00, 0x00, 0x00, // \r\n\x1aDS\0\0\0
  ];
  for (int i = 0; i < 32; i++) {
    buffer[i] = magic[i];
  }

  // SuperBlock fields
  bd.setUint32(32, pageSize, Endian.little); // block_size
  bd.setUint32(36, 1, Endian.little); // free_block_map_block
  bd.setUint32(40, numPages, Endian.little); // num_blocks
  bd.setUint32(44, pageSize, Endian.little); // num_directory_bytes
  bd.setUint32(48, 0, Endian.little); // reserved
  bd.setUint32(52, 2, Endian.little); // block_map_addr

  // Fill subsequent pages with deterministic entropy data
  int state = 987654321;
  for (int page = 1; page < numPages; page++) {
    final pageStart = page * pageSize;
    for (int j = 0; j < pageSize; j++) {
      state = (state * 1664525 + 1013904223) & 0xFFFFFFFF;
      buffer[pageStart + j] = (state >> 16) & 0xFF;
    }
  }

  return buffer;
}

/// Helper to resolve files regardless of working directory
File _resolveFile(String path) {
  var file = File(path);
  if (file.existsSync()) return file;
  if (path.startsWith('../')) {
    final stripped = File(path.substring(3));
    if (stripped.existsSync()) return stripped;
  } else {
    final parented = File('../$path');
    if (parented.existsSync()) return parented;
  }
  return file;
}

void main() {
  group('FastCDC 4KB Fine-Grained Profile', () {
    test('Empty data produces zero boundaries and chunks', () {
      final boundaries = FastCDC.computeBoundaries4k(Uint8List(0));
      final chunks = FastCDC.chunkBytes4k(Uint8List(0));
      expect(boundaries, isEmpty);
      expect(chunks, isEmpty);
    });

    test(
      'Chunk boundaries cover input buffer continuously with 0 gaps/overlaps',
      () {
        final data = _generateTestData(128 * 1024);
        final boundaries = FastCDC.computeBoundaries4k(data);
        expect(boundaries, isNotEmpty);

        int covered = 0;
        for (final b in boundaries) {
          expect(b.$1, equals(covered));
          expect(b.$2, greaterThanOrEqualTo(b.$1));
          final chunkSize = b.$2 - b.$1 + 1;

          // Except for the final boundary, chunk sizes should respect minSize
          if (b != boundaries.last) {
            expect(chunkSize, greaterThanOrEqualTo(FastCDC.fastCdc4kMinSize));
            expect(chunkSize, lessThanOrEqualTo(FastCDC.fastCdc4kMaxSize));
          }
          covered = b.$2 + 1;
        }
        expect(covered, equals(data.length));
      },
    );

    test('4KB profile yields higher chunk granularity than 64KB profile', () {
      final data = _generateTestData(512 * 1024);
      final chunks4k = FastCDC.chunkBytes4k(data);
      final chunks64k = FastCDC.chunkBytes64k(data);

      expect(chunks4k.length, greaterThan(chunks64k.length));
      final avg4k = data.length / chunks4k.length;
      final avg64k = data.length / chunks64k.length;

      expect(avg4k, lessThan(8192));
      expect(avg64k, greaterThan(avg4k));
    });

    test(
      'Parallel 4KB chunking produces bit-identical results to sequential',
      () async {
        final data = _generateTestData(256 * 1024);
        final tempDir = Directory.systemTemp.createTempSync('fastcdc4k_test_');
        final file = File(p.join(tempDir.path, 'data.bin'))
          ..writeAsBytesSync(data);

        final syncChunks = FastCDC.chunkBytes4k(data);
        final parChunks = await FastCDC.chunkFileParallel4k(
          file.path,
          cores: 4,
        );

        expect(parChunks.length, equals(syncChunks.length));
        for (int i = 0; i < syncChunks.length; i++) {
          expect(parChunks[i].hexHash, equals(syncChunks[i].hexHash));
          expect(parChunks[i].size, equals(syncChunks[i].size));
        }

        tempDir.deleteSync(recursive: true);
      },
    );

    test(
      'FastCDC 4KB resynchronizes after localized single-byte insertion',
      () {
        final baseData = _generateTestData(200000);
        final v1 = Uint8List.fromList(baseData);

        final v2List = List<int>.from(baseData)..insert(100000, 0xEE);
        final v2 = Uint8List.fromList(v2List);

        final v1Chunks = FastCDC.chunkBytes4k(v1);
        final v2Chunks = FastCDC.chunkBytes4k(v2);

        final v1HashSet = v1Chunks.map((c) => c.hexHash).toSet();
        int hits = 0;
        for (final c in v2Chunks) {
          if (v1HashSet.contains(c.hexHash)) hits++;
        }

        // At least 90% of chunks should be shared despite byte shift
        final hitRate = hits / v2Chunks.length;
        expect(hitRate, greaterThan(0.90));
      },
    );
  });

  group('Exact MSF 4KB Physical Page Slicing', () {
    test('Empty data yields empty MSF chunks', () {
      final boundaries = FastCDC.computeMsfPageBoundaries(Uint8List(0));
      final chunks = FastCDC.chunkMsfPages(Uint8List(0));
      expect(boundaries, isEmpty);
      expect(chunks, isEmpty);
    });

    test('Slices uniform data into exact 4096-byte blocks', () {
      const numBlocks = 10;
      const dataSize = numBlocks * 4096 + 123; // 10 full blocks + 1 tail
      final data = Uint8List(dataSize);

      final boundaries = FastCDC.computeMsfPageBoundaries(data);
      expect(boundaries.length, equals(numBlocks + 1));

      for (int i = 0; i < numBlocks; i++) {
        expect(boundaries[i].$1, equals(i * 4096));
        expect(boundaries[i].$2, equals((i + 1) * 4096 - 1));
      }
      expect(boundaries.last.$1, equals(numBlocks * 4096));
      expect(boundaries.last.$2, equals(dataSize - 1));
    });

    test(
      'Correctly parses MSF 7.0 superblock and applies header block size',
      () {
        final synthPdb = _createSyntheticMsfPdb(numPages: 16, pageSize: 4096);
        final chunks = FastCDC.chunkMsfPages(synthPdb);

        expect(chunks.length, equals(16));
        for (final c in chunks) {
          expect(c.size, equals(4096));
          expect(c.hexHash, startsWith('xxh128:'));
        }
      },
    );

    test(
      'Parallel MSF chunking produces bit-identical results to sequential',
      () async {
        final synthPdb = _createSyntheticMsfPdb(numPages: 32, pageSize: 4096);
        final tempDir = Directory.systemTemp.createTempSync('msf_par_test_');
        final file = File(p.join(tempDir.path, 'sample.pdb'))
          ..writeAsBytesSync(synthPdb);

        final syncChunks = FastCDC.chunkMsfPages(synthPdb);
        final parChunks = await FastCDC.chunkFileParallelMsf(
          file.path,
          cores: 4,
        );

        expect(parChunks.length, equals(syncChunks.length));
        for (int i = 0; i < syncChunks.length; i++) {
          expect(parChunks[i].hexHash, equals(syncChunks[i].hexHash));
          expect(parChunks[i].size, equals(syncChunks[i].size));
        }

        tempDir.deleteSync(recursive: true);
      },
    );
  });

  group('PDB 4KB vs 64KB Strategies Evaluation (3.44.8 vs 3.44.9 & Synthetic)', () {
    test('Evaluates strategies and verifies deterministic packfile roundtrip on synthetic PDB', () {
      final v1 = _createSyntheticMsfPdb(numPages: 256, pageSize: 4096);
      final v2List = List<int>.from(v1);
      // Modify 4 pages out of 256
      for (int p = 10; p < 14; p++) {
        for (int j = 0; j < 4096; j++) {
          v2List[p * 4096 + j] ^= 0x5A;
        }
      }
      final v2 = Uint8List.fromList(v2List);

      // FastCDC 64KB
      final v1_64k = FastCDC.chunkBytes64k(v1).map((c) => c.hexHash).toSet();
      final v2_64k = FastCDC.chunkBytes64k(v2);
      final hits64k = v2_64k.where((c) => v1_64k.contains(c.hexHash)).length;

      // FastCDC 4KB
      final v1_4k = FastCDC.chunkBytes4k(v1).map((c) => c.hexHash).toSet();
      final v2_4k = FastCDC.chunkBytes4k(v2);
      final hits4k = v2_4k.where((c) => v1_4k.contains(c.hexHash)).length;

      // MSF 4KB Fixed
      final v1Msf = FastCDC.chunkMsfPages(v1).map((c) => c.hexHash).toSet();
      final v2Msf = FastCDC.chunkMsfPages(v2);
      final hitsMsf = v2Msf.where((c) => v1Msf.contains(c.hexHash)).length;

      expect(hitsMsf, equals(252)); // Exactly 252 out of 256 pages untouched
      expect(hits4k, greaterThan(0));
      expect(hits64k, greaterThan(0));

      // Packfile roundtrip check on missing MSF pages
      final missingMsf = v2Msf
          .where((c) => !v1Msf.contains(c.hexHash))
          .toList();
      final writer = PackfileWriter();
      for (final m in missingMsf) {
        writer.addChunk(m.digest.toBytes(), Uint8List(m.size));
      }
      final packBytes = writer.toBytes();
      expect(packBytes.length, greaterThan(0));

      final header = PackfileReader.parseHeader(packBytes);
      expect(header.entryCount, equals(missingMsf.length));
    });

    test('Evaluates real flutter_windows.dll.pdb between 3.44.8 and 3.44.9 if present', () {
      final v1File = _resolveFile(
        '3.44.8/bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
      );
      final v2File = _resolveFile(
        '3.44.9/bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
      );

      if (!v1File.existsSync() || !v2File.existsSync()) {
        markTestSkipped('Local release PDB files not present');
        return;
      }

      final v1Bytes = v1File.readAsBytesSync();
      final v2Bytes = v2File.readAsBytesSync();

      expect(v1Bytes.length, equals(v2Bytes.length));

      // Approach 1: Monolithic Zstd L19
      expect(ZstdFfi.isAvailable, isTrue);

      // Approach 2: Raw CDC
      final v1Raw64k = FastCDC.chunkBytes64k(v1Bytes)
          .map((c) => c.hexHash)
          .toSet();
      final v2Raw64k = FastCDC.chunkBytes64k(v2Bytes);
      final hitsRaw64k = v2Raw64k
          .where((c) => v1Raw64k.contains(c.hexHash))
          .length;
      expect(hitsRaw64k, greaterThan(0));

      final v1Raw4k = FastCDC.chunkBytes4k(v1Bytes)
          .map((c) => c.hexHash)
          .toSet();
      final v2Raw4k = FastCDC.chunkBytes4k(v2Bytes);
      final hitsRaw4k = v2Raw4k
          .where((c) => v1Raw4k.contains(c.hexHash))
          .length;
      expect(hitsRaw4k, greaterThan(hitsRaw64k));

      final v1RawMsf = FastCDC.chunkMsfPages(v1Bytes)
          .map((c) => c.hexHash)
          .toSet();
      final v2RawMsf = FastCDC.chunkMsfPages(v2Bytes);
      final hitsRawMsf = v2RawMsf
          .where((c) => v1RawMsf.contains(c.hexHash))
          .length;
      expect(hitsRawMsf, greaterThan(0));

      // Approach 3: Zucchini PDB normalization
      final v1Split = ZucchiniRunner.splitBytes(v1Bytes);
      final v2Split = ZucchiniRunner.splitBytes(v2Bytes);
      expect(v1Split.success, isTrue);
      expect(v2Split.success, isTrue);
      expect(v1Split.skeletonBytes, isNotNull);
      expect(v2Split.skeletonBytes, isNotNull);
      expect(v2Split.refsBytes, isNotNull);

      // Reconstruct V2 from skeleton + refs
      final recon = ZucchiniRunner.mergeBytes(
        v2Split.skeletonBytes!,
        v2Split.refsBytes!,
      );
      expect(recon.success, isTrue);
      expect(recon.outputBytes, equals(v2Bytes));

      // Dedup on Zucchini skeleton
      final v1Skel4k = FastCDC.chunkBytes4k(v1Split.skeletonBytes!)
          .map((c) => c.hexHash)
          .toSet();
      final v2Skel4k = FastCDC.chunkBytes4k(v2Split.skeletonBytes!);
      final hitsSkel4k = v2Skel4k
          .where((c) => v1Skel4k.contains(c.hexHash))
          .length;
      expect(hitsSkel4k, greaterThan(hitsRaw4k));
    });
  });
}
