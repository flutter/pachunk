import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';

void main() {
  group('Packfile Format (FPAC) Unit Tests', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('packfile_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('PackEntry requires 16-byte hash blob', () {
      expect(
        () => PackEntry(hashBlob: Uint8List(15), offset: 0, length: 10),
        throwsArgumentError,
      );
      expect(
        () => PackEntry(hashBlob: Uint8List(17), offset: 0, length: 10),
        throwsArgumentError,
      );
    });

    test('PackfileWriter builds valid packfile with 16-byte header, compressed TOC, and compressed chunks', () {
      final writer = PackfileWriter(version: 1);

      final chunk1 = Uint8List.fromList([1, 2, 3, 4, 5]);
      final digest1 = xxh3_128(chunk1);

      final chunk2 = Uint8List.fromList(List.generate(100, (i) => i & 0xFF));
      final digest2 = xxh3_128(chunk2);

      final chunk3 = Uint8List.fromList(
        List.generate(500, (i) => (i * 3) & 0xFF),
      );
      final digest3 = xxh3_128(chunk3);

      writer.addChunk(digest1.toBytes(), chunk1);
      writer.addChunk(digest2.toBytes(), chunk2);
      writer.addChunk(digest3.toBytes(), chunk3);

      expect(writer.count, equals(3));

      final packBytes = writer.toBytes();
      expect(packBytes.length, greaterThan(kPackHeaderFixedSize));
      expect(writer.computeTotalSize(), equals(packBytes.length));

      final header = PackfileReader.parseHeader(packBytes);
      expect(header.version, equals(1));
      expect(header.entryCount, equals(3));
      expect(header.compressedTocSize, greaterThan(0));
      expect(
        header.headerSize,
        equals(
          kPackHeaderFixedSize + header.metadataSize + header.compressedTocSize,
        ),
      );
      expect(header.entries.length, equals(3));

      // Verify Entry 1
      final e1 = header.entries[0];
      expect(e1.hashHex, equals(digest1.toHex()));
      expect(e1.hashString, equals(digest1.toString()));
      expect(e1.offset, greaterThanOrEqualTo(header.headerSize));
      expect(e1.length, greaterThan(0));
      final extracted1 = PackfileReader.extractChunk(packBytes, e1);
      expect(extracted1, equals(chunk1));

      // Verify Entry 2
      final e2 = header.entries[1];
      expect(e2.hashHex, equals(digest2.toHex()));
      expect(e2.hashString, equals(digest2.toString()));
      expect(e2.offset, equals(e1.offset + e1.length));
      expect(e2.length, greaterThan(0));
      final extracted2 = PackfileReader.extractChunk(packBytes, e2);
      expect(extracted2, equals(chunk2));

      // Verify Entry 3
      final e3 = header.entries[2];
      expect(e3.hashHex, equals(digest3.toHex()));
      expect(e3.hashString, equals(digest3.toString()));
      expect(e3.offset, equals(e2.offset + e2.length));
      expect(e3.length, greaterThan(0));
      final extracted3 = PackfileReader.extractChunk(packBytes, e3);
      expect(extracted3, equals(chunk3));

      // Lookup by string / hashHex
      expect(header.getEntry(digest2.toHex()), equals(e2));
      expect(header.getEntry(digest2.toString()), equals(e2));
      expect(header.getEntry('xxh128:${digest2.toHex()}'), equals(e2));
      expect(header.getEntryByBlob(digest2.toBytes()), equals(e2));
    });

    test('Packfile with dictionary compression: Chunk 0 is dictionary', () {
      final sampleChunks = [
        Uint8List.fromList(List.generate(1000, (i) => (i * 13) & 0xFF)),
        Uint8List.fromList(List.generate(1000, (i) => (i * 17) & 0xFF)),
      ];
      final dict = TriPathDispatcher.trainZstdDictionary(
        sampleChunks,
        maxDictSize: 1024,
      );
      expect(dict, isNotEmpty);
      final dictHash = xxh3_128(dict).toBytes();

      final writer = PackfileWriter(version: 1, dict: dict);
      for (final chunk in sampleChunks) {
        writer.addChunk(xxh3_128(chunk).toBytes(), chunk);
      }

      // 1 dictionary chunk + 2 sample chunks = 3 chunks
      expect(writer.count, equals(3));

      final packBytes = writer.toBytes();
      final header = PackfileReader.parseHeader(packBytes);
      expect(header.entryCount, equals(3));

      // Chunk 0 is the dictionary
      final e0 = header.entries[0];
      expect(e0.hashHex, equals(bytesToHex(dictHash)));
      final extractedDict = PackfileReader.extractChunk(packBytes, e0);
      expect(extractedDict, equals(dict));

      // Chunks 1 and 2 are decompressed with dict
      final e1 = header.entries[1];
      final extracted1 = PackfileReader.extractChunk(
        packBytes,
        e1,
        dict: extractedDict,
      );
      expect(extracted1, equals(sampleChunks[0]));

      final e2 = header.entries[2];
      final extracted2 = PackfileReader.extractChunk(
        packBytes,
        e2,
        dict: extractedDict,
      );
      expect(extracted2, equals(sampleChunks[1]));
    });

    test('Duplicate chunk insertion is deduplicated in PackfileWriter', () {
      final writer = PackfileWriter();
      final chunk = Uint8List.fromList([10, 20, 30]);
      final digest = xxh3_128(chunk);

      writer.addChunk(digest.toBytes(), chunk);
      writer.addChunk(digest.toBytes(), chunk);
      expect(writer.count, equals(1));
    });

    test('File-based read and write operations', () async {
      final packFile = File(p.join(tempDir.path, 'test.pack'));

      final chunkData = Uint8List.fromList([42, 43, 44, 45, 46]);
      final digest = xxh3_128(chunkData);

      await PackfileWriter.createPackfile(packFile, [
        (hashBlob: digest.toBytes(), data: chunkData),
      ]);
      expect(packFile.existsSync(), isTrue);

      // Async reader
      final header = await PackfileReader.readHeaderFromFile(packFile);
      expect(header.entryCount, equals(1));
      final entry = header.entries.first;
      expect(entry.hashHex, equals(digest.toHex()));
      expect(entry.hashString, equals(digest.toString()));

      final raf = await packFile.open(mode: FileMode.read);
      try {
        final data = await PackfileReader.readChunkFromRaf(raf, entry);
        expect(data, equals(chunkData));
      } finally {
        await raf.close();
      }

      // Sync reader
      final headerSync = PackfileReader.readHeaderFromFileSync(packFile);
      expect(headerSync.entryCount, equals(1));
      final rafSync = packFile.openSync(mode: FileMode.read);
      try {
        final dataSync = PackfileReader.readChunkFromRafSync(rafSync, entry);
        expect(dataSync, equals(chunkData));
      } finally {
        rafSync.closeSync();
      }
    });

    test('Empty packfile serializes and parses cleanly', () {
      final writer = PackfileWriter();
      final bytes = writer.toBytes();
      expect(bytes.length, equals(kPackHeaderFixedSize));

      final header = PackfileReader.parseHeader(bytes);
      expect(header.entryCount, equals(0));
      expect(header.entries, isEmpty);
    });

    test('PackfileReader validates magic and rejects corrupt headers', () {
      // Corrupt magic
      // Corrupt magic (24 bytes)
      final badMagic = Uint8List(24);
      expect(() => PackfileReader.parseHeader(badMagic), throwsFormatException);

      // Truncated header (< 24 bytes)
      final truncated = Uint8List.fromList([0x46, 0x50, 0x41]);
      expect(
        () => PackfileReader.parseHeader(truncated),
        throwsFormatException,
      );

      // TOC claims 50 compressed bytes but only 3 bytes provided (24-byte LE header)
      final missingToc = Uint8List(24 + 3);
      missingToc.setRange(0, 4, [0x46, 0x50, 0x41, 0x43]); // FPAC
      final mtBd = ByteData.sublistView(missingToc);
      mtBd.setUint32(4, 1, Endian.little); // version 1
      mtBd.setUint32(8, 1, Endian.little); // count 1
      mtBd.setUint32(12, 0, Endian.little); // metadata size 0
      mtBd.setUint32(16, 50, Endian.little); // compressed TOC size 50
      mtBd.setUint32(20, 0, Endian.little); // flags 0
      missingToc[24] = 1;
      missingToc[25] = 2;
      missingToc[26] = 3;
      expect(
        () => PackfileReader.parseHeader(missingToc),
        throwsFormatException,
      );
    });

    test(
      'Packfile with large chunk collection preserves order and extraction',
      () {
        final writer = PackfileWriter(version: 1);
        final rawChunks = <Uint8List>[];

        for (int i = 0; i < 150; i++) {
          final data = Uint8List.fromList(
            List.generate(200, (j) => (i * 31 + j) & 0xFF),
          );
          rawChunks.add(data);
          final digest = xxh3_128(data);
          writer.addChunk(digest.toBytes(), data);
        }

        expect(writer.count, equals(150));
        final packBytes = writer.toBytes();
        final header = PackfileReader.parseHeader(packBytes);

        expect(header.entryCount, equals(150));
        expect(header.entries.length, equals(150));

        for (int i = 0; i < 150; i++) {
          final entry = header.entries[i];
          final extracted = PackfileReader.extractChunk(packBytes, entry);
          expect(extracted, equals(rawChunks[i]));
        }
      },
    );

    test('PackfileWriter.writeToSync performs in-place TOC seek serialization matching computeOffsets', () {
      final packFile = File(p.join(tempDir.path, 'inplace_test.pack'));
      final writer = PackfileWriter(version: 1);

      final rawChunks = <Uint8List>[];
      for (int i = 0; i < 50; i++) {
        final data = Uint8List.fromList(
          List.generate(1024, (j) => (i * 37 + j) & 0xFF),
        );
        rawChunks.add(data);
        final digest = xxh3_128(data);
        final compressed = TriPathDispatcher.compressZstd(data);
        writer.addChunk(digest.toBytes(), null, compressedData: compressed);
      }

      expect(writer.count, equals(50));
      final computedOffsets = writer.computeOffsets();
      expect(computedOffsets.length, equals(50 * 3)); // hex, xxh128, xxh3 keys

      writer.writeToSync(packFile);
      expect(packFile.existsSync(), isTrue);

      final header = PackfileReader.readHeaderFromFileSync(packFile);
      expect(header.entryCount, equals(50));

      final raf = packFile.openSync(mode: FileMode.read);
      try {
        for (int i = 0; i < 50; i++) {
          final entry = header.entries[i];
          final computed = computedOffsets[entry.hashHex]!;
          expect(entry.offset, equals(computed.offset));
          expect(entry.length, equals(computed.length));

          final extracted = PackfileReader.readChunkFromRafSync(raf, entry);
          expect(extracted, equals(rawChunks[i]));
        }
      } finally {
        raf.closeSync();
      }
    });

    test(
      '10. PackfileWriter rejects chunks without payload and fails loudly',
      () {
        final writer = PackfileWriter();
        final dummyBlob = Uint8List(16);

        // addChunk with neither data, compressedData, nor sourceFile must throw ArgumentError
        expect(() => writer.addChunk(dummyBlob, null), throwsArgumentError);
      },
    );
  });

  group('Packfile untrusted input hardening (MEDIUM-3)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('packfile_hardening_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    /// Builds a 24-byte fixed header followed by [body].
    Uint8List buildPack({
      int entryCount = 0,
      int metadataSize = 0,
      int compressedTocSize = 0,
      List<int> body = const [],
    }) {
      final bytes = Uint8List(kPackHeaderFixedSize + body.length);
      bytes.setRange(0, 4, kPackMagic);
      ByteData.sublistView(bytes)
        ..setUint32(4, kPackfileVersion, Endian.little)
        ..setUint32(8, entryCount, Endian.little)
        ..setUint32(12, metadataSize, Endian.little)
        ..setUint32(16, compressedTocSize, Endian.little)
        ..setUint32(20, 0, Endian.little);
      bytes.setRange(kPackHeaderFixedSize, bytes.length, body);
      return bytes;
    }

    /// Builds a packfile whose single TOC entry claims [offset] / [length],
    /// followed by [payloadBytes] zero bytes of payload.
    Uint8List buildPackWithEntry(
      int offset,
      int length, {
      int payloadBytes = 0,
    }) {
      final toc = Uint8List(kPackTocEntrySize);
      ByteData.sublistView(toc)
        ..setUint64(16, offset, Endian.little)
        ..setUint64(24, length, Endian.little);
      final compressedToc = TriPathDispatcher.compressZstd(toc);
      return buildPack(
        entryCount: 1,
        compressedTocSize: compressedToc.length,
        body: [...compressedToc, ...Uint8List(payloadBytes)],
      );
    }

    File writePack(String name, Uint8List bytes) =>
        File(p.join(tempDir.path, name))..writeAsBytesSync(bytes);

    final throwsFormat = throwsA(isA<FormatException>());

    test('oversized metadataSize is rejected before allocation', () async {
      final bytes = buildPack(metadataSize: kMaxPackHeaderSectionBytes + 1);
      final file = writePack('big_meta.pack', bytes);

      expect(() => PackfileReader.parseHeader(bytes), throwsFormat);
      expect(() => PackfileReader.parseMetadataOnly(bytes), throwsFormat);
      expect(() => PackfileReader.readHeaderFromFileSync(file), throwsFormat);
      expect(PackfileReader.readHeaderFromFile(file), throwsFormat);
      expect(() => PackfileReader.readMetadataFromFileSync(file), throwsFormat);
      expect(PackfileReader.readMetadataFromFile(file), throwsFormat);
    });

    test('oversized compressedTocSize is rejected before allocation', () async {
      final bytes = buildPack(entryCount: 1, compressedTocSize: 0xFFFFFFFF);
      final file = writePack('big_toc.pack', bytes);

      expect(() => PackfileReader.parseHeader(bytes), throwsFormat);
      expect(() => PackfileReader.readHeaderFromFileSync(file), throwsFormat);
      expect(PackfileReader.readHeaderFromFile(file), throwsFormat);
    });

    test(
      'header claiming more bytes than the file length is rejected',
      () async {
        // Within the section cap, but far larger than the 34-byte file.
        final bytes = buildPack(
          entryCount: 1,
          metadataSize: 1000,
          compressedTocSize: 1000,
          body: List<int>.filled(10, 0),
        );
        final file = writePack('short.pack', bytes);

        expect(
          () => PackfileReader.readHeaderFromFileSync(file),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('requires 2024 bytes, file has 34'),
            ),
          ),
        );
        expect(PackfileReader.readHeaderFromFile(file), throwsFormat);
        expect(
          () => PackfileReader.readMetadataFromFileSync(file),
          throwsFormat,
        );
        expect(PackfileReader.readMetadataFromFile(file), throwsFormat);
      },
    );

    test('TOC entries with negative, oversized, or overflowing ranges are rejected', () {
      final cases = <String, (int, int)>{
        'negative offset (bit 63 set)': (-1, 16),
        'negative length (bit 63 set)': (0, -1),
        'length above kMaxPackChunkBytes': (0, kMaxPackChunkBytes + 1),
        'offset + length overflow': (0x7FFFFFFFFFFFFFFF, 16),
      };
      for (final MapEntry(key: name, value: (offset, length))
          in cases.entries) {
        expect(
          () => PackfileReader.parseHeader(buildPackWithEntry(offset, length)),
          throwsFormat,
          reason: name,
        );
      }
    });

    test(
      'TOC entry beyond the file length is rejected when reading from a file',
      () async {
        final bytes = buildPackWithEntry(64, 1000, payloadBytes: 100);
        // Without a known file length, the in-memory header parse accepts it.
        expect(PackfileReader.parseHeader(bytes).entries.single.length, 1000);

        final file = writePack('toc_oob.pack', bytes);
        expect(() => PackfileReader.readHeaderFromFileSync(file), throwsFormat);
        expect(PackfileReader.readHeaderFromFile(file), throwsFormat);
      },
    );

    test(
      'extractChunk and readChunkFromRaf* reject invalid entry ranges',
      () async {
        final data = Uint8List.fromList(List.generate(64, (i) => i));
        final digest = xxh3_128(data).toBytes();
        final writer = PackfileWriter()..addChunk(digest, data);
        final packBytes = writer.toBytes();
        final file = writePack('valid.pack', packBytes);

        final badEntries = <String, PackEntry>{
          'negative offset': PackEntry(hashBlob: digest, offset: -1, length: 4),
          'negative length': PackEntry(hashBlob: digest, offset: 0, length: -4),
          'oversized length': PackEntry(
            hashBlob: digest,
            offset: 0,
            length: kMaxPackChunkBytes + 1,
          ),
          'overflow': PackEntry(
            hashBlob: digest,
            offset: 0x7FFFFFFFFFFFFFFF,
            length: 16,
          ),
          'past end of file': PackEntry(
            hashBlob: digest,
            offset: packBytes.length - 2,
            length: 4,
          ),
        };

        final rafSync = file.openSync();
        final raf = await file.open();
        try {
          for (final MapEntry(key: name, value: entry) in badEntries.entries) {
            expect(
              () => PackfileReader.extractChunk(packBytes, entry),
              throwsFormat,
              reason: 'extractChunk: $name',
            );
            expect(
              () => PackfileReader.readChunkFromRafSync(rafSync, entry),
              throwsFormat,
              reason: 'readChunkFromRafSync: $name',
            );
            await expectLater(
              PackfileReader.readChunkFromRaf(raf, entry),
              throwsFormat,
              reason: 'readChunkFromRaf: $name',
            );
          }

          // A valid entry still round-trips through all three readers.
          final good = PackfileReader.parseHeader(packBytes).entries.single;
          expect(PackfileReader.extractChunk(packBytes, good), equals(data));
          expect(
            PackfileReader.readChunkFromRafSync(rafSync, good),
            equals(data),
          );
          expect(
            await PackfileReader.readChunkFromRaf(raf, good),
            equals(data),
          );
        } finally {
          rafSync.closeSync();
          await raf.close();
        }
      },
    );

    test(
      'writeToSync commits atomically, leaves no tmp file, and matches toBytes',
      () {
        final writer = PackfileWriter()..setInfoBlock({'k': 'v'});
        for (int i = 0; i < 20; i++) {
          final data = Uint8List.fromList(
            List.generate(300, (j) => (i * 11 + j) & 0xFF),
          );
          writer.addChunk(xxh3_128(data).toBytes(), data);
        }
        final expected = writer.toBytes();

        final outDir = Directory(p.join(tempDir.path, 'out'));
        final packFile = File(p.join(outDir.path, 'atomic.pack'));
        // Overwrites a stale (larger) file at the destination.
        outDir.createSync();
        packFile.writeAsBytesSync(Uint8List(expected.length * 2));

        writer.writeToSync(packFile);

        expect(packFile.readAsBytesSync(), equals(expected));
        expect(
          outDir.listSync().map((e) => p.basename(e.path)).toList(),
          equals(['atomic.pack']),
        );

        final emptyFile = File(p.join(outDir.path, 'empty.pack'));
        PackfileWriter().writeToSync(emptyFile);
        expect(emptyFile.readAsBytesSync(), equals(PackfileWriter().toBytes()));
        expect(
          outDir.listSync().map((e) => p.basename(e.path)).toSet(),
          equals({'atomic.pack', 'empty.pack'}),
        );
      },
    );

    test('writeToSync removes its tmp file when the commit fails', () {
      final data = Uint8List.fromList([1, 2, 3, 4]);
      final writer = PackfileWriter()..addChunk(xxh3_128(data).toBytes(), data);

      // A non-empty directory at the destination makes the rename fail.
      final dest = Directory(p.join(tempDir.path, 'blocked.pack'))
        ..createSync();
      File(p.join(dest.path, 'occupant')).writeAsStringSync('x');

      expect(
        () => writer.writeToSync(File(dest.path)),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        tempDir.listSync().map((e) => p.basename(e.path)).toList(),
        equals(['blocked.pack']),
      );
    });
  });
}
