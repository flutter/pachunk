import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flat_buffers/flat_buffers.dart' as fb;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:pachunk/src/ffi/libdeflate_ffi.dart';
import 'package:pachunk/src/ffi/zstd_ffi.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';

void main() {
  group('P2: Manifest SHA-256 Verification & Extensible BuildMetadataFb (FPMB / FPM2)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('p2_manifest_infoblock_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('1a. Packfile Little-Endian 24B header, flags (kPackFlagHasZdict), and BuildMetadataFb single-parser equivalence', () {
      final dictBytes = Uint8List.fromList(
        List.generate(64, (i) => (i * 7) & 0xFF),
      );
      final chunk = Uint8List.fromList(List.generate(256, (i) => i & 0xFF));
      final digest = xxh3_128(chunk);

      final customInfo = <String, String>{
        'fastcdc.version': 'fastcdc64-gear-v1',
        'fastcdc.avg_size': '32768',
        'libdeflate.version': LibdeflateFfi.version,
        'zstd.version': ZstdFfi.version,
        'hash.chunk': 'xxh3-128',
        'hash.file': 'sha256',
      };
      final sourcePkgs = [
        const SourcePackageEntry(name: 'sdk', wireBytes: 1000),
      ];

      final writer = PackfileWriter(
        version: 1,
        dict: dictBytes,
        infoBlock: customInfo,
        sourcePackages: sourcePkgs,
      );
      writer.addChunk(digest.toBytes(), chunk);

      // Verify in-memory toBytes() and computeOffsets()
      final offsets = writer.computeOffsets();
      final packBytes = writer.toBytes();
      final parsedHeader = PackfileReader.parseHeader(packBytes);

      // Header must be 24 bytes fixed header + metadataSize + compressedTocSize
      expect(kPackHeaderFixedSize, equals(24));
      final bd = ByteData.sublistView(packBytes);
      expect(
        bd.getUint32(0, Endian.little),
        equals(0x43415046),
      ); // 'FPAC' in LE
      expect(bd.getUint32(4, Endian.little), equals(1)); // version 1
      expect(
        bd.getUint32(8, Endian.little),
        equals(2),
      ); // entryCount 2 (Chunk 0 = zdict, Chunk 1 = payload)
      final metaSize = bd.getUint32(12, Endian.little);
      expect(metaSize, greaterThan(0));
      expect(parsedHeader.metadataSize, equals(metaSize));
      final tocSize = bd.getUint32(16, Endian.little);
      expect(tocSize, greaterThan(0));
      expect(parsedHeader.compressedTocSize, equals(tocSize));
      final flags = bd.getUint32(20, Endian.little);
      expect(flags, equals(kPackFlagHasZdict));
      expect(parsedHeader.hasZdict, isTrue);

      // Metadata block at 0x18 must carry 'FPMB' FlatBuffer identifier
      expect(packBytes[24 + 4], equals(0x46)); // 'F'
      expect(packBytes[24 + 5], equals(0x50)); // 'P'
      expect(packBytes[24 + 6], equals(0x4D)); // 'M'
      expect(packBytes[24 + 7], equals(0x42)); // 'B'

      // Single Parser Rule: BuildMetadataFlatBuffer decodes the exact same data
      final metaBytes = Uint8List.sublistView(packBytes, 24, 24 + metaSize);
      final decodedMeta = BuildMetadataFlatBuffer.deserialize(metaBytes);
      expect(decodedMeta.infoBlock, equals(customInfo));
      expect(decodedMeta.sourcePackages, equals(sourcePkgs));

      // Corrupting the 'FPMB' identifier must fail deserialization
      final badMetaBytes = Uint8List.fromList(metaBytes);
      badMetaBytes[4] = 0x58; // 'XPMB'
      expect(
        () => BuildMetadataFlatBuffer.deserialize(badMetaBytes),
        throwsFormatException,
      );

      expect(parsedHeader.infoBlock, equals(customInfo));
      expect(parsedHeader.sourcePackages, equals(sourcePkgs));
      expect(
        parsedHeader.entries[1].offset,
        equals(offsets[digest.toHex()]!.offset),
      );

      // Verify writeToSync() reuses layout and matches computeOffsets()
      final packFile = File(p.join(tempDir.path, 'test_metadata_le.pack'));
      writer.writeToSync(packFile);
      final fileHeader = PackfileReader.readHeaderFromFileSync(packFile);
      expect(fileHeader.hasZdict, isTrue);
      expect(fileHeader.infoBlock, equals(customInfo));
      expect(fileHeader.sourcePackages, equals(sourcePkgs));
      expect(
        fileHeader.entries[1].offset,
        equals(offsets[digest.toHex()]!.offset),
      );
    });

    test('1b. O(1) metadata inspection succeeds in memory and on disk without reading or decompressing TOC', () async {
      final chunk = Uint8List.fromList([1, 2, 3, 4]);
      final digest = xxh3_128(chunk);
      final customInfo = <String, String>{'libdeflate.version': '1.22'};
      final sourcePkgs = [
        const SourcePackageEntry(name: 'dart_sdk', wireBytes: 5000),
      ];

      final writer = PackfileWriter(
        version: 1,
        infoBlock: customInfo,
        sourcePackages: sourcePkgs,
      );
      writer.addChunk(digest.toBytes(), chunk);
      final packBytes = writer.toBytes();

      final header = PackfileReader.parseHeader(packBytes);
      expect(header.hasZdict, isFalse);
      final metaEnd = 24 + header.metadataSize;

      // Create a buffer truncated right after the metadata (zero TOC bytes)
      final truncatedBuffer = Uint8List.sublistView(packBytes, 0, metaEnd);
      final metaOnly = PackfileReader.parseMetadataOnly(truncatedBuffer);
      expect(metaOnly.infoBlock, equals(customInfo));
      expect(metaOnly.sourcePackages, equals(sourcePkgs));
      expect(metaOnly.entryCount, equals(1));
      expect(metaOnly.metadataSize, equals(header.metadataSize));

      // Create a buffer & file where the compressed TOC and payload are replaced with 0xFF garbage
      final corruptedTocBuffer = Uint8List.fromList(packBytes);
      for (var i = metaEnd; i < corruptedTocBuffer.length; i++) {
        corruptedTocBuffer[i] = 0xFF;
      }
      final corruptFile = File(p.join(tempDir.path, 'corrupt_toc.pack'))
        ..writeAsBytesSync(corruptedTocBuffer);

      // Full header parsing must fail because TOC is corrupt
      expect(
        () => PackfileReader.parseHeader(corruptedTocBuffer),
        throwsFormatException,
      );
      expect(
        () => PackfileReader.readHeaderFromFileSync(corruptFile),
        throwsFormatException,
      );

      // O(1) metadata readers in memory and on disk must succeed without touching the TOC
      final metaOnlyFromCorrupt = PackfileReader.parseMetadataOnly(
        corruptedTocBuffer,
      );
      expect(metaOnlyFromCorrupt.infoBlock, equals(customInfo));
      expect(metaOnlyFromCorrupt.sourcePackages, equals(sourcePkgs));

      final metaFromFileSync = PackfileReader.readMetadataFromFileSync(
        corruptFile,
      );
      expect(metaFromFileSync.infoBlock, equals(customInfo));
      expect(metaFromFileSync.sourcePackages, equals(sourcePkgs));

      final metaFromFileAsync = await PackfileReader.readMetadataFromFile(
        corruptFile,
      );
      expect(metaFromFileAsync.infoBlock, equals(customInfo));
      expect(metaFromFileAsync.sourcePackages, equals(sourcePkgs));
    });

    test('1c. Two-tier forward extensibility (new child tables, extended sub-tables, unknown vtable slots, and FPAC header integration)', () {
      // Tier 1: Build a raw BuildMetadataFb ('FPMB') with:
      // - Extended existing sub-table (FastCdcConfigFb with 11 slots instead of 9)
      // - Unknown scalar & string slots on root BuildMetadataFb (slots 9 & 10)
      // - Brand-new child table on root BuildMetadataFb (slot 11: FutureSigningConfigFb)
      // - Brand-new vector of tables on root BuildMetadataFb (slot 12: [FutureMirrorFb])
      final builder = fb.Builder(initialSize: 1024);

      // Slot 0: FastCdcConfigFb extended with unknown future slots 9 (uint32) & 10 (string)
      final fVerOff = builder.writeString('fastcdc64-gear-v1');
      final fFutureSubSlotOff = builder.writeString('subtable-future-ext');
      builder.startTable(11);
      builder.addOffset(0, fVerOff);
      builder.addUint64(1, 0x1337c0decafebabe);
      builder.addUint32(2, 8192);
      builder.addUint32(3, 32768);
      builder.addUint32(4, 131072);
      builder.addUint64(5, 0x0003d9c303130000);
      builder.addUint64(6, 0x0000d9c303130000);
      builder.addUint32(7, 49);
      builder.addUint32(8, 4096);
      builder.addUint32(9, 99999); // Unknown future sub-table slot 9
      builder.addOffset(
        10,
        fFutureSubSlotOff,
      ); // Unknown future sub-table slot 10
      final fastcdcOff = builder.endTable();

      // Slot 1: ZucchiniConfigFb
      final zFmtOff = builder.writeString('zucchini-lite-v2');
      builder.startTable(3);
      builder.addOffset(0, zFmtOff);
      builder.addUint32(1, 65536);
      builder.addUint32(2, 262144);
      final zucchiniOff = builder.endTable();

      // Slot 2: ZipConfigFb
      final libdefOff = builder.writeString('1.22');
      final zipSpecOff = builder.writeString(
        'PKWARE-APPNOTE-6.3.10-store-le-v1',
      );
      builder.startTable(3);
      builder.addOffset(0, libdefOff);
      builder.addUint32(1, 6);
      builder.addOffset(2, zipSpecOff);
      final zipOff = builder.endTable();

      // Slot 3: ZstdConfigFb
      final zstdVerOff = builder.writeString('1.5.7');
      builder.startTable(3);
      builder.addOffset(0, zstdVerOff);
      builder.addInt32(1, 19);
      builder.addUint32(2, 112640);
      final zstdOff = builder.endTable();

      // Slot 4: PartitionConfigFb
      builder.startTable(2);
      builder.addUint64(0, 52428800);
      builder.addUint64(1, 16777216);
      final partitionOff = builder.endTable();

      // Slots 5 & 6: chunk_hash & file_hash
      final chunkHashOff = builder.writeString('xxh3-128');
      final fileHashOff = builder.writeString('sha256');

      // Future unknown slot 10 string
      final futureSlot10Off = builder.writeString('future-vtable-slot-10');

      // Future unknown slot 11: Brand-new child table (e.g. FutureSigningConfigFb)
      final sigAlgoOff = builder.writeString('ed25519-dalek');
      final sigPubKeyOff = builder.writeListUint8(
        Uint8List.fromList(List.generate(32, (i) => i)),
      );
      builder.startTable(3);
      builder.addOffset(0, sigAlgoOff);
      builder.addOffset(1, sigPubKeyOff);
      builder.addUint64(2, 1700000000);
      final futureChildTableOff = builder.endTable();

      // Future unknown slot 12: Brand-new vector of tables (e.g. [FutureMirrorFb])
      final mirrorUrlOff = builder.writeString('https://mirror.example/v2');
      builder.startTable(2);
      builder.addOffset(0, mirrorUrlOff);
      builder.addUint32(1, 100);
      final mirrorEntryOff = builder.endTable();
      final futureTableVecOff = builder.writeList([mirrorEntryOff]);

      // Root BuildMetadataFb with 13 vtable slots (0..12), omitting slot 7 & slot 8
      builder.startTable(13);
      builder.addOffset(0, fastcdcOff);
      builder.addOffset(1, zucchiniOff);
      builder.addOffset(2, zipOff);
      builder.addOffset(3, zstdOff);
      builder.addOffset(4, partitionOff);
      builder.addOffset(5, chunkHashOff);
      builder.addOffset(6, fileHashOff);
      // Slot 7 (source_packages) & Slot 8 (entries) intentionally omitted
      builder.addUint64(9, 0x7AFEBABE12345678); // Unknown future scalar
      builder.addOffset(10, futureSlot10Off); // Unknown future string
      builder.addOffset(11, futureChildTableOff); // Unknown future child table
      builder.addOffset(
        12,
        futureTableVecOff,
      ); // Unknown future vector of tables
      final rootOff = builder.endTable();
      builder.finish(rootOff, BuildMetadataFlatBuffer.fileIdentifier);

      final futureFpmbBytes = builder.buffer;
      final decodedFromTyped = BuildMetadataFlatBuffer.deserialize(
        futureFpmbBytes,
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kFastCdcVersion],
        equals('fastcdc64-gear-v1'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kFastCdcGearSeed],
        equals('0x1337c0decafebabe'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kFastCdcMinSize],
        equals('8192'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kFastCdcAvgSize],
        equals('32768'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kFastCdcMaxSize],
        equals('131072'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kFastCdcMaskS],
        equals('0x3d9c303130000'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kFastCdcMaskL],
        equals('0xd9c303130000'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kFastCdcShift],
        equals('49'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kFastCdcPdbPageSize],
        equals('4096'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kZucchiniFormatVersion],
        equals('zucchini-lite-v2'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kZucchiniRefBlockSize],
        equals('65536'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kZucchiniRefsCdcThreshold],
        equals('262144'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kLibdeflateVersion],
        equals('1.22'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kZipCompressionLevel],
        equals('6'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kZipCanonicalSpec],
        equals('PKWARE-APPNOTE-6.3.10-store-le-v1'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kZstdVersion],
        equals('1.5.7'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kZstdChunkLevel],
        equals('19'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kZstdDictSize],
        equals('112640'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kPartitionThresholdBytes],
        equals('52428800'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kPartitionTargetSliceBytes],
        equals('16777216'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kHashChunk],
        equals('xxh3-128'),
      );
      expect(
        decodedFromTyped.infoBlock[BuildInfoBlock.kHashFile],
        equals('sha256'),
      );

      // Embed futureFpmbBytes (containing unknown child tables) directly into a real .pack header
      final rawChunk = Uint8List.fromList(
        List.generate(128, (i) => (i * 3) & 0xFF),
      );
      final chunkDigest = xxh3_128(rawChunk).toBytes();
      final compChunk = TriPathDispatcher.compressZstd(rawChunk);
      final minBase = kPackHeaderFixedSize + futureFpmbBytes.length + 128;
      final baseOffset = (minBase + 63) & ~63;

      final rawToc = Uint8List(kPackTocEntrySize);
      rawToc.setRange(0, 16, chunkDigest);
      ByteData.sublistView(rawToc)
        ..setUint64(16, baseOffset, Endian.little)
        ..setUint64(24, compChunk.length, Endian.little);
      final compToc = TriPathDispatcher.compressZstd(rawToc);

      final futurePackBytes = Uint8List(baseOffset + compChunk.length);
      futurePackBytes.setRange(0, 4, kPackMagic);
      ByteData.sublistView(futurePackBytes, 0, kPackHeaderFixedSize)
        ..setUint32(4, kPackfileVersion, Endian.little)
        ..setUint32(8, 1, Endian.little)
        ..setUint32(12, futureFpmbBytes.length, Endian.little)
        ..setUint32(16, compToc.length, Endian.little)
        ..setUint32(20, 0, Endian.little);
      futurePackBytes.setRange(
        kPackHeaderFixedSize,
        kPackHeaderFixedSize + futureFpmbBytes.length,
        futureFpmbBytes,
      );
      final tocPos = kPackHeaderFixedSize + futureFpmbBytes.length;
      futurePackBytes.setRange(tocPos, tocPos + compToc.length, compToc);
      futurePackBytes.setRange(
        baseOffset,
        baseOffset + compChunk.length,
        compChunk,
      );

      // Both O(1) metadata reader and full TOC reader must ignore the unknown child tables and extract chunks cleanly
      final futureMetaOnly = PackfileReader.parseMetadataOnly(futurePackBytes);
      expect(
        futureMetaOnly.infoBlock[BuildInfoBlock.kFastCdcVersion],
        equals('fastcdc64-gear-v1'),
      );
      expect(
        futureMetaOnly.infoBlock[BuildInfoBlock.kZstdVersion],
        equals('1.5.7'),
      );

      final futureFullHeader = PackfileReader.parseHeader(futurePackBytes);
      expect(
        futureFullHeader.infoBlock[BuildInfoBlock.kLibdeflateVersion],
        equals('1.22'),
      );
      expect(futureFullHeader.entries, hasLength(1));
      final extracted = PackfileReader.extractChunk(
        futurePackBytes,
        futureFullHeader.entries.first,
      );
      expect(extracted, equals(rawChunk));

      // Tier 2: Arbitrary future key-value pairs via entries:[InfoEntry]
      final futureInfo = <String, String>{
        'libdeflate.version': '1.22',
        'future.quantum_cdc': 'enabled',
        'future.signature_algo': 'ed25519',
      };
      final metaBytes = BuildMetadataFlatBuffer.serialize(
        infoBlock: futureInfo,
      );
      final decoded = BuildMetadataFlatBuffer.deserialize(metaBytes);
      expect(decoded.infoBlock['future.quantum_cdc'], equals('enabled'));
      expect(decoded.infoBlock['future.signature_algo'], equals('ed25519'));
      expect(decoded.infoBlock['libdeflate.version'], equals('1.22'));
    });

    test('1d. Homogeneous Little-Endian TOC with zero trailing bytes', () {
      final chunk = Uint8List.fromList(List.generate(128, (i) => i));
      final digest = xxh3_128(chunk);
      final writer = PackfileWriter(
        version: 1,
        infoBlock: {'fastcdc.min_size': '8192'},
      );
      writer.addChunk(digest.toBytes(), chunk);
      final packBytes = writer.toBytes();
      final header = PackfileReader.parseHeader(packBytes);

      final tocStart = 24 + header.metadataSize;
      final tocBytes = Uint8List.sublistView(
        packBytes,
        tocStart,
        tocStart + header.compressedTocSize,
      );
      final uncompressedToc = TriPathDispatcher.decompressZstd(tocBytes);

      // TOC is strictly N * 32 bytes (zero trailers)
      expect(uncompressedToc.length, equals(header.entryCount * 32));
      final tocBd = ByteData.sublistView(uncompressedToc);
      // Verify offset and length are read in Little-Endian
      final offsetLe = tocBd.getUint64(16, Endian.little);
      final lengthLe = tocBd.getUint64(24, Endian.little);
      expect(offsetLe, equals(header.entries.first.offset));
      expect(lengthLe, equals(header.entries.first.length));
    });

    test(
      '2. FlatBuffer FPM2 field 12 (info_block) & JSON conversion round-trip',
      () {
        final infoBlock = BuildInfoBlock.createDefault(
          zstdChunkLevel: 19,
          zipCompressionLevel: 9,
          zstdDictSize: 112640,
        );

        final manifest = ReleaseManifest(
          manifestVersion: '2.0',
          releaseId: '3.45.0',
          totalUncompressedSize: 128,
          infoBlock: infoBlock,
          artifacts: [
            ManifestArtifact(
              path: 'bin/flutter',
              routingType: 'cdc',
              finalSize: 128,
              finalHash: 'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
              chunks: [
                ManifestChunk(
                  hash: 'xxh128:0123456789abcdef0123456789abcdef',
                  size: 128,
                ),
              ],
            ),
          ],
        );

        final fbBytes = ManifestFlatBuffer.serialize(manifest);
        final deserialized = ManifestFlatBuffer.deserialize(fbBytes);
        expect(deserialized.infoBlock, equals(infoBlock));
        expect(
          deserialized.infoBlock['fastcdc.version'],
          equals('fastcdc64-gear-v1'),
        );
        expect(deserialized.infoBlock['libdeflate.version'], isNotEmpty);
        expect(deserialized.infoBlock['zstd.version'], isNotEmpty);

        // JSON round-trip
        final jsonStr = manifest.toPrettyJson();
        final fromJson = ReleaseManifest.fromJsonString(jsonStr);
        expect(fromJson.infoBlock, equals(infoBlock));
      },
    );

    test('3. CiManifestBuilder records complete build info-block and manifestSha256', () async {
      final sourceDir = Directory(p.join(tempDir.path, 'sdk_src'))
        ..createSync(recursive: true);
      File(p.join(sourceDir.path, 'bin', 'cache', 'artifact.bin'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(
          Uint8List.fromList(List.generate(20000, (i) => (i * 7) & 0xFF)),
        );

      final casPool = CasPool(Directory(p.join(tempDir.path, 'cas')));
      final builder = CiManifestBuilder(casPool: casPool);
      final manifestFile = File(p.join(tempDir.path, 'manifest_1.2.3.fb.zst'));
      final packFile = File(p.join(tempDir.path, '1.2.3.pack'));

      final result = await builder.buildManifest(
        sourceDir: sourceDir,
        version: '1.2.3',
        outputDbPath: manifestFile.path,
        outputPackPath: packFile.path,
      );

      // Verify manifestSha256 matches the emitted .fb.zst file
      final expectedSha256 = sha256
          .convert(manifestFile.readAsBytesSync())
          .toString();
      expect(result.manifestSha256, equals(expectedSha256));

      // Verify all required keys in manifest.infoBlock and packfile PINF
      const requiredKeys = [
        'fastcdc.version',
        'fastcdc.gear_seed',
        'fastcdc.min_size',
        'fastcdc.avg_size',
        'fastcdc.max_size',
        'fastcdc.mask_s',
        'fastcdc.mask_l',
        'fastcdc.shift',
        'fastcdc.pdb_page_size',
        'libdeflate.version',
        'zip.compression_level',
        'zip.canonical_spec',
        'zucchini.format_version',
        'zucchini.ref_block_size',
        'zucchini.refs_cdc_threshold',
        'partition.threshold_bytes',
        'partition.target_slice_bytes',
        'zstd.version',
        'zstd.chunk_level',
        'zstd.dict_size',
        'hash.chunk',
        'hash.file',
      ];

      final loadedManifest = ManifestConverter.load(manifestFile.path);
      final packHeader = PackfileReader.readHeaderFromFileSync(packFile);

      for (final key in requiredKeys) {
        expect(
          loadedManifest.infoBlock.containsKey(key),
          isTrue,
          reason: 'Manifest infoBlock missing required key: $key',
        );
        expect(
          packHeader.infoBlock.containsKey(key),
          isTrue,
          reason: 'Packfile PINF infoBlock missing required key: $key',
        );
        expect(
          packHeader.infoBlock[key],
          equals(loadedManifest.infoBlock[key]),
          reason:
              'Mismatch between Packfile and Manifest infoBlock for key: $key',
        );
      }
    });

    test('4. ZeroCasEngine uses FastCDC parameters and libdeflate.version from targetManifest.infoBlock', () async {
      // Create a 40 KB file that chunks differently under custom FastCDC (min=2048, avg=4096, max=16384)
      // vs default FastCDC (min=4096, avg=32768, max=262144).
      final payload = Uint8List(40 * 1024);
      int state = 0xCAFEBABE;
      for (int i = 0; i < payload.length; i++) {
        state = (state * 1664525 + 1013904223) & 0xFFFFFFFF;
        payload[i] = (state >> 16) & 0xFF;
      }

      const customMin = 2048;
      const customAvg = 4096;
      const customMax = 16384;
      const customMaskS = 0x1FFF;
      const customMaskL = 0x07FF;

      final customBoundaries = FastCDC.computeBoundaries(
        payload,
        minSize: customMin,
        avgSize: customAvg,
        maxSize: customMax,
        maskS: customMaskS,
        maskL: customMaskL,
      );
      final defaultBoundaries = FastCDC.computeBoundaries(payload);
      expect(
        customBoundaries.length,
        greaterThan(defaultBoundaries.length),
        reason: 'Custom smaller FastCDC parameters must produce more chunks than 32KB defaults',
      );

      final customChunks = <ManifestChunk>[];
      for (final b in customBoundaries) {
        final slice = Uint8List.sublistView(payload, b.$1, b.$2 + 1);
        final hex = xxh3_128(slice).toString();
        customChunks.add(ManifestChunk(hash: hex, size: slice.length));
      }

      // Install local directory with the same payload in `old_file.bin`, and upgrade to `new_file.bin`
      // without a prior sourceManifest so ZeroCasEngine must dynamically chunk `old_file.bin` using
      // targetManifest.infoBlock's FastCDC parameters!
      final installDir = Directory(p.join(tempDir.path, 'install_dir'))
        ..createSync(recursive: true);
      File(p.join(installDir.path, 'old_file.bin')).writeAsBytesSync(payload);

      // Also include an archive whose outer container finalSize/finalHash in the manifest
      // differs from local libdeflate output, with infoBlock['libdeflate.version'] = '0.99-older'
      // so ZeroCasEngine auto-enables archive mismatch tolerance.
      final jarMemberData = Uint8List.fromList(utf8.encode('class Main {}'));
      final jarBytes = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(name: 'Main.class', data: jarMemberData),
      ]);
      File(p.join(installDir.path, 'app.jar')).writeAsBytesSync(jarBytes);

      final memberDigest = xxh3_128(jarMemberData).toString();
      final targetInfoBlock = BuildInfoBlock.createDefault()
        ..addAll({
          'fastcdc.min_size': '$customMin',
          'fastcdc.avg_size': '$customAvg',
          'fastcdc.max_size': '$customMax',
          'fastcdc.mask_s': '0x${customMaskS.toRadixString(16)}',
          'fastcdc.mask_l': '0x${customMaskL.toRadixString(16)}',
          'libdeflate.version': '0.99-older-libdeflate',
        });

      final targetManifest = ReleaseManifest(
        manifestVersion: '2.0',
        releaseId: '2.0.0-custom-cdc',
        totalUncompressedSize: payload.length + jarBytes.length,
        infoBlock: targetInfoBlock,
        artifacts: [
          ManifestArtifact(
            path: 'new_file.bin',
            routingType: 'cdc',
            finalSize: payload.length,
            finalHash: 'sha256:${sha256.convert(payload)}',
            chunks: customChunks,
          ),
          ManifestArtifact(
            path: 'app.jar',
            routingType: 'archive',
            finalSize:
                jarBytes.length +
                999, // Simulated libdeflate version difference
            finalHash:
                'sha256:different_outer_zip_hash_due_to_libdeflate_upgrade',
          ),
          ManifestArtifact(
            path: encodeArchivePath('app.jar', 'Main.class'),
            routingType: 'cdc',
            finalSize: jarMemberData.length,
            finalHash: 'sha256:${sha256.convert(jarMemberData)}',
            chunks: [
              ManifestChunk(hash: memberDigest, size: jarMemberData.length),
            ],
          ),
        ],
      );

      final engine = ZeroCasEngine();
      final result = await engine.upgrade(
        targetDir: installDir,
        targetManifest: targetManifest,
        preloadedChunks: {memberDigest: jarMemberData},
      );

      expect(result.isSuccess, isTrue, reason: 'Errors: ${result.errors}');
      expect(result.downloadedChunks, equals(0));
      expect(result.localSlicesUsed, greaterThanOrEqualTo(customChunks.length));
      expect(
        File(p.join(installDir.path, 'new_file.bin')).readAsBytesSync(),
        equals(payload),
      );
    });

    test('5. PackDownloader verifies manifest_<version>.fb.zst sha256 against releases_<platform>.json', () async {
      final serverDir = Directory(p.join(tempDir.path, 'server'))
        ..createSync(recursive: true);
      final sourceDir = Directory(p.join(tempDir.path, 'source'))
        ..createSync(recursive: true);
      final clientDir = Directory(p.join(tempDir.path, 'client'))
        ..createSync(recursive: true);

      File(p.join(sourceDir.path, 'bin', 'flutter.bat'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('@echo off\n');

      final casPool = CasPool(Directory(p.join(tempDir.path, 'cas_srv')));
      final builder = CiManifestBuilder(casPool: casPool);
      final manifestPath = p.join(serverDir.path, 'manifest_3.41.5.fb.zst');
      final packPath = p.join(serverDir.path, '3.41.5.pack');

      final buildResult = await builder.buildManifest(
        sourceDir: sourceDir,
        version: '3.41.5',
        outputDbPath: manifestPath,
        outputPackPath: packPath,
      );

      final platformName = Platform.isMacOS
          ? 'macos'
          : (Platform.isWindows ? 'windows' : 'linux');
      final releasesFile = File(
        p.join(serverDir.path, 'releases_$platformName.json'),
      );

      // 5a. Write valid releases_<platform>.json with correct manifest_sha256
      releasesFile.writeAsStringSync(
        jsonEncode({
          'base_url':
              'https://storage.googleapis.com/flutter_infra_release/releases',
          'current_release': {'stable': 'hash3415'},
          'releases': [
            {
              'hash': 'hash3415',
              'channel': 'stable',
              'version': '3.41.5',
              'archive':
                  'stable/$platformName/flutter_${platformName}_3.41.5-stable.tar.xz',
              'sha256': 'archive_tar_xz_sha256_placeholder',
              'manifest_sha256': buildResult.manifestSha256,
            },
          ],
        }),
      );

      final server = await PackServer.startServer(rootDir: serverDir, port: 0);
      final downloader = PackDownloader();
      try {
        final validDest = File(p.join(clientDir.path, 'valid_manifest.fb.zst'));
        await downloader.fetchManifest(
          serverUrl: server.url,
          version: '3.41.5',
          destinationFile: validDest,
        );
        expect(validDest.existsSync(), isTrue);

        // 5b. Tamper with manifest_sha256 in releases_<platform>.json and verify fetchManifest throws
        releasesFile.writeAsStringSync(
          jsonEncode({
            'base_url':
                'https://storage.googleapis.com/flutter_infra_release/releases',
            'current_release': {'stable': 'hash3415'},
            'releases': [
              {
                'hash': 'hash3415',
                'channel': 'stable',
                'version': '3.41.5',
                'archive':
                    'stable/$platformName/flutter_${platformName}_3.41.5-stable.tar.xz',
                'sha256': 'archive_tar_xz_sha256_placeholder',
                'manifest_sha256': '0000000000000000000000000000000000000000000000000000000000000000',
              },
            ],
          }),
        );

        final tamperedDest = File(
          p.join(clientDir.path, 'tampered_manifest.fb.zst'),
        );
        await expectLater(
          () => downloader.fetchManifest(
            serverUrl: server.url,
            version: '3.41.5',
            destinationFile: tamperedDest,
          ),
          throwsA(isA<ManifestVerificationException>()),
        );
        expect(
          tamperedDest.existsSync(),
          isFalse,
          reason: 'Unverified/tampered manifest must not be left on disk',
        );
      } finally {
        downloader.close();
        await server.stop();
      }
    });
  });
}
