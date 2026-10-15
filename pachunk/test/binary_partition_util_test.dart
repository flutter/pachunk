// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/assemble_worker_pool.dart';
import 'package:pachunk/common/binary_partition_util.dart';
import 'package:pachunk/common/ingest_worker_pool.dart';
import 'package:pachunk/common/worker_pool.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/ffi/posix_ffi.dart';
import 'package:test/test.dart';

void main() {
  group('BinaryPartitionUtil Unit Tests', () {
    test('1. Detects ELF magic correctly', () {
      final elfHeader = Uint8List.fromList([
        0x7F,
        0x45,
        0x4C,
        0x46,
        2,
        1,
        1,
        0,
      ]);
      expect(BinaryPartitionUtil.isElf(elfHeader), isTrue);
      expect(BinaryPartitionUtil.isMacho(elfHeader), isFalse);

      final nonElf = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04]);
      expect(BinaryPartitionUtil.isElf(nonElf), isFalse);
    });

    test(
      '2. Detects Mach-O magic correctly and rejects Java .class 0xCAFEBABE',
      () {
        final macho64Le = Uint8List(32);
        ByteData.sublistView(macho64Le).setUint32(0, 0xFEEDFACF, Endian.little);
        expect(BinaryPartitionUtil.isMacho(macho64Le), isTrue);
        expect(BinaryPartitionUtil.isElf(macho64Le), isFalse);

        // Valid Universal Mach-O Fat Binary (0xCAFEBABE BE, nfat_arch = 2, CPU_TYPE_ARM64, align = 14)
        final machoFatBe = Uint8List(32);
        final fatBd = ByteData.sublistView(machoFatBe);
        fatBd.setUint32(0, 0xCAFEBABE, Endian.big);
        fatBd.setUint32(4, 2, Endian.big); // nfat_arch = 2
        fatBd.setUint32(8, 0x0100000C, Endian.big); // CPU_TYPE_ARM64
        fatBd.setUint32(12, 0, Endian.big); // cpusubtype
        fatBd.setUint32(16, 16384, Endian.big); // offset
        fatBd.setUint32(20, 65536, Endian.big); // size
        fatBd.setUint32(24, 14, Endian.big); // align = 14 (2^14)
        expect(BinaryPartitionUtil.isMacho(machoFatBe), isTrue);

        // Java .class file (0xCAFEBABE BE, minor = 0, major = 65) must be rejected
        final javaClass = Uint8List(32);
        final javaBd = ByteData.sublistView(javaClass);
        javaBd.setUint32(0, 0xCAFEBABE, Endian.big);
        javaBd.setUint16(4, 0, Endian.big);
        javaBd.setUint16(6, 65, Endian.big);
        expect(BinaryPartitionUtil.isMacho(javaClass), isFalse);

        // Synthetic 0xCAFEBABE with small int (e.g., 2) at offset 4..8 but invalid cputype (0x99999999) must be rejected
        final fakeFat = Uint8List(32);
        final fakeBd = ByteData.sublistView(fakeFat);
        fakeBd.setUint32(0, 0xCAFEBABE, Endian.big);
        fakeBd.setUint32(4, 2, Endian.big);
        fakeBd.setUint32(8, 0x99999999, Endian.big);
        expect(BinaryPartitionUtil.isMacho(fakeFat), isFalse);
      },
    );

    test('5. Multi-threaded WorkerPool processes large synthetic ELF binary in parallel', () async {
      final tempDir = Directory.systemTemp.createTempSync('large_elf_test_');
      // Create 52 MB synthetic ELF binary off-heap to trigger >50 MB partition threshold
      final size = 52 * 1024 * 1024;
      final elfBuf = OffHeapBuffer(size);
      try {
        final elfFile = File('${tempDir.path}/libflutter.so');
        final elfBytes = elfBuf.asTypedList();
        elfBytes.fillRange(0, size, 0);
        final bd = ByteData.sublistView(elfBytes);

        // ELF64 x86-64 Header
        elfBytes[0] = 0x7F;
        elfBytes[1] = 0x45;
        elfBytes[2] = 0x4C;
        elfBytes[3] = 0x46;
        elfBytes[4] = 2; // 64-bit (ELFCLASS64)
        elfBytes[5] = 1; // LE (ELFDATA2LSB)
        elfBytes[6] = 1; // EV_CURRENT

        final shOff = 128;
        final shEntSize = 64;
        final shNum = 3;
        final shStrNdx = 1;

        bd.setUint16(16, 3, Endian.little); // ET_DYN
        bd.setUint16(18, 62, Endian.little); // EM_X86_64
        bd.setUint32(20, 1, Endian.little); // EV_CURRENT
        bd.setUint64(40, shOff, Endian.little);
        bd.setUint16(52, 64, Endian.little); // e_ehsize = 64
        bd.setUint16(58, shEntSize, Endian.little);
        bd.setUint16(60, shNum, Endian.little);
        bd.setUint16(62, shStrNdx, Endian.little);

        final strtabOffset = 512;
        final strtabBytes = utf8.encode('\x00.shstrtab\x00.text\x00');
        elfBytes.setRange(
          strtabOffset,
          strtabOffset + strtabBytes.length,
          strtabBytes,
        );

        final sec1Offset = shOff + 1 * shEntSize;
        bd.setUint32(sec1Offset, 1, Endian.little);
        bd.setUint32(sec1Offset + 4, 3, Endian.little);
        bd.setUint64(sec1Offset + 24, strtabOffset, Endian.little);
        bd.setUint64(sec1Offset + 32, strtabBytes.length, Endian.little);

        // .text section covering 50 MB
        final sec2Offset = shOff + 2 * shEntSize;
        bd.setUint32(sec2Offset, 11, Endian.little);
        bd.setUint32(sec2Offset + 4, 1, Endian.little); // SHT_PROGBITS
        bd.setUint64(
          sec2Offset + 8,
          6,
          Endian.little,
        ); // SHF_ALLOC | SHF_EXECINSTR
        bd.setUint64(sec2Offset + 16, 4096, Endian.little); // sh_addr
        bd.setUint64(sec2Offset + 24, 4096, Endian.little); // sh_offset
        bd.setUint64(sec2Offset + 32, 50 * 1024 * 1024, Endian.little);

        // Fill with non-zero repeated data and valid x86-64 CALL rel32 instructions
        for (int i = 4096; i < 4096 + 1024 * 1024; i++) {
          elfBytes[i] = (i ^ 0x5A) & 0xFF;
        }
        elfBytes[4096 + 64] = 0xE8;
        bd.setInt32(4096 + 65, 128, Endian.little);

        elfFile.writeAsBytesSync(elfBytes);
        elfBuf.free();

        final pool = WorkerPool(concurrency: 4);
        final jobs = [
          FileIngestJob(
            fileIndex: 0,
            relativePath: 'lib/libflutter.so',
            filePath: elfFile.path,
            cdnBaseUrl: 'https://cdn.example.com',
            version: '3.44.9',
            zstdLevel: 9,
            deflateLevel: 9,
            recordTrace: false,
          ),
        ];

        final results = await pool.processFilesParallel(jobs);

        expect(results.length, equals(1));
        final res = results.first;
        expect(res.relativePath, equals('lib/libflutter.so'));
        expect(res.originalFileSize, equals(size));
        expect(res.artifacts.length, equals(1));

        final artifact = res.artifacts.first;
        expect(artifact.routingType, equals('normalized_cdc'));
        expect(artifact.engineName, contains('zucchini-elf'));
        expect(artifact.chunks, isNotNull);
        expect(artifact.chunks!.length, greaterThan(0));
        expect(artifact.skeletonSize, equals(size));
        expect(artifact.skeletonHash, isNotEmpty);
      } finally {
        if (!elfBuf.isFreed) {
          elfBuf.free();
        }
        tempDir.deleteSync(recursive: true);
        PosixFfi.trimNativeHeap(0);
      }
    });

    test('6. Detects PE / Windows binary magic correctly', () {
      final peBytes = Uint8List(512);
      // 'MZ' at 0
      peBytes[0] = 0x4D;
      peBytes[1] = 0x5A;
      // e_lfanew at 0x3C -> 128
      final bd = ByteData.sublistView(peBytes);
      bd.setUint32(0x3C, 128, Endian.little);
      // 'PE\0\0' at 128
      peBytes[128] = 0x50;
      peBytes[129] = 0x45;
      peBytes[130] = 0x00;
      peBytes[131] = 0x00;

      expect(BinaryPartitionUtil.isPe(peBytes), isTrue);
      expect(BinaryPartitionUtil.isElf(peBytes), isFalse);
      expect(BinaryPartitionUtil.isMacho(peBytes), isFalse);

      final nonPe = Uint8List.fromList([0x4D, 0x5A, 0x00, 0x00]);
      expect(BinaryPartitionUtil.isPe(nonPe), isFalse);
    });

    test('8. WorkerPool parallel section ingestion and client assembly for large binary (>50MB)', () async {
      final totalSize = 52 * 1024 * 1024; // 52 MB
      final elfBuf = OffHeapBuffer(totalSize);
      final tempDir = Directory.systemTemp.createTempSync('large_bin_test_');
      try {
        final elfBytes = elfBuf.asTypedList();
        elfBytes.fillRange(0, totalSize, 0);
        final bd = ByteData.sublistView(elfBytes);

        // ELF64 x86-64 header
        elfBytes[0] = 0x7F;
        elfBytes[1] = 0x45; // 'E'
        elfBytes[2] = 0x4C; // 'L'
        elfBytes[3] = 0x46; // 'F'
        elfBytes[4] = 2; // ELFCLASS64
        elfBytes[5] = 1; // ELFDATA2LSB
        elfBytes[6] = 1; // EV_CURRENT

        final shOff = 128;
        final shEntSize = 64;
        final shNum = 4;
        final shStrNdx = 1;

        bd.setUint16(16, 3, Endian.little); // ET_DYN
        bd.setUint16(18, 62, Endian.little); // EM_X86_64
        bd.setUint32(20, 1, Endian.little); // EV_CURRENT
        bd.setUint64(40, shOff, Endian.little);
        bd.setUint16(52, 64, Endian.little); // e_ehsize = 64
        bd.setUint16(58, shEntSize, Endian.little);
        bd.setUint16(60, shNum, Endian.little);
        bd.setUint16(62, shStrNdx, Endian.little);

        final strtabOffset = 1024;
        final strtabBytes = utf8.encode(
          '\x00.shstrtab\x00.text\x00.rodata\x00',
        );
        elfBytes.setRange(
          strtabOffset,
          strtabOffset + strtabBytes.length,
          strtabBytes,
        );

        // Section 1: .shstrtab
        final sec1Offset = shOff + 1 * shEntSize;
        bd.setUint32(sec1Offset, 1, Endian.little);
        bd.setUint32(sec1Offset + 4, 3, Endian.little);
        bd.setUint64(sec1Offset + 24, strtabOffset, Endian.little);
        bd.setUint64(sec1Offset + 32, strtabBytes.length, Endian.little);

        // Section 2: .text at offset 4096, size 30MB
        final sec2Offset = shOff + 2 * shEntSize;
        bd.setUint32(sec2Offset, 11, Endian.little);
        bd.setUint32(sec2Offset + 4, 1, Endian.little);
        bd.setUint64(
          sec2Offset + 8,
          6,
          Endian.little,
        ); // SHF_ALLOC | SHF_EXECINSTR
        bd.setUint64(sec2Offset + 16, 4096, Endian.little); // sh_addr
        bd.setUint64(sec2Offset + 24, 4096, Endian.little);
        bd.setUint64(sec2Offset + 32, 30 * 1024 * 1024, Endian.little);

        // Section 3: .rodata at offset 30MB+4096, size 20MB
        final sec3Offset = shOff + 3 * shEntSize;
        bd.setUint32(sec3Offset, 17, Endian.little);
        bd.setUint32(sec3Offset + 4, 1, Endian.little);
        bd.setUint64(sec3Offset + 8, 2, Endian.little); // SHF_ALLOC
        bd.setUint64(
          sec3Offset + 16,
          4096 + 30 * 1024 * 1024,
          Endian.little,
        ); // sh_addr
        bd.setUint64(sec3Offset + 24, 4096 + 30 * 1024 * 1024, Endian.little);
        bd.setUint64(sec3Offset + 32, 20 * 1024 * 1024, Endian.little);

        for (int i = 4096; i < 4096 + 100000; i++) {
          elfBytes[i] = (i * 31) & 0xFF;
        }
        elfBytes[4096 + 64] = 0xE8;
        bd.setInt32(4096 + 65, 128, Endian.little);

        final expectedSha256 = WorkerPool.computeSha256(elfBytes);
        final binFile = File('${tempDir.path}/libtest.so');
        binFile.writeAsBytesSync(elfBytes);
        elfBuf.free();

        final pool = WorkerPool(concurrency: 4);
        final results = await pool.processFilesParallel([
          FileIngestJob(
            fileIndex: 0,
            filePath: binFile.path,
            relativePath: 'lib/libtest.so',
            cdnBaseUrl: 'https://cdn.example.com',
            version: '1.0.0',
          ),
        ]);

        expect(results.length, equals(1));
        final res = results.first;
        expect(res.artifacts.length, equals(1));
        final art = res.artifacts.first;
        expect(art.chunks, isNotNull);
        expect(art.chunks!.length, greaterThan(1));

        // Collect chunk map for assembly
        final chunkMap = <String, Uint8List>{};
        for (final c in art.chunks!) {
          if (c.data.isNotEmpty) {
            chunkMap[c.hashHex] = c.data;
            chunkMap['xxh128:${c.hashHex}'] = c.data;
            chunkMap['xxh3:${c.hashHex}'] = c.data;
          }
        }
        if (art.compressedRefs != null && art.refsHash != null) {
          chunkMap[art.refsHash!] = art.compressedRefs!;
          chunkMap['xxh128:${art.refsHash!}'] = art.compressedRefs!;
          chunkMap['xxh3:${art.refsHash!}'] = art.compressedRefs!;
        }

        final manifestArtifact = art.toManifestArtifact();
        final releaseManifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '1.0.0',
          totalUncompressedSize: totalSize,
          artifacts: [manifestArtifact],
        );

        final outDir = Directory('${tempDir.path}/out')
          ..createSync(recursive: true);
        final assembleResults = await pool.assembleFilesParallel(
          targetDir: outDir,
          artifactsToUpdate: [manifestArtifact],
          targetManifest: releaseManifest,
          inMemoryChunks: chunkMap,
        );

        expect(assembleResults.length, equals(1));
        expect(assembleResults.first.success, isTrue);

        final assembledFile = File('${outDir.path}/lib/libtest.so');
        expect(assembledFile.existsSync(), isTrue);
        expect(assembledFile.lengthSync(), equals(totalSize));
        final assembledBuf = OffHeapBuffer.fromFile(assembledFile);
        try {
          expect(
            WorkerPool.computeSha256(assembledBuf.asTypedList()),
            equals(expectedSha256),
          );
        } finally {
          assembledBuf.free();
        }
      } finally {
        if (!elfBuf.isFreed) {
          elfBuf.free();
        }
        tempDir.deleteSync(recursive: true);
        PosixFfi.trimNativeHeap(0);
      }
    });
  });
}
