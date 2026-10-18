import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../src/ffi/posix_ffi.dart';
import 'archive_util.dart';

/// Helper utility to generate realistic, representative, lightweight Flutter release copies
/// for testing end-to-end HTTP packaging, delivery, delta upgrades, and downgrades.
class SampleReleaseGenerator {
  /// Curated list of real big engine binaries to include for realistic testing:
  /// - Windows PE DLL: flutter_windows.dll (44 MB) & path_ops.dll (428 KB)
  /// - Windows PE EXE: flutter_tester.exe (38 MB)
  /// - Windows PDB Blob: flutter_windows.dll.pdb (264 MB)
  /// - Dart AOT Snapshot: frontend_server_aot.dart.snapshot (16 MB)
  /// - Android JAR Archive: flutter.jar (110 MB with internal ARM libflutter.so)
  /// - macOS Mach-O 64-bit: flutter_tester (43 MB) & libpath_ops.dylib (686 KB)
  static const List<String> kCuratedRealFiles = [
    'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll',
    'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
    'bin/cache/artifacts/engine/windows-x64/flutter_tester.exe',
    'bin/cache/artifacts/engine/windows-x64/path_ops.dll',
    'bin/cache/artifacts/engine/windows-x64/frontend_server_aot.dart.snapshot',
    'bin/cache/artifacts/engine/android-arm/flutter.jar',
    'bin/cache/artifacts/engine/darwin-x64/flutter_tester',
    'bin/cache/artifacts/engine/darwin-x64/libpath_ops.dylib',
  ];

  static Directory? _findSourceReleaseDir(String version) {
    final candidatePaths = [version, '../$version', '../../$version'];
    for (final pStr in candidatePaths) {
      final dir = Directory(pStr);
      if (dir.existsSync()) {
        final sampleCheck = File(
          p.join(
            dir.path,
            'bin',
            'cache',
            'artifacts',
            'engine',
            'windows-x64',
            'flutter_windows.dll',
          ),
        );
        if (sampleCheck.existsSync()) {
          return dir;
        }
      }
    }
    return null;
  }

  /// Scans [dir] recursively and replaces any .jar or .zip archive with its bit-exact deterministic recreation.
  static int normalizeArchivesInDirectory(Directory dir) {
    if (!dir.existsSync()) return 0;
    int normalizedCount = 0;
    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is File && ArchiveUtil.isArchive(entity.path)) {
        final rawBytes = entity.readAsBytesSync();
        final unrolled = ArchiveUtil.unrollArchive(rawBytes);
        final canonicalBytes = ArchiveUtil.createDeterministicZip(unrolled);
        entity.writeAsBytesSync(canonicalBytes);
        normalizedCount++;
      }
    }
    return normalizedCount;
  }

  /// Generates a representative release directory for [version] ('3.44.7', '3.44.8', '3.44.9').
  ///
  /// If real engine artifacts exist on disk (in `./<version>` or parent), copies the curated
  /// real big files directly. Otherwise, generates representative multi-chunk synthetic assets.
  static Future<Directory> generateRelease({
    required Directory targetDir,
    required String version,
    bool forceSynthetic = false,
  }) async {
    if (!targetDir.existsSync()) {
      targetDir.createSync(recursive: true);
    }

    final vNum = switch (version) {
      '3.44.7' => 7,
      '3.44.8' => 8,
      '3.44.9' => 9,
      _ => 7,
    };

    final srcReleaseDir = !forceSynthetic
        ? _findSourceReleaseDir(version)
        : null;
    if (srcReleaseDir != null) {
      _copyCuratedRealFiles(srcReleaseDir, targetDir);
      _writeFrameworkVersionFiles(targetDir, version, vNum);
      normalizeArchivesInDirectory(targetDir);
      return targetDir;
    }

    _generateSyntheticArtifacts(targetDir, version, vNum);
    normalizeArchivesInDirectory(targetDir);
    return targetDir;
  }

  static void _copyCuratedRealFiles(
    Directory srcReleaseDir,
    Directory targetDir,
  ) {
    for (final relPath in kCuratedRealFiles) {
      final srcFile = File(p.join(srcReleaseDir.path, relPath));
      if (!srcFile.existsSync()) continue;
      _copySingleCuratedFile(srcFile, File(p.join(targetDir.path, relPath)));
    }
  }

  static void _copySingleCuratedFile(File srcFile, File dstFile) {
    dstFile.parent.createSync(recursive: true);
    if (dstFile.existsSync()) {
      try {
        dstFile.deleteSync();
      } catch (_) {}
    }
    if (ArchiveUtil.isArchive(dstFile.path)) {
      final unrolled = ArchiveUtil.unrollArchive(srcFile.readAsBytesSync());
      final canonicalZip = ArchiveUtil.createDeterministicZip(unrolled);
      dstFile.writeAsBytesSync(canonicalZip);
    } else {
      srcFile.copySync(dstFile.path);
    }
    _chmodIfPosix(dstFile.path, srcFile.statSync().mode & 0x1FF);
  }

  static void _writeFrameworkVersionFiles(
    Directory targetDir,
    String version,
    int vNum,
  ) {
    _writeTextArtifact(
      targetDir,
      'packages/flutter/lib/src/foundation/constants.dart',
      '''
// Copyright 2026 The Flutter Authors. All rights reserved.
const String kFlutterVersion = '$version';
const int kPatchReleaseNumber = $vNum;
const bool kDebugMode = false;
''',
      0x1A4,
    );
    _writeTextArtifact(targetDir, 'packages/flutter/version', version, 0x1A4);
  }

  static const List<String> _versionedSyntheticSpecs = [
    'bin/cache/flutter_tools.snapshot|260000|31|17|130000|130150|13|130150|130350|19|420',
    'bin/cache/flutter_tools.dill|80000|29|11|40000|40100|17|40100|40220|23|420',
    'bin/cache/artifacts/engine/windows-x64/flutter_tester.exe|220000|41|7|110000|110100|13|110100|110220|17|493',
    'bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.dSYM|180000|29|31|90000|90100|23|90100|90200|29|420',
  ];

  static void _generateSyntheticArtifacts(
    Directory targetDir,
    String version,
    int vNum,
  ) {
    for (final spec in _versionedSyntheticSpecs) {
      final parts = spec.split('|');
      final nums = [for (var i = 1; i < parts.length; i++) int.parse(parts[i])];
      _writeBinaryArtifact(
        targetDir,
        parts[0],
        _buildSyntheticBuffer(
          nums[0],
          nums[1],
          nums[2],
          vNum,
          nums[3],
          nums[4],
          nums[5],
          nums[6],
          nums[7],
          nums[8],
        ),
        nums[9],
      );
    }

    _writeFrameworkVersionFiles(targetDir, version, vNum);

    _writeBinaryArtifact(
      targetDir,
      'packages/flutter/lib/src/material/colors.dart',
      _buildSyntheticBuffer(120000, 19, 73),
      0x1A4,
    );
    _writeBinaryArtifact(
      targetDir,
      'bin/cache/dart-sdk/bin/dart',
      _buildSyntheticBuffer(200000, 23, 41),
      0x1ED,
    );

    _writeSyntheticFlutterJar(targetDir, version, vNum);

    _writeBinaryArtifact(
      targetDir,
      'bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb',
      _buildSyntheticBuffer(80000, 61, vNum * 23),
      0x1A4,
    );
    _writeBinaryArtifact(
      targetDir,
      'bin/cache/artifacts/engine/windows-x64/path_ops.dll',
      createSyntheticPe32Plus(variant: vNum, codeSize: 327680),
      0x1A4,
    );
  }

  static void _writeSyntheticFlutterJar(
    Directory targetDir,
    String version,
    int vNum,
  ) {
    final soBytes = _buildSyntheticBuffer(
      220000,
      47,
      5,
      vNum,
      110000,
      110120,
      7,
      110120,
      110300,
      11,
    );
    final dexBytes = _buildSyntheticBuffer(100000, 53, 9);
    final manifestMf = Uint8List.fromList(
      'Manifest-Version: 1.0\nCreated-By: 1.8.0_292 (AdoptOpenJDK)\nRelease-Version: $version\n'
          .codeUnits,
    );
    final jarBytes = ArchiveUtil.createDeterministicZip([
      ArchiveEntry(name: 'META-INF/MANIFEST.MF', data: manifestMf),
      ArchiveEntry(name: 'classes.dex', data: dexBytes),
      ArchiveEntry(
        name: 'lib/armeabi-v7a/libflutter.so',
        data: soBytes,
        mode: 0x1ED,
      ),
    ]);
    _writeBinaryArtifact(
      targetDir,
      'bin/cache/artifacts/engine/android-arm/flutter.jar',
      jarBytes,
      0x1A4,
    );
  }

  static Uint8List _buildSyntheticBuffer(
    int length,
    int mul,
    int add, [
    int vNum = 7,
    int v8Start = 0,
    int v8End = 0,
    int v8Factor = 0,
    int v9Start = 0,
    int v9End = 0,
    int v9Factor = 0,
  ]) {
    final data = Uint8List(length);
    for (int i = 0; i < length; i++) {
      data[i] = (i * mul + add) & 0xFF;
    }
    if (vNum >= 8 && v8End > v8Start) {
      _applyLocalizedDelta(data, v8Start, v8End, vNum * v8Factor);
    }
    if (vNum >= 9 && v9End > v9Start) {
      _applyLocalizedDelta(data, v9Start, v9End, vNum * v9Factor);
    }
    return data;
  }

  static void _applyLocalizedDelta(
    Uint8List data,
    int start,
    int end,
    int delta,
  ) {
    for (int i = start; i < end; i++) {
      data[i] = (data[i] + delta) & 0xFF;
    }
  }

  static File _prepareArtifactFile(Directory targetDir, String relPath) =>
      File(p.joinAll([targetDir.path, ...relPath.split('/')]))
        ..parent.createSync(recursive: true);

  static void _writeBinaryArtifact(
    Directory targetDir,
    String relPath,
    Uint8List bytes,
    int mode,
  ) {
    final file = _prepareArtifactFile(targetDir, relPath);
    file.writeAsBytesSync(bytes);
    _chmodIfPosix(file.path, mode);
  }

  static void _writeTextArtifact(
    Directory targetDir,
    String relPath,
    String content,
    int mode,
  ) {
    final file = _prepareArtifactFile(targetDir, relPath);
    file.writeAsStringSync(content);
    _chmodIfPosix(file.path, mode);
  }

  static void _chmodIfPosix(String path, int mode) {
    if (Platform.isWindows) return;
    try {
      PosixFfi.chmod(path, mode);
    } catch (_) {}
  }

  /// Generates a deterministic, valid Windows PE32+ (x86-64) DLL binary in memory
  /// with `.text` (containing x86-64 CALL/JMP rel32 instructions and abs64 pointers)
  /// and `.reloc` (`IMAGE_REL_BASED_DIR64` base relocation blocks) sections that
  /// `DisassemblerWin32X64` in `libzucchini` parses, splits, merges, and diffs.
  static Uint8List createSyntheticPe32Plus({
    int variant = 8,
    int codeSize = 32768,
    int callStride = 64,
  }) {
    final alignedCodeSize = (codeSize + 0xFFF) & ~0xFFF;
    const headerSize = 0x0200;
    const textRva = 0x1000;
    const imageBase = 0x0000000180000000;

    // Build .reloc section: 1 relocation block for the first 4KB page of .text
    // with 8 IMAGE_REL_BASED_DIR64 (type 10) entries at offsets 0x100, 0x120, ...
    const numRelocs = 8;
    const relocBlockSize = 8 + numRelocs * 2; // 24 bytes (multiple of 4)
    const relocRawSize = 0x0200;
    final relocRva = textRva + alignedCodeSize;
    final sizeOfImage = relocRva + 0x1000;
    final totalSize = headerSize + alignedCodeSize + relocRawSize;

    final bytes = Uint8List(totalSize);
    final bd = ByteData.sublistView(bytes);

    // 1. IMAGE_DOS_HEADER (0x40 bytes)
    bd.setUint16(0x00, 0x5A4D, Endian.little); // 'MZ'
    bd.setUint32(0x3C, 0x40, Endian.little); // e_lfanew = 0x40

    // 2. PE Signature (4 bytes at 0x40)
    bd.setUint32(0x40, 0x00004550, Endian.little); // 'PE\0\0'

    // 3. IMAGE_FILE_HEADER (20 bytes at 0x44)
    bd.setUint16(
      0x44,
      0x8664,
      Endian.little,
    ); // Machine = IMAGE_FILE_MACHINE_AMD64
    bd.setUint16(
      0x46,
      2,
      Endian.little,
    ); // NumberOfSections = 2 (.text, .reloc)
    bd.setUint32(0x48, 0x65000000, Endian.little); // TimeDateStamp
    bd.setUint16(0x54, 0x00F0, Endian.little); // SizeOfOptionalHeader = 240
    bd.setUint16(
      0x56,
      0x2022,
      Endian.little,
    ); // Characteristics (EXEC | LARGE_ADDR | DLL)

    // 4. IMAGE_OPTIONAL_HEADER64 (240 bytes at 0x58 .. 0x148)
    const optOff = 0x58;
    bd.setUint16(optOff + 0x00, 0x020B, Endian.little); // Magic = PE32+
    bd.setUint8(optOff + 0x02, 14); // MajorLinkerVersion
    bd.setUint32(optOff + 0x04, alignedCodeSize, Endian.little); // SizeOfCode
    bd.setUint32(
      optOff + 0x08,
      relocRawSize,
      Endian.little,
    ); // SizeOfInitializedData
    bd.setUint32(optOff + 0x10, 0, Endian.little); // AddressOfEntryPoint = 0
    bd.setUint32(optOff + 0x14, textRva, Endian.little); // BaseOfCode
    bd.setUint64(optOff + 0x18, imageBase, Endian.little); // ImageBase
    bd.setUint32(optOff + 0x20, 0x1000, Endian.little); // SectionAlignment
    bd.setUint32(optOff + 0x24, 0x0200, Endian.little); // FileAlignment
    bd.setUint16(optOff + 0x28, 6, Endian.little); // MajorOSVersion
    bd.setUint16(optOff + 0x30, 6, Endian.little); // MajorSubsystemVersion
    bd.setUint32(optOff + 0x38, sizeOfImage, Endian.little); // SizeOfImage
    bd.setUint32(optOff + 0x3C, headerSize, Endian.little); // SizeOfHeaders
    bd.setUint16(optOff + 0x44, 2, Endian.little); // Subsystem = WINDOWS_GUI
    bd.setUint16(optOff + 0x46, 0x0160, Endian.little); // DllCharacteristics
    bd.setUint32(optOff + 0x6C, 16, Endian.little); // NumberOfRvaAndSizes = 16
    // DataDirectory[5] = Base Relocation Table (offset optOff + 0x70 + 5 * 8 = optOff + 0x98)
    bd.setUint32(optOff + 0x98, relocRva, Endian.little);
    bd.setUint32(optOff + 0x9C, relocBlockSize, Endian.little);

    // 5. IMAGE_SECTION_HEADER[0]: .text (40 bytes at 0x148)
    const sec0Off = 0x148;
    const textName = [
      0x2E,
      0x74,
      0x65,
      0x78,
      0x74,
      0x00,
      0x00,
      0x00,
    ]; // '.text'
    bytes.setRange(sec0Off, sec0Off + 8, textName);
    bd.setUint32(sec0Off + 0x08, alignedCodeSize, Endian.little); // VirtualSize
    bd.setUint32(sec0Off + 0x0C, textRva, Endian.little); // VirtualAddress
    bd.setUint32(
      sec0Off + 0x10,
      alignedCodeSize,
      Endian.little,
    ); // SizeOfRawData
    bd.setUint32(sec0Off + 0x14, headerSize, Endian.little); // PointerToRawData
    bd.setUint32(
      sec0Off + 0x24,
      0x60000020,
      Endian.little,
    ); // CODE | EXECUTE | READ

    // 6. IMAGE_SECTION_HEADER[1]: .reloc (40 bytes at 0x170)
    const sec1Off = 0x170;
    const relocName = [
      0x2E,
      0x72,
      0x65,
      0x6C,
      0x6F,
      0x63,
      0x00,
      0x00,
    ]; // '.reloc'
    bytes.setRange(sec1Off, sec1Off + 8, relocName);
    bd.setUint32(sec1Off + 0x08, relocBlockSize, Endian.little); // VirtualSize
    bd.setUint32(sec1Off + 0x0C, relocRva, Endian.little); // VirtualAddress
    bd.setUint32(sec1Off + 0x10, relocRawSize, Endian.little); // SizeOfRawData
    bd.setUint32(
      sec1Off + 0x14,
      headerSize + alignedCodeSize,
      Endian.little,
    ); // PointerToRawData
    bd.setUint32(
      sec1Off + 0x24,
      0x42000040,
      Endian.little,
    ); // INITIALIZED_DATA | DISCARDABLE | READ

    // 7. Populate .text section at file offset 0x0200 with non-periodic
    // low-entropy printable ASCII bytes (0x40..0x5F) so FastCDC finds
    // content-defined chunk boundaries without triggering AV heuristics on Windows.
    const textFileOff = headerSize;
    int prng = 0x9E3779B9;
    for (int i = 0; i < alignedCodeSize; i++) {
      prng = (prng ^ (prng << 13)) & 0xFFFFFFFF;
      prng = (prng ^ (prng >> 17)) & 0xFFFFFFFF;
      prng = (prng ^ (prng << 5)) & 0xFFFFFFFF;
      bytes[textFileOff + i] = 0x40 + (prng & 0x1F);
    }

    // Place 8 abs64 pointers in the first page (offsets 0x100, 0x120, ..., 0x1E0)
    final targetShift = (variant - 8) * 0x10;
    for (int r = 0; r < numRelocs; r++) {
      final pageOff = 0x100 + r * 0x20;
      final targetInText =
          ((0x400 + r * 0x100 + targetShift) % (alignedCodeSize - 64));
      final absVa = imageBase + textRva + targetInText;
      bd.setUint64(textFileOff + pageOff, absVa, Endian.little);
    }

    // Place valid x86-64 CALL rel32 (0xE8) and JMP rel32 (0xE9) instructions
    // throughout .text after offset 0x200 so Zucchini extracts rel32 references.
    final effectiveStride = callStride < 8 ? 8 : callStride;
    for (int off = 0x240; off + 16 < alignedCodeSize; off += effectiveStride) {
      bytes[textFileOff + off] = (off & effectiveStride) == 0 ? 0xE8 : 0xE9;
      final extraVariation = effectiveStride == 64 ? 0 : ((off * 17) & 0xFF);
      final targetOff =
          (off + 128 + targetShift + extraVariation) % (alignedCodeSize - 16);
      final disp32 = targetOff - (off + 5);
      bd.setInt32(textFileOff + off + 1, disp32, Endian.little);
      bytes[textFileOff + off + 5] = 0xC3; // RET
    }

    // Apply small deterministic variant diff in non-reference code bytes
    if (variant != 8 && effectiveStride >= 64) {
      final patchBase = alignedCodeSize ~/ 2;
      for (int i = 0; i < 64 && patchBase + i < alignedCodeSize; i++) {
        if ((patchBase + i) % 64 >= 16) {
          bytes[textFileOff + patchBase + i] =
              0x40 +
              ((bytes[textFileOff + patchBase + i] + variant * 7) & 0x1F);
        }
      }
    }

    // 8. Populate .reloc section at file offset headerSize + alignedCodeSize
    final relocFileOff = headerSize + alignedCodeSize;
    bd.setUint32(
      relocFileOff + 0x00,
      textRva,
      Endian.little,
    ); // Page RVA = 0x1000
    bd.setUint32(
      relocFileOff + 0x04,
      relocBlockSize,
      Endian.little,
    ); // Block Size = 24
    for (int r = 0; r < numRelocs; r++) {
      final pageOff = 0x100 + r * 0x20;
      final entry =
          (10 << 12) | (pageOff & 0xFFF); // IMAGE_REL_BASED_DIR64 = 10
      bd.setUint16(relocFileOff + 0x08 + r * 2, entry, Endian.little);
    }

    return bytes;
  }
}
