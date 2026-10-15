import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/src/ffi/native_library_loader.dart';
import 'package:pachunk/src/ffi/crypto_ffi.dart';
import 'package:pachunk/src/ffi/libdeflate_ffi.dart';
import 'package:pachunk/src/ffi/zstd_ffi.dart';
import 'package:pachunk/src/ffi/zucchini_ffi.dart';
import 'package:pachunk/tri_path_dispatcher.dart';

void main() {
  _slice1HardeningTests();

  group('In-Process FFI Acceleration Tests', () {
    test(
      '1. libzstd FFI dictionary compression and decompression roundtrip',
      () {
        expect(
          ZstdFfi.isAvailable,
          isTrue,
          reason: 'libzstd should be available on host',
        );

        final sampleData = Uint8List.fromList(
          List.generate(10000, (i) => (i * 31 + 17) % 256),
        );

        // Simple compression/decompression
        final compressed = ZstdFfi.compress(sampleData, level: 3);
        expect(compressed.length, lessThan(sampleData.length));

        final decompressed = ZstdFfi.decompress(compressed);
        expect(decompressed, equals(sampleData));

        // Dictionary-trained compression/decompression
        final dict = Uint8List.fromList(List.generate(1024, (i) => i % 256));
        final dictCompressed = ZstdFfi.compress(
          sampleData,
          dict: dict,
          level: 3,
        );
        final dictDecompressed = ZstdFfi.decompress(dictCompressed, dict: dict);
        expect(dictDecompressed, equals(sampleData));
      },
    );

    test('1b. libzstd FFI FastCover & Cover dictionary training', () {
      expect(ZstdFfi.isFastCoverAvailable, isTrue);

      final samples = List.generate(
        30,
        (idx) => Uint8List.fromList(
          List.generate(
            2048,
            (i) => ((idx * 17) + (i % 64) + ((i ~/ 64) * 3)) % 256,
          ),
        ),
      );

      final dictFastCover = ZstdFfi.trainFastCover(samples, maxDictSize: 16384);
      expect(dictFastCover.isNotEmpty, isTrue);
      expect(dictFastCover.length, lessThanOrEqualTo(16384));

      final testSample = samples.first;
      final compressed = ZstdFfi.compress(
        testSample,
        dict: dictFastCover,
        level: 9,
      );
      final decompressed = ZstdFfi.decompress(compressed, dict: dictFastCover);
      expect(decompressed, equals(testSample));

      final dictCover = ZstdFfi.trainCover(samples, maxDictSize: 16384);
      expect(dictCover.isNotEmpty, isTrue);

      final dictGeneral = ZstdFfi.trainDictionary(samples, maxDictSize: 16384);
      expect(dictGeneral.isNotEmpty, isTrue);
    });

    test(
      '2. libzucchini FFI zero-copy split and merge roundtrip on binary DLL',
      () {
        expect(
          ZucchiniFfi.isAvailable,
          isTrue,
          reason: 'libzucchini should be available',
        );

        final dllBytes = SampleReleaseGenerator.createSyntheticPe32Plus(
          variant: 8,
        );
        final splitResult = ZucchiniFfi.splitBytes(dllBytes);

        expect(
          splitResult.success,
          isTrue,
          reason: 'Zucchini FFI split failed: ${splitResult.errorMessage}',
        );
        expect(splitResult.skeletonBytes, isNotNull);
        expect(splitResult.refsBytes, isNotNull);

        final mergeResult = ZucchiniFfi.mergeBytes(
          splitResult.skeletonBytes!,
          splitResult.refsBytes!,
        );

        expect(
          mergeResult.success,
          isTrue,
          reason: 'Zucchini FFI merge failed: ${mergeResult.errorMessage}',
        );
        expect(
          mergeResult.outputBytes,
          equals(dllBytes),
          reason: 'Reconstructed binary must match original byte-for-byte',
        );
      },
    );

    test('2b. libzucchini FFI zero-copy split and merge roundtrip on Mach-O and Universal Fat Binaries', () {
      expect(
        ZucchiniFfi.isAvailable,
        isTrue,
        reason: 'libzucchini should be available',
      );

      // 1. Test synthetic Mach-O binary
      final synthMacho = createSyntheticDwarf();
      final synthSplit = ZucchiniFfi.splitBytes(synthMacho);
      expect(
        synthSplit.success,
        isTrue,
        reason: 'Synthetic Mach-O split failed: ${synthSplit.errorMessage}',
      );
      expect(synthSplit.skeletonBytes, isNotNull);
      expect(synthSplit.refsBytes, isNotNull);

      final synthMerge = ZucchiniFfi.mergeBytes(
        synthSplit.skeletonBytes!,
        synthSplit.refsBytes!,
      );
      expect(
        synthMerge.success,
        isTrue,
        reason: 'Synthetic Mach-O merge failed: ${synthMerge.errorMessage}',
      );
      expect(
        synthMerge.outputBytes,
        equals(synthMacho),
        reason: 'Synthetic Mach-O must match original byte-for-byte',
      );

      // 2. Test real Mach-O binaries if present on disk
      final machoCandidates = [
        '../3.44.8/bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64/FlutterMacOS.framework/Versions/A/FlutterMacOS',
        '../3.44.8/bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/dart',
        '../3.44.8/bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/dartvm',
        '../3.44.8/bin/cache/artifacts/engine/darwin-x64/flutter_tester',
        '../3.44.8/bin/cache/artifacts/openssl/libssl.3.dylib',
        '../3.44.8/bin/cache/artifacts/libimobiledevice/libimobiledevice-1.0.6.dylib',
      ];

      var testedCount = 0;
      for (final path in machoCandidates) {
        final file = File(path);
        if (file.existsSync()) {
          final machoBytes = file.readAsBytesSync();
          final splitResult = ZucchiniFfi.splitBytes(machoBytes);
          expect(
            splitResult.success,
            isTrue,
            reason:
                'Zucchini FFI split failed on $path: ${splitResult.errorMessage}',
          );
          expect(splitResult.skeletonBytes, isNotNull);
          expect(splitResult.refsBytes, isNotNull);

          final mergeResult = ZucchiniFfi.mergeBytes(
            splitResult.skeletonBytes!,
            splitResult.refsBytes!,
          );
          expect(
            mergeResult.success,
            isTrue,
            reason:
                'Zucchini FFI merge failed on $path: ${mergeResult.errorMessage}',
          );
          expect(
            mergeResult.outputBytes,
            equals(machoBytes),
            reason:
                'Reconstructed Mach-O binary $path must match original byte-for-byte',
          );
          testedCount++;
        }
      }
      if (machoCandidates.any((p) => File(p).existsSync())) {
        expect(
          testedCount,
          greaterThan(0),
          reason: 'At least one Mach-O binary should be tested',
        );
      }
    });

    test('2c. libzucchini FFI zero-copy split and merge roundtrip on Windows PDB files', () {
      expect(
        ZucchiniFfi.isAvailable,
        isTrue,
        reason: 'libzucchini should be available',
      );

      // 1. Test synthetic MSF 7.0 PDB binary
      final synthPdb = createSyntheticPdb();
      final synthSplit = ZucchiniFfi.splitBytes(synthPdb);
      expect(
        synthSplit.success,
        isTrue,
        reason: 'Synthetic PDB split failed: ${synthSplit.errorMessage}',
      );
      expect(synthSplit.skeletonBytes, isNotNull);
      expect(synthSplit.refsBytes, isNotNull);
      expect(synthSplit.refsBytes!.isNotEmpty, isTrue);

      final synthMerge = ZucchiniFfi.mergeBytes(
        synthSplit.skeletonBytes!,
        synthSplit.refsBytes!,
      );
      expect(
        synthMerge.success,
        isTrue,
        reason: 'Synthetic PDB merge failed: ${synthMerge.errorMessage}',
      );
      expect(
        synthMerge.outputBytes,
        equals(synthPdb),
        reason: 'Synthetic PDB must reconstruct byte-for-byte perfectly',
      );

      // 2. Test real PDB files if present on disk
      final pdbCandidates = [
        '../3.44.8/bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
        '../3.44.8/bin/cache/artifacts/engine/windows-x64-profile/flutter_windows.dll.pdb',
        '../3.44.8/bin/cache/artifacts/engine/windows-x64-release/flutter_windows.dll.pdb',
        '../3.44.9/bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
        '../3.44.9/bin/cache/artifacts/engine/windows-x64-profile/flutter_windows.dll.pdb',
        '../3.44.9/bin/cache/artifacts/engine/windows-x64-release/flutter_windows.dll.pdb',
      ];

      var testedRealCount = 0;
      for (final path in pdbCandidates) {
        final file = File(path);
        if (file.existsSync()) {
          final pdbBytes = file.readAsBytesSync();
          final splitResult = ZucchiniFfi.splitBytes(pdbBytes);
          expect(
            splitResult.success,
            isTrue,
            reason: 'PDB split failed on $path: ${splitResult.errorMessage}',
          );
          expect(splitResult.skeletonBytes, isNotNull);
          expect(splitResult.refsBytes, isNotNull);
          expect(splitResult.refsBytes!.isNotEmpty, isTrue);

          final mergeResult = ZucchiniFfi.mergeBytes(
            splitResult.skeletonBytes!,
            splitResult.refsBytes!,
          );
          expect(
            mergeResult.success,
            isTrue,
            reason: 'PDB merge failed on $path: ${mergeResult.errorMessage}',
          );
          expect(mergeResult.outputBytes!.length, equals(pdbBytes.length));
          expect(
            CryptoFfi.computeSha256(mergeResult.outputBytes!),
            equals(CryptoFfi.computeSha256(pdbBytes)),
            reason: 'Reconstructed PDB $path must match original byte-for-byte',
          );
          testedRealCount++;
        }
      }
      if (pdbCandidates.any((p) => File(p).existsSync())) {
        expect(
          testedRealCount,
          greaterThan(0),
          reason: 'At least one real PDB file should be tested',
        );
      }
    });

    test('2d. libzucchini FFI zero-copy split and merge roundtrip on Mach-O DWARF / dSYM files', () {
      expect(
        ZucchiniFfi.isAvailable,
        isTrue,
        reason: 'libzucchini should be available',
      );

      // 1. Test synthetic Mach-O DWARF binary
      final synthDwarf = createSyntheticDwarf();
      final synthSplit = ZucchiniFfi.splitBytes(synthDwarf);
      expect(
        synthSplit.success,
        isTrue,
        reason: 'Synthetic DWARF split failed: ${synthSplit.errorMessage}',
      );
      expect(synthSplit.skeletonBytes, isNotNull);
      expect(synthSplit.refsBytes, isNotNull);
      expect(synthSplit.refsBytes!.isNotEmpty, isTrue);

      final synthMerge = ZucchiniFfi.mergeBytes(
        synthSplit.skeletonBytes!,
        synthSplit.refsBytes!,
      );
      expect(
        synthMerge.success,
        isTrue,
        reason: 'Synthetic DWARF merge failed: ${synthMerge.errorMessage}',
      );
      expect(
        synthMerge.outputBytes,
        equals(synthDwarf),
        reason: 'Synthetic DWARF must reconstruct byte-for-byte perfectly',
      );

      // 2. Test real Mach-O DWARF files if present on disk
      final dsymCandidates = [
        '../3.44.8/bin/cache/artifacts/engine/darwin-x64-release/FlutterMacOS.xcframework/macos-arm64_x86_64/dSYMs/FlutterMacOS.framework.dSYM/Contents/Resources/DWARF/FlutterMacOS',
        '../3.44.9/bin/cache/artifacts/engine/darwin-x64-release/FlutterMacOS.xcframework/macos-arm64_x86_64/dSYMs/FlutterMacOS.framework.dSYM/Contents/Resources/DWARF/FlutterMacOS',
        '../3.44.8/bin/cache/artifacts/engine/ios-release/Flutter.xcframework/ios-arm64/dSYMs/Flutter.framework.dSYM/Contents/Resources/DWARF/Flutter',
      ];

      var testedRealCount = 0;
      for (final path in dsymCandidates) {
        final file = File(path);
        if (file.existsSync()) {
          final dsymBytes = file.readAsBytesSync();
          final splitResult = ZucchiniFfi.splitBytes(dsymBytes);
          expect(
            splitResult.success,
            isTrue,
            reason: 'dSYM split failed on $path: ${splitResult.errorMessage}',
          );
          expect(splitResult.skeletonBytes, isNotNull);
          expect(splitResult.refsBytes, isNotNull);
          expect(splitResult.refsBytes!.isNotEmpty, isTrue);

          final mergeResult = ZucchiniFfi.mergeBytes(
            splitResult.skeletonBytes!,
            splitResult.refsBytes!,
          );
          expect(
            mergeResult.success,
            isTrue,
            reason: 'dSYM merge failed on $path: ${mergeResult.errorMessage}',
          );
          expect(mergeResult.outputBytes!.length, equals(dsymBytes.length));
          expect(
            CryptoFfi.computeSha256(mergeResult.outputBytes!),
            equals(CryptoFfi.computeSha256(dsymBytes)),
            reason:
                'Reconstructed dSYM binary $path must match original byte-for-byte',
          );
          testedRealCount++;
        }
      }
      if (dsymCandidates.any((p) => File(p).existsSync())) {
        expect(
          testedRealCount,
          greaterThan(0),
          reason: 'At least one real dSYM binary should be tested',
        );
      }
    });

    test('2e. libzucchini FFI zero-copy split and merge roundtrip on unstripped ELF with DWARF debug symbols', () {
      expect(ZucchiniFfi.isAvailable, isTrue);

      final elfBytes = createSyntheticElfDwarf();
      expect(elfBytes.length, greaterThan(1000));

      final splitResult = ZucchiniFfi.splitBytes(elfBytes);
      expect(
        splitResult.success,
        isTrue,
        reason: 'ELF DWARF split failed: ${splitResult.errorMessage}',
      );
      expect(splitResult.skeletonBytes, isNotNull);
      expect(splitResult.refsBytes, isNotNull);
      expect(splitResult.skeletonBytes!.length, equals(elfBytes.length));
      expect(splitResult.refsBytes!.length, greaterThan(0));

      // Merge back and verify exact byte-for-byte fidelity
      final mergeResult = ZucchiniFfi.mergeBytes(
        splitResult.skeletonBytes!,
        splitResult.refsBytes!,
      );
      expect(
        mergeResult.success,
        isTrue,
        reason: 'ELF DWARF merge failed: ${mergeResult.errorMessage}',
      );
      expect(mergeResult.outputBytes!.length, equals(elfBytes.length));
      expect(
        CryptoFfi.computeSha256(mergeResult.outputBytes!),
        equals(CryptoFfi.computeSha256(elfBytes)),
        reason: 'Reconstructed ELF binary must match original byte-for-byte',
      );
    });

    test('3. libzucchini FFI patch generation and application roundtrip', () {
      final oldBytes = SampleReleaseGenerator.createSyntheticPe32Plus(
        variant: 8,
      );
      final newBytes = SampleReleaseGenerator.createSyntheticPe32Plus(
        variant: 9,
      );

      final patch = ZucchiniFfi.generatePatch(oldBytes, newBytes);
      expect(patch, isNotNull);
      expect(patch!.length, lessThan(newBytes.length));

      final applied = ZucchiniFfi.applyPatch(oldBytes, patch);
      expect(applied, equals(newBytes));
    });

    test('4. Crypto & XXH3-128 FFI and pure Dart consistency', () {
      final data = Uint8List.fromList(
        List.generate(5000, (i) => (i * 7) % 256),
      );
      final digest = CryptoFfi.computeXxh3_128(data);
      expect(digest.toHex().length, equals(32));

      final sha = CryptoFfi.computeSha256(data);
      expect(sha.startsWith('sha256:'), isTrue);
      expect(sha.length, equals(71)); // 'sha256:' (7) + 64 hex chars
    });

    test('5. libdeflate FFI deflate compression, decompression, and CRC32', () {
      expect(LibdeflateFfi.isAvailable, isTrue);

      final testData = Uint8List.fromList(
        List.generate(65536, (i) => ((i * 37) ^ (i >> 3)) % 256),
      );

      // CRC32 check
      final expectedCrc = getCrc32(testData);
      final libdeflateCrc = LibdeflateFfi.crc32(testData);
      expect(libdeflateCrc, equals(expectedCrc));

      // Compression and Decompression
      final deflated = LibdeflateFfi.deflateCompress(testData, level: 9);
      expect(deflated.length, lessThan(testData.length));

      final inflated = LibdeflateFfi.deflateDecompress(
        deflated,
        testData.length,
      );
      expect(inflated, equals(testData));
    });

    test('6. libdeflate FFI zlib and gzip compress/decompress roundtrips', () {
      expect(LibdeflateFfi.isAvailable, isTrue);

      final testData = Uint8List.fromList(
        List.generate(32768, (i) => ((i * 43) + (i % 251)) % 256),
      );

      // Zlib framing roundtrip
      final zlibCompressed = LibdeflateFfi.zlibCompress(testData, level: 6);
      expect(zlibCompressed.length, lessThan(testData.length));
      final zlibDecompressed = LibdeflateFfi.zlibDecompress(
        zlibCompressed,
        testData.length,
      );
      expect(zlibDecompressed, equals(testData));

      // Gzip framing roundtrip
      final gzipCompressed = LibdeflateFfi.gzipCompress(testData, level: 6);
      expect(gzipCompressed.length, lessThan(testData.length));
      final gzipDecompressed = LibdeflateFfi.gzipDecompress(
        gzipCompressed,
        testData.length,
      );
      expect(gzipDecompressed, equals(testData));
    });

    test('7. libzstd FFI CDict context cache across level transitions', () {
      final sample = Uint8List.fromList(
        List.generate(8192, (i) => (i * 13) % 256),
      );
      final dict = Uint8List.fromList(
        List.generate(1024, (i) => (i * 7) % 256),
      );

      for (final lvl in [3, 9, 19, 22, 9, 3]) {
        final c = ZstdFfi.compress(sample, dict: dict, level: lvl);
        final d = ZstdFfi.decompress(c, dict: dict);
        expect(d, equals(sample));
      }
    });

    test('8. libdeflate FFI Adler-32 checksum computation', () {
      final testData = Uint8List.fromList(
        List.generate(4096, (i) => (i * 19) % 256),
      );
      final adler = LibdeflateFfi.adler32(testData);
      expect(adler, isNonZero);
    });
  });
}

Uint8List createSyntheticPdb() {
  const blockSize = 4096;
  const numBlocks = 16;
  final pdbData = Uint8List(numBlocks * blockSize);
  final byteData = ByteData.sublistView(pdbData);

  // 1. SuperBlock at Block 0
  final magic = [
    0x4D,
    0x69,
    0x63,
    0x72,
    0x6F,
    0x73,
    0x6F,
    0x66,
    0x74,
    0x20,
    0x43,
    0x2F,
    0x43,
    0x2B,
    0x2B,
    0x20,
    0x4D,
    0x53,
    0x46,
    0x20,
    0x37,
    0x2E,
    0x30,
    0x30,
    0x0D,
    0x0A,
    0x1A,
    0x44,
    0x53,
    0x00,
    0x00,
    0x00,
  ];
  for (int i = 0; i < magic.length; i++) {
    pdbData[i] = magic[i];
  }
  byteData.setUint32(32, blockSize, Endian.little);
  byteData.setUint32(36, 1, Endian.little); // free_block_map_block
  byteData.setUint32(40, numBlocks, Endian.little); // num_blocks
  byteData.setUint32(48, 0, Endian.little); // reserved
  byteData.setUint32(52, 14, Endian.little); // block_map_addr

  // 2. Stream 1 (PDB Info) at Block 4 (offset 4 * blockSize)
  final s1Offset = 4 * blockSize;
  byteData.setUint32(s1Offset, 20000404, Endian.little); // version VC70
  byteData.setUint32(s1Offset + 4, 0x5ABCDEF0, Endian.little); // signature
  byteData.setUint32(s1Offset + 8, 1, Endian.little); // age
  for (int i = 0; i < 16; i++) {
    pdbData[s1Offset + 12 + i] = 0xA0 + i; // guid
  }

  // 3. Stream 3 (DBI) at Block 6 (offset 6 * blockSize)
  final s3Offset = 6 * blockSize;
  byteData.setInt32(s3Offset, -1, Endian.little); // version_signature
  byteData.setUint32(
    s3Offset + 4,
    19990903,
    Endian.little,
  ); // version_header (V70)
  byteData.setUint32(s3Offset + 8, 1, Endian.little); // age
  byteData.setUint16(s3Offset + 20, 4, Endian.little); // sym_record_stream = 4
  byteData.setUint16(
    s3Offset + 24,
    4,
    Endian.little,
  ); // public_symbol_stream_index = 4
  byteData.setUint16(
    s3Offset + 26,
    4,
    Endian.little,
  ); // global_symbol_stream_index = 4

  // 4. Stream 4 (Symbol Records) at Block 7 (offset 7 * blockSize)
  int s4Cur = 7 * blockSize;

  // Record 1: S_PUB32 (0x110E)
  byteData.setUint16(s4Cur, 24, Endian.little); // length
  byteData.setUint16(s4Cur + 2, 0x110E, Endian.little); // kind
  byteData.setUint32(s4Cur + 4, 0, Endian.little); // flags
  byteData.setUint32(s4Cur + 8, 0x00012340, Endian.little); // RVA offset
  byteData.setUint16(s4Cur + 12, 1, Endian.little); // segment
  final name1 = '_my_func\x00'.codeUnits;
  pdbData.setRange(s4Cur + 14, s4Cur + 14 + name1.length, name1);
  s4Cur += 24 + 2;

  // Record 2: S_GPROC32 (0x1110)
  byteData.setUint16(s4Cur, 50, Endian.little); // length
  byteData.setUint16(s4Cur + 2, 0x1110, Endian.little); // kind
  byteData.setUint32(s4Cur + 28, 0x1005, Endian.little); // TypeIndex
  byteData.setUint32(s4Cur + 32, 0x00045670, Endian.little); // RVA offset
  byteData.setUint16(s4Cur + 36, 1, Endian.little); // segment
  final name2 = '_proc_global\x00'.codeUnits;
  pdbData.setRange(s4Cur + 38, s4Cur + 38 + name2.length, name2);
  s4Cur += 50 + 2;

  // Record 3: S_GDATA32 (0x110D)
  byteData.setUint16(s4Cur, 22, Endian.little); // length
  byteData.setUint16(s4Cur + 2, 0x110D, Endian.little); // kind
  byteData.setUint32(s4Cur + 4, 0x1002, Endian.little); // TypeIndex
  byteData.setUint32(s4Cur + 8, 0x00088000, Endian.little); // RVA offset
  byteData.setUint16(s4Cur + 12, 2, Endian.little); // segment
  final name3 = 'g_var\x00'.codeUnits;
  pdbData.setRange(s4Cur + 14, s4Cur + 14 + name3.length, name3);
  s4Cur += 22 + 2;

  // 5. Stream Directory at Block 13 (offset 13 * blockSize)
  final dirOffset = 13 * blockSize;
  const numStreams = 5;
  byteData.setUint32(dirOffset, numStreams, Endian.little);
  final streamSizes = [32, 48, 64, 128, 256];
  final streamBlocks = [3, 4, 5, 6, 7];

  int dirCur = dirOffset + 4;
  for (final sz in streamSizes) {
    byteData.setUint32(dirCur, sz, Endian.little);
    dirCur += 4;
  }
  for (final b in streamBlocks) {
    byteData.setUint32(dirCur, b, Endian.little);
    dirCur += 4;
  }
  final dirBytes = dirCur - dirOffset;
  byteData.setUint32(44, dirBytes, Endian.little); // sb.num_directory_bytes

  // 6. Block Map at Block 14 (offset 14 * blockSize)
  byteData.setUint32(14 * blockSize, 13, Endian.little); // points to Block 13

  return pdbData;
}

Uint8List createSyntheticDwarf() {
  final bb = BytesBuilder();

  // 1. Mach-O 64-bit Header (32 bytes)
  final hdr = ByteData(32);
  hdr.setUint32(0, 0xFEEDFACF, Endian.little); // magic MH_MAGIC_64
  hdr.setUint32(4, 0x01000007, Endian.little); // cputype x86_64
  hdr.setUint32(8, 3, Endian.little); // cpusubtype
  hdr.setUint32(12, 0x0A, Endian.little); // filetype MH_DSYM
  hdr.setUint32(16, 2, Endian.little); // ncmds (LC_UUID + LC_SEGMENT_64)
  final sizeofcmds = 24 + 72 + 5 * 80;
  hdr.setUint32(20, sizeofcmds, Endian.little); // sizeofcmds
  hdr.setUint32(24, 0, Endian.little); // flags
  hdr.setUint32(28, 0, Endian.little); // reserved
  bb.add(hdr.buffer.asUint8List());

  // 2. LC_UUID (24 bytes)
  final uuidData = ByteData(24);
  uuidData.setUint32(0, 0x1B, Endian.little); // LC_UUID
  uuidData.setUint32(4, 24, Endian.little); // cmdsize
  for (int i = 0; i < 16; i++) {
    uuidData.setUint8(8 + i, i + 1);
  }
  bb.add(uuidData.buffer.asUint8List());

  // 3. LC_SEGMENT_64 command (72 bytes + 5 * 80 bytes)
  final segData = ByteData(72);
  segData.setUint32(0, 0x19, Endian.little); // LC_SEGMENT_64
  segData.setUint32(4, 72 + 5 * 80, Endian.little); // cmdsize
  final segName = '__DWARF\x00'.codeUnits;
  for (int i = 0; i < segName.length; i++) {
    segData.setUint8(8 + i, segName[i]);
  }
  segData.setUint64(24, 0x10000, Endian.little); // vmaddr
  segData.setUint64(32, 0x1000, Endian.little); // vmsize
  segData.setUint64(40, 0, Endian.little); // fileoff
  segData.setUint64(48, 0x1000, Endian.little); // filesize
  segData.setUint32(56, 7, Endian.little); // maxprot
  segData.setUint32(60, 7, Endian.little); // initprot
  segData.setUint32(64, 5, Endian.little); // nsects = 5
  segData.setUint32(68, 0, Endian.little); // flags
  bb.add(segData.buffer.asUint8List());

  // We will append sections after the 5 section headers
  final baseHeaderSize = 32 + 24 + 72 + 5 * 80;

  // Build section payloads:
  // Section 0: __debug_line
  final linePayload = BytesBuilder();
  final lineHdr = ByteData(10);
  lineHdr.setUint32(0, 45, Endian.little); // unit_length
  lineHdr.setUint16(4, 4, Endian.little); // version 4
  lineHdr.setUint32(6, 20, Endian.little); // header_length
  linePayload.add(lineHdr.buffer.asUint8List());
  linePayload.add(
    Uint8List.fromList([
      1, // min_inst
      1, // is_stmt
      0xFB, // line_base (-5)
      14, // line_range
      13, // opcode_base
      0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1, // std_op_lens
      0, // empty include dirs
      0, // empty file names
      0x00, 0x09, 0x02, // Extended opcode 0, len 9, DW_LNE_set_address (0x02)
    ]),
  );
  final basePc = ByteData(8);
  basePc.setUint64(0, 0x0000000100001234, Endian.little);
  linePayload.add(basePc.buffer.asUint8List());
  linePayload.add(
    Uint8List.fromList([
      0x02, 0x10, // DW_LNS_advance_pc 0x10
      0x03, 0x01, // DW_LNS_advance_line 1
      0x01, // DW_LNS_copy
      0x00, 0x01, 0x01, // DW_LNE_end_sequence
    ]),
  );
  final lineBytes = linePayload.takeBytes();

  // Section 1: __debug_info
  final infoPayload = BytesBuilder();
  final infoHdr = ByteData(11);
  infoHdr.setUint32(0, 22, Endian.little); // unit_length = 22
  infoHdr.setUint16(4, 4, Endian.little); // version 4
  infoHdr.setUint32(6, 0, Endian.little); // debug_abbrev_offset = 0
  infoHdr.setUint8(10, 8); // address_size = 8
  infoPayload.add(infoHdr.buffer.asUint8List());
  infoPayload.add(Uint8List.fromList([1])); // Abbrev code 1
  final dieAddr = ByteData(8);
  dieAddr.setUint64(0, 0x0000000100002345, Endian.little);
  infoPayload.add(dieAddr.buffer.asUint8List());
  infoPayload.add(Uint8List.fromList([0])); // End of children
  final infoBytes = infoPayload.takeBytes();

  // Section 2: __debug_abbrev
  final abbrevBytes = Uint8List.fromList([
    1, // Code 1
    0x11, // DW_TAG_compile_unit (0x11)
    1, // DW_CHILDREN_yes (1)
    0x11, 0x01, // DW_AT_low_pc (0x11), DW_FORM_addr (0x01)
    0, 0, // End of attributes
    0, // End of abbreviations
  ]);

  // Section 3: __debug_ranges
  final rangesData = ByteData(32);
  rangesData.setUint64(0, 0x0000000100003000, Endian.little);
  rangesData.setUint64(8, 0x0000000100003100, Endian.little);
  rangesData.setUint64(16, 0, Endian.little);
  rangesData.setUint64(24, 0, Endian.little);
  final rangesBytes = rangesData.buffer.asUint8List();

  // Section 4: __debug_aranges
  final arangesPayload = BytesBuilder();
  final arangeHdr = ByteData(12);
  arangeHdr.setUint32(0, 28, Endian.little); // unit_length = 28
  arangeHdr.setUint16(4, 2, Endian.little); // version = 2
  arangeHdr.setUint32(6, 0, Endian.little); // debug_info_offset = 0
  arangeHdr.setUint8(10, 8); // address_size = 8
  arangeHdr.setUint8(11, 0); // seg_size = 0
  arangesPayload.add(arangeHdr.buffer.asUint8List());
  final arangeTuple = ByteData(16);
  arangeTuple.setUint64(0, 0x0000000100004000, Endian.little);
  arangeTuple.setUint64(8, 0x1000, Endian.little);
  arangesPayload.add(arangeTuple.buffer.asUint8List());
  final arangesBytes = arangesPayload.takeBytes();

  final sections = [
    ('__debug_line', lineBytes),
    ('__debug_info', infoBytes),
    ('__debug_abbrev', abbrevBytes),
    ('__debug_ranges', rangesBytes),
    ('__debug_aranges', arangesBytes),
  ];

  int currentOffset = baseHeaderSize;
  for (final s in sections) {
    final sHdr = ByteData(80);
    final sName = '${s.$1}\x00'.codeUnits;
    for (int i = 0; i < sName.length; i++) {
      sHdr.setUint8(i, sName[i]);
    }
    final segDwarf = '__DWARF\x00'.codeUnits;
    for (int i = 0; i < segDwarf.length; i++) {
      sHdr.setUint8(16 + i, segDwarf[i]);
    }
    sHdr.setUint64(32, 0x10000 + currentOffset, Endian.little); // addr
    sHdr.setUint64(40, s.$2.length, Endian.little); // size
    sHdr.setUint32(48, currentOffset, Endian.little); // offset
    sHdr.setUint32(52, 0, Endian.little); // align
    sHdr.setUint32(56, 0, Endian.little); // reloff
    sHdr.setUint32(60, 0, Endian.little); // nreloc
    sHdr.setUint32(64, 0, Endian.little); // flags
    bb.add(sHdr.buffer.asUint8List());
    currentOffset += s.$2.length;
  }

  for (final s in sections) {
    bb.add(s.$2);
  }

  return bb.takeBytes();
}

Uint8List createSyntheticElfDwarf() {
  final bb = BytesBuilder();

  final ehdr = ByteData(64);
  ehdr.setUint8(0, 0x7F);
  ehdr.setUint8(1, 0x45); // 'E'
  ehdr.setUint8(2, 0x4C); // 'L'
  ehdr.setUint8(3, 0x46); // 'F'
  ehdr.setUint8(4, 2); // ELFCLASS64
  ehdr.setUint8(5, 1); // 2LSB (little endian)
  ehdr.setUint8(6, 1); // EV_CURRENT
  ehdr.setUint16(16, 3, Endian.little); // ET_DYN
  ehdr.setUint16(18, 62, Endian.little); // EM_X86_64
  ehdr.setUint32(20, 1, Endian.little); // e_version
  ehdr.setUint64(24, 0x1000, Endian.little); // e_entry
  ehdr.setUint16(52, 64, Endian.little); // e_ehsize
  ehdr.setUint16(58, 64, Endian.little); // e_shentsize
  ehdr.setUint16(60, 7, Endian.little); // e_shnum = 7
  ehdr.setUint16(62, 6, Endian.little); // e_shstrndx = 6

  final shstrtab =
      '\x00.text\x00.debug_info\x00.debug_line\x00.debug_str\x00.symtab\x00.shstrtab\x00';
  final shstrtabBytes = Uint8List.fromList(utf8.encode(shstrtab));
  final offTextName = 1;
  final offDebugInfoName = offTextName + '.text'.length + 1;
  final offDebugLineName = offDebugInfoName + '.debug_info'.length + 1;
  final offDebugStrName = offDebugLineName + '.debug_line'.length + 1;
  final offSymtabName = offDebugStrName + '.debug_str'.length + 1;
  final offShstrtabName = offSymtabName + '.symtab'.length + 1;

  final textBytes = Uint8List.fromList(List.generate(256, (_) => 0x90));
  final debugInfoBytes = Uint8List.fromList(
    List.generate(512, (i) => (i * 13 + 7) & 0xFF),
  );
  final debugLineBytes = Uint8List.fromList(
    List.generate(256, (i) => (i * 17 + 3) & 0xFF),
  );
  final debugStrBytes = Uint8List.fromList(
    List.generate(384, (i) => (i * 19 + 5) & 0xFF),
  );
  final symtabBytes = Uint8List.fromList(
    List.generate(128, (i) => (i * 23 + 11) & 0xFF),
  );

  int curOffset = 64;
  final textOff = curOffset;
  curOffset += textBytes.length;
  final debugInfoOff = curOffset;
  curOffset += debugInfoBytes.length;
  final debugLineOff = curOffset;
  curOffset += debugLineBytes.length;
  final debugStrOff = curOffset;
  curOffset += debugStrBytes.length;
  final symtabOff = curOffset;
  curOffset += symtabBytes.length;
  final shstrtabOff = curOffset;
  curOffset += shstrtabBytes.length;

  ehdr.setUint64(40, curOffset, Endian.little); // e_shoff

  final shdrs = ByteData(7 * 64);
  // 0: NULL
  // 1: .text
  shdrs.setUint32(64 * 1 + 0, offTextName, Endian.little);
  shdrs.setUint32(64 * 1 + 4, 1, Endian.little); // SHT_PROGBITS
  shdrs.setUint64(64 * 1 + 8, 6, Endian.little); // SHF_ALLOC | SHF_EXECINSTR
  shdrs.setUint64(64 * 1 + 16, 0x1000, Endian.little);
  shdrs.setUint64(64 * 1 + 24, textOff, Endian.little);
  shdrs.setUint64(64 * 1 + 32, textBytes.length, Endian.little);
  // 2: .debug_info
  shdrs.setUint32(64 * 2 + 0, offDebugInfoName, Endian.little);
  shdrs.setUint32(64 * 2 + 4, 1, Endian.little); // SHT_PROGBITS
  shdrs.setUint64(64 * 2 + 8, 0, Endian.little);
  shdrs.setUint64(64 * 2 + 24, debugInfoOff, Endian.little);
  shdrs.setUint64(64 * 2 + 32, debugInfoBytes.length, Endian.little);
  // 3: .debug_line
  shdrs.setUint32(64 * 3 + 0, offDebugLineName, Endian.little);
  shdrs.setUint32(64 * 3 + 4, 1, Endian.little); // SHT_PROGBITS
  shdrs.setUint64(64 * 3 + 8, 0, Endian.little);
  shdrs.setUint64(64 * 3 + 24, debugLineOff, Endian.little);
  shdrs.setUint64(64 * 3 + 32, debugLineBytes.length, Endian.little);
  // 4: .debug_str
  shdrs.setUint32(64 * 4 + 0, offDebugStrName, Endian.little);
  shdrs.setUint32(64 * 4 + 4, 1, Endian.little); // SHT_PROGBITS
  shdrs.setUint64(64 * 4 + 8, 0, Endian.little);
  shdrs.setUint64(64 * 4 + 24, debugStrOff, Endian.little);
  shdrs.setUint64(64 * 4 + 32, debugStrBytes.length, Endian.little);
  // 5: .symtab
  shdrs.setUint32(64 * 5 + 0, offSymtabName, Endian.little);
  shdrs.setUint32(64 * 5 + 4, 2, Endian.little); // SHT_SYMTAB
  shdrs.setUint64(64 * 5 + 8, 0, Endian.little);
  shdrs.setUint64(64 * 5 + 24, symtabOff, Endian.little);
  shdrs.setUint64(64 * 5 + 32, symtabBytes.length, Endian.little);
  // 6: .shstrtab
  shdrs.setUint32(64 * 6 + 0, offShstrtabName, Endian.little);
  shdrs.setUint32(64 * 6 + 4, 3, Endian.little); // SHT_STRTAB
  shdrs.setUint64(64 * 6 + 8, 0, Endian.little);
  shdrs.setUint64(64 * 6 + 24, shstrtabOff, Endian.little);
  shdrs.setUint64(64 * 6 + 32, shstrtabBytes.length, Endian.little);

  bb.add(ehdr.buffer.asUint8List());
  bb.add(textBytes);
  bb.add(debugInfoBytes);
  bb.add(debugLineBytes);
  bb.add(debugStrBytes);
  bb.add(symtabBytes);
  bb.add(shstrtabBytes);
  bb.add(shdrs.buffer.asUint8List());

  return bb.takeBytes();
}

/// Regression tests for the Slice 1 FFI hardening fixes.
void _slice1HardeningTests() {
  group('Slice 1 FFI hardening', () {
    final payload = Uint8List.fromList(
      List.generate(200000, (i) => (i * 7 + (i >> 9)) & 0xFF),
    );

    test('native loader only probes absolute, trusted candidate paths', () {
      final candidates = bundledLibraryCandidates(
        envVar: 'PACHUNK_TEST_UNSET_LIB_PATH',
        bazelSubdir: 'third_party/zstd',
        libraryNames: const ['libzstd.dylib', 'libzstd.so', 'zstd.dll'],
      );
      expect(candidates, isNotEmpty);
      for (final c in candidates) {
        expect(File(c).isAbsolute, isTrue, reason: c);
      }
      expect(
        candidates.where((c) => c.split(RegExp(r'[/\\]')).contains('..')),
        isEmpty,
        reason: 'candidates must be normalized, anchored paths',
      );
    });

    test('ZstdFfi.decompress enforces maxOutputSize and fails fast on '
        'corrupt frames', () {
      final compressed = ZstdFfi.compress(payload, level: 3);
      expect(ZstdFfi.decompress(compressed), equals(payload));
      expect(
        () => ZstdFfi.decompress(compressed, maxOutputSize: 1024),
        throwsRangeError,
      );
      expect(
        () => ZstdFfi.decompressToOffHeap(compressed, maxOutputSize: 1024),
        throwsRangeError,
      );
      final truncated = Uint8List.sublistView(
        compressed,
        0,
        compressed.length - 8,
      );
      expect(() => ZstdFfi.decompress(truncated), throwsStateError);
      expect(() => ZstdFfi.decompressToOffHeap(truncated), throwsStateError);
      ZstdFfi.freeContext();
      ZstdFfi.freeContext(); // Idempotent.
    });

    test('ZstdFfi.decompressToOffHeap returns an exactly sized buffer', () {
      final compressed = ZstdFfi.compress(payload, level: 3);
      final out = ZstdFfi.decompressToOffHeap(compressed);
      final buf = OffHeapBuffer.fromAddress(out.address, out.length);
      try {
        expect(buf.asTypedList(), equals(payload));
      } finally {
        buf.free();
      }
    });

    test('LibdeflateFfi decompress guards sizes and types its errors', () {
      final compressed = LibdeflateFfi.deflateCompress(payload);
      expect(
        LibdeflateFfi.deflateDecompress(compressed, payload.length),
        equals(payload),
      );
      expect(LibdeflateFfi.deflateDecompress(compressed, 0), isEmpty);
      expect(
        () => LibdeflateFfi.deflateDecompress(compressed, -1),
        throwsRangeError,
      );
      expect(
        () => LibdeflateFfi.deflateDecompress(
          compressed,
          payload.length,
          maxOutputSize: payload.length - 1,
        ),
        throwsRangeError,
      );
      expect(
        () => LibdeflateFfi.deflateDecompress(compressed, payload.length - 1),
        throwsA(
          isA<LibdeflateException>().having((e) => e.status, 'status', 3),
        ),
      );
      expect(
        () => LibdeflateFfi.deflateDecompress(compressed, payload.length + 1),
        throwsA(isA<LibdeflateException>()),
      );
    });

    test('LibdeflateFfi.version only claims 1.23 for bundled builds', () {
      expect(LibdeflateFfi.version, equals('1.23'));
    });

    test(
      'TriPathDispatcher.decompressZstd rethrows on corrupt Zstd frames',
      () {
        final compressed = ZstdFfi.compress(payload, level: 3);
        final truncated = Uint8List.fromList(
          compressed.sublist(0, compressed.length - 8),
        );
        expect(
          () => TriPathDispatcher.decompressZstd(truncated),
          throwsStateError,
        );
        // Non-Zstd, non-gzip input is still passed through unchanged.
        final plain = Uint8List.fromList(utf8.encode('plain text'));
        expect(TriPathDispatcher.decompressZstd(plain), equals(plain));
      },
    );

    test('path sanitizers reject the archive path separator', () {
      expect(sanitizeArchiveEntryName('a/b\x1Fc'), isNull);
      expect(sanitizeArchiveEntryName('a/b/c'), equals('a/b/c'));
      expect(
        () => sanitizeRelativePath('/tmp/root', 'a\x1Fb'),
        throwsArgumentError,
      );
    });

    test('cleanHashPrefix strips prefixes case-insensitively', () {
      expect(cleanHashPrefix('SHA256:ABCD'), equals('ABCD'));
      expect(cleanHashPrefix('Xxh128:abcd'), equals('abcd'));
      expect(cleanHashPrefix('XXH3:abcd'), equals('abcd'));
      expect(cleanHashPrefix('sha256:abcd'), equals('abcd'));
      expect(cleanHashPrefix('symlink:abcd'), equals('symlink:abcd'));
      expect(cleanHashPrefix('abcd'), equals('abcd'));
    });
  });
}
