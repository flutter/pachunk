import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../fastcdc.dart';
import '../src/ffi/libdeflate_ffi.dart';
import '../src/ffi/zstd_ffi.dart';

/// ASCII/Unicode Unit Separator (0x1F, \x1F, unicode ␟) used for Path Double-Encoding:
/// `<parent_archive_path>\x1F<internal_file_path>`. Used in jar/zip archive unrolling.
const String kPathSeparatorUnit = '\x1F';

/// Checks if [path] is a double-encoded path representing an internal file within an archive.
bool isArchivePath(String path) => path.contains(kPathSeparatorUnit);

/// Sanitizes an archive entry or relative artifact path, normalizing separators to POSIX `/`
/// and rejecting directory entries, empty names, drive letters, or `..` traversal segments.
/// Returns `null` if [rawName] is a directory entry or unsafe.
String? sanitizeArchiveEntryName(String rawName) {
  if (rawName.isEmpty ||
      rawName.contains('\x00') ||
      rawName.contains(kPathSeparatorUnit)) {
    return null;
  }
  final slashName = rawName.replaceAll('\\', '/');
  if (slashName.endsWith('/') || RegExp(r'^[a-zA-Z]:').hasMatch(slashName)) {
    return null;
  }
  if (slashName.split('/').contains('..')) return null;

  final stripped = slashName.replaceFirst(RegExp(r'^/+'), '');
  if (stripped.isEmpty) return null;

  final normalized = p.posix.normalize(stripped);
  if (_isUnsafeNormalizedArchivePath(normalized)) {
    return null;
  }
  return normalized;
}

bool _isUnsafeNormalizedArchivePath(String normalized) =>
    normalized.isEmpty ||
    normalized == '.' ||
    normalized == '..' ||
    normalized.startsWith('../') ||
    normalized.contains('/../') ||
    normalized.endsWith('/..') ||
    normalized.startsWith('/') ||
    normalized.endsWith('/');

/// Validates that [relativePath] (and optional [symlinkTarget]) stays strictly within [rootDir],
/// rejecting `..` path traversal, absolute prefixes, null bytes, and symlink escapes.
/// Returns the joined path inside [rootDir].
String sanitizeRelativePath(
  String rootDir,
  String relativePath, {
  String? symlinkTarget,
}) {
  final cleanRel = _normalizeRelativePath(rootDir, relativePath);
  final absRoot = p.normalize(p.absolute(rootDir));
  final resolvedRoot = Directory(absRoot).existsSync()
      ? Directory(absRoot).resolveSymbolicLinksSync()
      : absRoot;
  final candidateAbs = p.normalize(p.join(resolvedRoot, cleanRel));
  _ensureWithinRoot(resolvedRoot, candidateAbs, relativePath, 'relativePath');

  final resolvedLinkOrFile = _resolveSegmentsInRoot(
    absRoot: absRoot,
    resolvedRoot: resolvedRoot,
    startDir: resolvedRoot,
    segments: cleanRel.split('/'),
    followFinalSymlink: symlinkTarget == null,
    originalInput: relativePath,
    paramName: 'relativePath',
  );

  if (symlinkTarget != null) {
    final slashTarget = _validateSymlinkTargetSyntax(symlinkTarget);
    _resolveSegmentsInRoot(
      absRoot: absRoot,
      resolvedRoot: resolvedRoot,
      startDir: p.dirname(resolvedLinkOrFile),
      segments: slashTarget.split('/'),
      followFinalSymlink: true,
      originalInput: symlinkTarget,
      paramName: 'symlinkTarget',
    );
  }

  return p.join(rootDir, cleanRel);
}

String _normalizeRelativePath(String rootDir, String relativePath) {
  if (relativePath.isEmpty ||
      relativePath.contains('\x00') ||
      relativePath.contains(kPathSeparatorUnit)) {
    throw ArgumentError.value(
      relativePath,
      'relativePath',
      'Relative path must not be empty or contain null bytes or the '
          'archive path separator (\\x1F)',
    );
  }
  final slashRel = relativePath.replaceAll('\\', '/');
  if (slashRel.startsWith('/') || RegExp(r'^[a-zA-Z]:').hasMatch(slashRel)) {
    throw ArgumentError.value(
      relativePath,
      'relativePath',
      'Path "$relativePath" must be relative to "$rootDir"',
    );
  }
  if (slashRel.split('/').contains('..')) {
    throw ArgumentError.value(
      relativePath,
      'relativePath',
      'Path traversal ("..") is not allowed in "$relativePath"',
    );
  }
  final cleanRel = p.posix.normalize(slashRel);
  if (_isInvalidCleanRelativePath(cleanRel)) {
    throw ArgumentError.value(
      relativePath,
      'relativePath',
      'Normalized path "$cleanRel" is invalid or escapes "$rootDir"',
    );
  }
  return cleanRel;
}

bool _isInvalidCleanRelativePath(String cleanRel) =>
    cleanRel.isEmpty ||
    cleanRel == '.' ||
    cleanRel == '..' ||
    cleanRel.startsWith('../') ||
    cleanRel.startsWith('/');

String _validateSymlinkTargetSyntax(String symlinkTarget) {
  if (symlinkTarget.isEmpty || symlinkTarget.contains('\x00')) {
    throw ArgumentError.value(
      symlinkTarget,
      'symlinkTarget',
      'Symlink target must not be empty or contain null bytes',
    );
  }
  final slashTarget = symlinkTarget.replaceAll('\\', '/');
  if (slashTarget.startsWith('/') ||
      RegExp(r'^[a-zA-Z]:').hasMatch(slashTarget)) {
    throw ArgumentError.value(
      symlinkTarget,
      'symlinkTarget',
      'Absolute symlink target "$symlinkTarget" is not allowed',
    );
  }
  return slashTarget;
}

void _ensureWithinRoot(
  String resolvedRoot,
  String candidate,
  String originalInput,
  String paramName,
) {
  if (candidate != resolvedRoot && !p.isWithin(resolvedRoot, candidate)) {
    throw ArgumentError.value(
      originalInput,
      paramName,
      'Resolved path "$candidate" escapes root directory "$resolvedRoot"',
    );
  }
}

String _stepParentInRoot(
  String current,
  String resolvedRoot,
  String originalInput,
  String paramName,
) {
  final parent = p.dirname(current);
  if (parent == current) {
    throw ArgumentError.value(
      originalInput,
      paramName,
      'Path "$originalInput" escapes root directory "$resolvedRoot"',
    );
  }
  _ensureWithinRoot(resolvedRoot, parent, originalInput, paramName);
  return parent;
}

({String baseDir, List<String> segments}) _resolveSymlinkHop({
  required String linkPath,
  required String currentDir,
  required String absRoot,
  required String resolvedRoot,
  required String originalInput,
  required String paramName,
}) {
  final String rawTarget;
  try {
    rawTarget = Link(linkPath).targetSync();
  } catch (_) {
    throw ArgumentError.value(
      originalInput,
      paramName,
      'Failed to read symlink target at "$linkPath"',
    );
  }
  if (rawTarget.isEmpty || rawTarget.contains('\x00')) {
    throw ArgumentError.value(
      originalInput,
      paramName,
      'Invalid symlink target at "$linkPath"',
    );
  }
  final slashTarget = rawTarget.replaceAll('\\', '/');
  if (slashTarget.startsWith('/') ||
      RegExp(r'^[a-zA-Z]:').hasMatch(slashTarget)) {
    final relFromRoot = _relativeToRootOrNull(
      p.normalize(rawTarget),
      resolvedRoot: resolvedRoot,
      absRoot: absRoot,
    );
    if (relFromRoot == null) {
      throw ArgumentError.value(
        originalInput,
        paramName,
        'Symlink "$linkPath" -> "$rawTarget" resolves outside root directory "$resolvedRoot"',
      );
    }
    final segs = (relFromRoot.isEmpty || relFromRoot == '.')
        ? const <String>[]
        : relFromRoot.replaceAll('\\', '/').split('/');
    return (baseDir: resolvedRoot, segments: segs);
  }
  return (baseDir: currentDir, segments: slashTarget.split('/'));
}

String? _relativeToRootOrNull(
  String normTarget, {
  required String resolvedRoot,
  required String absRoot,
}) {
  if (normTarget == resolvedRoot || normTarget == absRoot) return '';
  if (p.isWithin(resolvedRoot, normTarget)) {
    return p.relative(normTarget, from: resolvedRoot);
  }
  if (p.isWithin(absRoot, normTarget)) {
    return p.relative(normTarget, from: absRoot);
  }
  return null;
}

String _resolveSegmentsInRoot({
  required String absRoot,
  required String resolvedRoot,
  required String startDir,
  required List<String> segments,
  required bool followFinalSymlink,
  required String originalInput,
  required String paramName,
}) {
  const int kMaxSymlinkHops = 40;
  int symlinkHops = 0;
  String current = startDir;
  final queue = List<String>.of(segments);

  while (queue.isNotEmpty) {
    final seg = queue.removeAt(0);
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      current = _stepParentInRoot(
        current,
        resolvedRoot,
        originalInput,
        paramName,
      );
      continue;
    }

    final nextPath = p.normalize(p.join(current, seg));
    _ensureWithinRoot(resolvedRoot, nextPath, originalInput, paramName);

    if (queue.isEmpty && !followFinalSymlink) {
      current = nextPath;
      break;
    }

    if (!FileSystemEntity.isLinkSync(nextPath)) {
      current = nextPath;
      continue;
    }

    if (++symlinkHops > kMaxSymlinkHops) {
      throw ArgumentError.value(
        originalInput,
        paramName,
        'Symlink loop (too many levels of symbolic links) while resolving "$originalInput"',
      );
    }
    final hop = _resolveSymlinkHop(
      linkPath: nextPath,
      currentDir: current,
      absRoot: absRoot,
      resolvedRoot: resolvedRoot,
      originalInput: originalInput,
      paramName: paramName,
    );
    current = hop.baseDir;
    queue.insertAll(0, hop.segments);
  }

  _ensureWithinRoot(resolvedRoot, current, originalInput, paramName);
  return current;
}

bool _isDigestHashPrefix(String value) =>
    value.startsWith('sha256:') ||
    value.startsWith('xxh128:') ||
    value.startsWith('xxh3:');

/// Resolves the target of a symlink artifact or recipe, preferring
/// `finalHash.substring(8)` when [finalHash] starts with `'symlink:'` and
/// falling back to [blobHash] only when [finalHash] lacks `'symlink:'`.
/// Throws [StateError] when the target is empty or a digest string.
String resolveSymlinkTarget({
  required String path,
  required String finalHash,
  String? blobHash,
}) {
  if (finalHash.startsWith('symlink:')) {
    final target = finalHash.substring(8);
    if (target.isNotEmpty) return target;
  }
  if (blobHash != null &&
      blobHash.isNotEmpty &&
      !_isDigestHashPrefix(blobHash)) {
    final target = blobHash.startsWith('symlink:')
        ? blobHash.substring(8)
        : blobHash;
    if (target.isNotEmpty) return target;
  }
  throw StateError(
    'Invalid or empty symlink target for $path: ${blobHash ?? finalHash}',
  );
}

/// Encodes an archive container path and an internal member path into a flat double-encoded path.
String encodeArchivePath(String archivePath, String internalPath) {
  final cleanArchive = sanitizeArchiveEntryName(archivePath);
  final cleanInternal = sanitizeArchiveEntryName(internalPath);
  if (cleanArchive == null) {
    throw ArgumentError.value(
      archivePath,
      'archivePath',
      'Invalid or escaping archive path "$archivePath"',
    );
  }
  if (cleanInternal == null) {
    throw ArgumentError.value(
      internalPath,
      'internalPath',
      'Invalid or escaping internal archive path "$internalPath"',
    );
  }
  return '$cleanArchive$kPathSeparatorUnit$cleanInternal';
}

/// Decodes a double-encoded path into its archive container path and internal member path.
({String archivePath, String internalPath}) decodeArchivePath(String path) {
  final idx = path.indexOf(kPathSeparatorUnit);
  if (idx < 0) {
    throw ArgumentError.value(
      path,
      'path',
      'Path "$path" is not a double-encoded archive path',
    );
  }
  return (
    archivePath: path.substring(0, idx),
    internalPath: path.substring(idx + 1),
  );
}

/// Extracts the parent archive container path from a double-encoded archive path.
String extractArchivePrefix(String path) => decodeArchivePath(path).archivePath;

/// Slicing descriptor for a chunk present inside a local source file on disk.
class LocalChunkSlice {
  final String filePath;
  final int offset;
  final int size;
  final String hash;
  final bool isClean;

  LocalChunkSlice({
    required this.filePath,
    required this.offset,
    required this.size,
    required this.hash,
    this.isClean = true,
  });
}

@pragma('vm:prefer-inline')
int _hexDigitValue(int c) {
  if (c >= 0x30 && c <= 0x39) return c - 0x30;
  if (c >= 0x41 && c <= 0x46) return c - 0x41 + 10;
  if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10;
  return -1;
}

/// Converts a hexadecimal string to raw bytes.
///
/// Trims leading/trailing whitespace and throws [ArgumentError] on odd length
/// or any non-hexadecimal character (`[^0-9a-fA-F]`).
Uint8List hexToBytes(String hex) {
  final clean = hex.trim();
  final len = clean.length;
  if (len.isOdd) {
    throw ArgumentError.value(hex, 'hex', 'Hex string length must be even');
  }
  final result = Uint8List(len ~/ 2);
  for (int i = 0; i < len; i += 2) {
    final hi = _hexDigitValue(clean.codeUnitAt(i));
    final lo = _hexDigitValue(clean.codeUnitAt(i + 1));
    if (hi < 0 || lo < 0) {
      throw ArgumentError.value(
        hex,
        'hex',
        'Invalid hexadecimal character in "$hex"',
      );
    }
    result[i >> 1] = (hi << 4) | lo;
  }
  return result;
}

/// Precomputed 256-entry lookup table for hex byte strings ('00' through 'ff').
final List<String> _byteToHexTable = List<String>.generate(
  256,
  (i) => i.toRadixString(16).padLeft(2, '0'),
);

/// Converts raw bytes to a lower-case hexadecimal string.
String bytesToHex(Uint8List bytes) {
  final sb = StringBuffer();
  for (int i = 0; i < bytes.length; i++) {
    sb.write(_byteToHexTable[bytes[i]]);
  }
  return sb.toString();
}

/// Normalizes any canonical hash string ('xxh128:...', 'sha256:...', 'symlink:...', or raw hex) to a raw [Uint8List] BLOB.
Uint8List hashStringToBlob(String hash) {
  final raw = hash.trim();
  if (raw.isEmpty) return Uint8List(0);
  if (raw.startsWith('symlink:')) {
    return Uint8List.fromList(utf8.encode(raw));
  }
  final lower = raw.toLowerCase();
  String hexStr = raw;
  if (lower.startsWith('xxh128:')) {
    hexStr = raw.substring(7);
  } else if (lower.startsWith('xxh3:')) {
    hexStr = raw.substring(5);
  } else if (lower.startsWith('sha256:')) {
    hexStr = raw.substring(7);
  }
  try {
    return hexToBytes(hexStr);
  } catch (_) {
    return Uint8List.fromList(utf8.encode(raw));
  }
}

/// Formats a raw [Uint8List] BLOB back to its canonical prefixed hash string.
String blobToHashString(Uint8List blob) {
  if (blob.isEmpty) return '';
  if (blob.length >= 8 &&
      blob[0] == 0x73 && // 's'
      blob[1] == 0x79 && // 'y'
      blob[2] == 0x6D && // 'm'
      blob[3] == 0x6C && // 'l'
      blob[4] == 0x69 && // 'i'
      blob[5] == 0x6E && // 'n'
      blob[6] == 0x6B && // 'k'
      blob[7] == 0x3A) {
    // ':'
    try {
      return utf8.decode(blob);
    } catch (_) {}
  }
  if (blob.length == 16) {
    return 'xxh128:${bytesToHex(blob)}';
  } else if (blob.length == 32) {
    return 'sha256:${bytesToHex(blob)}';
  }
  return bytesToHex(blob);
}

/// Strips hash algorithm prefixes ('xxh128:', 'xxh3:', 'sha256:') using fast static string prefix matching.
///
/// Prefixes are matched case-insensitively (e.g. 'SHA256:'); the hex body is
/// returned unchanged.
String cleanHashPrefix(String hash) => switch (hash) {
  String h when h.startsWith('xxh128:') => h.substring(7),
  String h when h.startsWith('xxh3:') => h.substring(5),
  String h when h.startsWith('sha256:') => h.substring(7),
  _ => _stripHashPrefixIgnoringCase(hash),
};

/// Slow path of [cleanHashPrefix] for non-lowercase prefixes. Only inspects
/// strings with a ':' at index 4 ('xxh3') or 6 ('xxh128' / 'sha256').
String _stripHashPrefixIgnoringCase(String hash) {
  const colon = 0x3A;
  final int sep;
  if (hash.length > 4 && hash.codeUnitAt(4) == colon) {
    sep = 4;
  } else if (hash.length > 6 && hash.codeUnitAt(6) == colon) {
    sep = 6;
  } else {
    return hash;
  }
  return switch (hash.substring(0, sep).toLowerCase()) {
    'xxh128' || 'xxh3' || 'sha256' => hash.substring(sep + 1),
    _ => hash,
  };
}

/// Validates a Darwin Mach-O `cpu_type_t` (`<mach/machine.h>`) per `file` (`libmagic` `Magdir/cafebabe` & `Magdir/mach`).
///
/// Layout of `cpu_type_t`:
/// - High byte (`bits 24..31`): ABI capability mask (`0x00` = 32-bit, `0x01` = `CPU_ARCH_ABI64`, `0x02` = `CPU_ARCH_ABI64_32`).
/// - Middle 16 bits (`bits 8..23`): Must be `0x0000`. (In Java `.class`, offset 8..9 is `constant_pool_count >= 1`
///   and offset 10 is `cp_info[0].tag` in `1..20`, so bits 8..23 are always non-zero.)
/// - Low byte (`bits 0..7`): Base CPU architecture family (`1` VAX, `6` MC680x0, `7` X86, `10` MC98000,
///   `11` HPPA, `12` ARM, `13` MC88000, `14` SPARC, `15` I860, `18` POWERPC, `20` RISCV).
bool isValidMachOCpuType(int cputype) {
  final abiMask = (cputype >>> 24) & 0xFF;
  if (abiMask != 0x00 && abiMask != 0x01 && abiMask != 0x02) return false;
  if ((cputype & 0x00FFFF00) != 0) return false;
  return switch (cputype & 0xFF) {
    1 || 6 || 7 || 10 || 11 || 12 || 13 || 14 || 15 || 18 || 20 => true,
    _ => false,
  };
}

/// Disambiguates a Mach-O Universal ("Fat") binary (`0xCAFEBABE` / `0xCAFEBABF`)
/// from Java `.class` bytecode (`0xCAFEBABE`) and arbitrary binary data using
/// the structural checks from `file` (`libmagic` `Magdir/cafebabe` & `Magdir/mach`):
/// 1. Minimum header size: 28 bytes (`fat_header` 8B + `fat_arch` 20B) or 40 bytes (`fat_header` 8B + `fat_arch_64` 32B).
/// 2. `nfat_arch` (`offset 4..7`): `1..20` slices.
/// 3. `fat_arch[0].cputype` (`offset 8..11`): valid Darwin `cpu_type_t` via [isValidMachOCpuType].
/// 4. `fat_arch[0].align` (`offset 24..27` for 32-bit, `32..35` for 64-bit): power-of-2 alignment exponent in `0..32`.
bool isUniversalMachO(Uint8List bytes) {
  if (bytes.length < 28) return false;
  final bd = ByteData.sublistView(bytes);
  final magicBe = bd.getUint32(0, Endian.big);
  final (bool is64, Endian endian) = switch (magicBe) {
    0xCAFEBABE => (false, Endian.big),
    0xCAFEBABF => (true, Endian.big),
    0xBEBAFECA => (false, Endian.little),
    0xBFBAFECA => (true, Endian.little),
    _ => (false, Endian.big),
  };
  if (magicBe != 0xCAFEBABE &&
      magicBe != 0xCAFEBABF &&
      magicBe != 0xBEBAFECA &&
      magicBe != 0xBFBAFECA) {
    return false;
  }
  if (is64 && bytes.length < 40) return false;

  final nfatArch = bd.getUint32(4, endian);
  if (nfatArch < 1 || nfatArch > 20) return false;

  final cputype = bd.getUint32(8, endian);
  if (!isValidMachOCpuType(cputype)) return false;

  final align = bd.getUint32(is64 ? 32 : 24, endian);
  return align <= 32;
}

/// Checks if [bytes] start with a valid single-architecture Mach-O header (`Magdir/mach`).
/// Validates magic (`0xFEEDFACE`, `0xCEFAEDFE`, `0xFEEDFACF`, `0xCFFAEDFE`),
/// `cputype` (`offset 4..7`), and `filetype` (`offset 12..15` in `1..12`).
bool isSingleArchMachO(Uint8List bytes) {
  if (bytes.length < 16) return false;
  final bd = ByteData.sublistView(bytes);
  final magicBe = bd.getUint32(0, Endian.big);
  final Endian? endian = switch (magicBe) {
    0xFEEDFACE || 0xFEEDFACF => Endian.big,
    0xCEFAEDFE || 0xCFFAEDFE => Endian.little,
    _ => null,
  };
  if (endian == null) return false;

  final cputype = bd.getUint32(4, endian);
  if (!isValidMachOCpuType(cputype)) return false;

  final filetype = bd.getUint32(12, endian);
  return filetype >= 1 && filetype <= 12;
}

/// Checks if [bytes] start with a valid ELF header (`Magdir/elf`):
/// `\x7FELF`, `EI_CLASS` (`bytes[4]`) in `{1, 2}`, `EI_DATA` (`bytes[5]`) in `{1, 2}`,
/// `EI_VERSION` (`bytes[6] == 1`), and when `bytes.length >= 18`, a valid `e_type` (`offset 16..17`).
bool isElfMagic(Uint8List bytes) {
  if (bytes.length < 7) return false;
  final validIdent =
      bytes[0] == 0x7F &&
      bytes[1] == 0x45 &&
      bytes[2] == 0x4C &&
      bytes[3] == 0x46 &&
      (bytes[4] == 1 || bytes[4] == 2) &&
      (bytes[5] == 1 || bytes[5] == 2) &&
      bytes[6] == 1;
  if (!validIdent) return false;
  if (bytes.length >= 18) {
    final endian = bytes[5] == 1 ? Endian.little : Endian.big;
    final eType = ByteData.sublistView(bytes).getUint16(16, endian);
    return (eType >= 1 && eType <= 4) || eType >= 0xFE00;
  }
  return true;
}

/// Checks if [bytes] start with a valid Windows PE/COFF header (`Magdir/msdos`):
/// `'MZ'` (`0x4D, 0x5A`), `e_lfanew` (`offset 0x3C`) in `0x40..0x100000`,
/// and `'PE\0\0'` (`0x50, 0x45, 0x00, 0x00`) at `e_lfanew` when within [bytes].
bool isPeMagic(Uint8List bytes) {
  if (bytes.length < 64) return false;
  if (bytes[0] != 0x4D || bytes[1] != 0x5A) return false;
  final bd = ByteData.sublistView(bytes);
  final peOffset = bd.getUint32(0x3C, Endian.little);
  if (peOffset < 0x40 || peOffset >= 0x100000) return false;
  if (peOffset + 4 <= bytes.length) {
    return bytes[peOffset] == 0x50 &&
        bytes[peOffset + 1] == 0x45 &&
        bytes[peOffset + 2] == 0x00 &&
        bytes[peOffset + 3] == 0x00;
  }
  return true;
}

/// Checks if [bytes] start with a valid Android Dalvik DEX header (`Magdir/dalvik`):
/// `'dex\n'` followed by 3 ASCII decimal version digits (`'035'`, `'039'`, etc.) and `'\0'`.
bool isDexMagic(Uint8List bytes) {
  if (bytes.length < 8) return false;
  return bytes[0] == 0x64 &&
      bytes[1] == 0x65 &&
      bytes[2] == 0x78 &&
      bytes[3] == 0x0A &&
      bytes[4] >= 0x30 &&
      bytes[4] <= 0x39 &&
      bytes[5] >= 0x30 &&
      bytes[5] <= 0x39 &&
      bytes[6] >= 0x30 &&
      bytes[6] <= 0x39 &&
      bytes[7] == 0x00;
}

/// Checks if [bytes] start with a valid WebAssembly binary module header (`Magdir/wasm`):
/// `'\0asm'` followed by version 1 (`0x01, 0x00, 0x00, 0x00`).
bool isWasmMagic(Uint8List bytes) {
  if (bytes.length < 8) return false;
  return bytes[0] == 0x00 &&
      bytes[1] == 0x61 &&
      bytes[2] == 0x73 &&
      bytes[3] == 0x6D &&
      bytes[4] == 0x01 &&
      bytes[5] == 0x00 &&
      bytes[6] == 0x00 &&
      bytes[7] == 0x00;
}

/// Returns `true` when [bytes] is a WebAssembly module whose Section 1 (`Type`)
/// declares WasmGC composite/recursive types (`rec` `0x4E`, `sub` `0x4F`/`0x50`,
/// `array` `0x5E`, `struct` `0x5F`) or typed heap references (`0x63`/`0x64`),
/// distinguishing `dart2wasm` WasmGC modules from linear-memory Wasm modules.
bool hasWasmGcTypes(Uint8List bytes) {
  if (!isWasmMagic(bytes)) return false;
  var pos = 8;
  final end = bytes.length;
  int? readUleb([int? limit]) {
    final bound = limit ?? end;
    var val = 0;
    var shift = 0;
    while (pos < bound && shift < 35) {
      final b = bytes[pos++];
      if (shift == 28 && (b & 0xF0) != 0) return null;
      val |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) return val;
      shift += 7;
    }
    return null;
  }

  while (pos < end) {
    final sid = bytes[pos++];
    final slen = readUleb();
    if (slen == null || slen < 0 || pos + slen > end) return false;
    if (sid == 1) {
      final secEnd = pos + slen;
      final count = readUleb(secEnd);
      if (count == null) return false;
      for (var i = 0; i < count && pos < secEnd; i++) {
        final tag = bytes[pos++];
        if (tag == 0x4E ||
            tag == 0x4F ||
            tag == 0x50 ||
            tag == 0x5E ||
            tag == 0x5F) {
          return true;
        }
        if (tag != 0x60) return false;
        for (var part = 0; part < 2; part++) {
          final vc = readUleb(secEnd);
          if (vc == null) return false;
          for (var k = 0; k < vc; k++) {
            if (pos >= secEnd) return false;
            final vt = bytes[pos++];
            if (vt == 0x63 ||
                vt == 0x64 ||
                (vt >= 0x6A && vt <= 0x6E) ||
                vt == 0x71) {
              return true;
            }
          }
        }
      }
      return false;
    }
    if (sid > 1) return false;
    pos += slen;
  }
  return false;
}

/// Checks if [bytes] start with the 32-byte Microsoft C/C++ MSF 7.00 (PDB) header.
bool hasMsf70Magic(Uint8List bytes) {
  if (bytes.length < 32) return false;
  const magic = [
    0x4D, 0x69, 0x63, 0x72, 0x6F, 0x73, 0x6F, 0x66, 0x74, 0x20, // Microsoft
    0x43, 0x2F, 0x43, 0x2B, 0x2B, 0x20, // C/C++
    0x4D, 0x53, 0x46, 0x20, // MSF
    0x37, 0x2E, 0x30, 0x30, // 7.00
    0x0D, 0x0A, 0x1A, 0x44, 0x53, 0x00, 0x00, 0x00, // \r\n\x1aDS\0\0\0
  ];
  for (int i = 0; i < 32; i++) {
    if (bytes[i] != magic[i]) return false;
  }
  return true;
}

/// Checks if [bytes] start with valid executable binary headers per `libmagic`
/// that `libzucchini` can disassemble (ELF, Windows PE/COFF, Single-Arch
/// Mach-O, Universal Mach-O Fat Binary, DEX, WebAssembly Wasm/WasmGC, MSF 7.0
/// PDB).
bool hasBinaryExecutableMagic(Uint8List bytes) {
  if (bytes.length < 7) return false;
  return isElfMagic(bytes) ||
      isPeMagic(bytes) ||
      isSingleArchMachO(bytes) ||
      isUniversalMachO(bytes) ||
      isDexMagic(bytes) ||
      isWasmMagic(bytes) ||
      hasMsf70Magic(bytes);
}

final BigInt _kMaxUint64 = (BigInt.one << 64) - BigInt.one;

/// Parses an optional decimal or `0x`-prefixed hexadecimal integer string,
/// returning `null` if [raw] is null, blank, or unparseable.
int? parseFlexibleInt(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final isHex = trimmed.startsWith('0x') || trimmed.startsWith('0X');
  final digits = isHex ? trimmed.substring(2) : trimmed;
  if (isHex && (digits.startsWith('-') || digits.startsWith('+'))) {
    return null;
  }
  final radix = isHex ? 16 : 10;
  final parsed = int.tryParse(digits, radix: radix);
  if (parsed != null) return parsed;
  final big = BigInt.tryParse(digits, radix: radix);
  return (big != null && big >= BigInt.zero && big <= _kMaxUint64)
      ? big.toSigned(64).toInt()
      : null;
}

/// Represents an upstream archive entry (e.g. `.zip` / `.tgz` downloaded by `flutter precache`)
/// stored in the Packfile Header's Source Package Table.
class SourcePackageEntry {
  /// Upstream archive name / relative URL path (e.g. `android-arm64/artifacts.zip`, `dart-sdk-linux-x64.zip`).
  final String name;

  /// Compressed download size of the upstream archive in bytes.
  final int wireBytes;

  const SourcePackageEntry({required this.name, required this.wireBytes});

  factory SourcePackageEntry.fromJson(Map<String, dynamic> json) {
    final wireBytes = (json['wire_bytes'] as num).toInt();
    if (wireBytes < 0) {
      throw FormatException(
        'SourcePackageEntry.wireBytes must be non-negative: $wireBytes',
      );
    }
    return SourcePackageEntry(
      name: json['name'] as String,
      wireBytes: wireBytes,
    );
  }

  Map<String, dynamic> toJson() => {'name': name, 'wire_bytes': wireBytes};

  @override
  String toString() => 'SourcePackageEntry($name, $wireBytes B)';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SourcePackageEntry &&
          name == other.name &&
          wireBytes == other.wireBytes;

  @override
  int get hashCode => Object.hash(name, wireBytes);
}

/// Canonical build & format parameter keys and defaults recorded in both
/// `<version>.pack` (`BuildMetadataFb` `'FPMB'` header block) and
/// `manifest_<version>.fb.zst` (`build_metadata: BuildMetadataFb`, field `12`).
class BuildInfoBlock {
  static const String kFastCdcVersion = 'fastcdc.version';
  static const String kFastCdcGearSeed = 'fastcdc.gear_seed';
  static const String kFastCdcMinSize = 'fastcdc.min_size';
  static const String kFastCdcAvgSize = 'fastcdc.avg_size';
  static const String kFastCdcMaxSize = 'fastcdc.max_size';
  static const String kFastCdcMaskS = 'fastcdc.mask_s';
  static const String kFastCdcMaskL = 'fastcdc.mask_l';
  static const String kFastCdcShift = 'fastcdc.shift';
  static const String kFastCdcPdbPageSize = 'fastcdc.pdb_page_size';
  static const String kLibdeflateVersion = 'libdeflate.version';
  static const String kZipCompressionLevel = 'zip.compression_level';
  static const String kZipCanonicalSpec = 'zip.canonical_spec';
  static const String kZucchiniFormatVersion = 'zucchini.format_version';
  static const String kZucchiniRefBlockSize = 'zucchini.ref_block_size';
  static const String kZucchiniRefsCdcThreshold = 'zucchini.refs_cdc_threshold';
  static const String kPartitionThresholdBytes = 'partition.threshold_bytes';
  static const String kPartitionTargetSliceBytes =
      'partition.target_slice_bytes';
  static const String kZstdVersion = 'zstd.version';
  static const String kZstdChunkLevel = 'zstd.chunk_level';
  static const String kZstdDictSize = 'zstd.dict_size';
  static const String kHashChunk = 'hash.chunk';
  static const String kHashFile = 'hash.file';
  static const String kBuildCdcProfile = 'build.cdc_profile';
  static const String kBuildCompressionPreset = 'build.compression_preset';
  static const String kBuildProjectProfile = 'build.project_profile';
  static const String kBuildGitRevision = 'build.git_revision';
  static const String kBuildCreatedAtUtc = 'build.created_at_utc';
  static const String kBuildChannel = 'build.channel';

  /// libdeflate level that every unrolled `.jar` / `.zip` archive is
  /// canonically re-deflated at, whatever the build's compression profile.
  ///
  /// Part of the `zip.canonical_spec = v1` contract: clients re-roll archives
  /// at exactly this level to reproduce each archive's `finalHash`. Keeping it
  /// fixed across profiles means identical archives keep identical hashes
  /// (for example between `fast` master and `balanced` stable builds), and
  /// deployed clients keep verifying.
  static const int kCanonicalArchiveDeflateLevel = 9;

  /// Infers the compression preset name from [zstdChunkLevel].
  static String inferCompressionPreset(int zstdChunkLevel) {
    if (zstdChunkLevel <= 9) return 'fast';
    if (zstdChunkLevel <= 18) return 'balanced';
    return 'ultra';
  }

  static void _applyFastCdcOverrides(
    Map<String, String> map, {
    String? gearSeed,
    int? minSize,
    int? avgSize,
    int? maxSize,
    String? maskS,
    String? maskL,
    int? shift,
    int? pdbPageSize,
    Map<String, String>? overrides,
  }) {
    if (gearSeed != null) map[kFastCdcGearSeed] = gearSeed;
    if (minSize != null) map[kFastCdcMinSize] = '$minSize';
    if (avgSize != null) map[kFastCdcAvgSize] = '$avgSize';
    if (maxSize != null) map[kFastCdcMaxSize] = '$maxSize';
    if (maskS != null) map[kFastCdcMaskS] = maskS;
    if (maskL != null) map[kFastCdcMaskL] = maskL;
    if (shift != null) map[kFastCdcShift] = '$shift';
    if (pdbPageSize != null) map[kFastCdcPdbPageSize] = '$pdbPageSize';
    if (overrides != null && overrides.isNotEmpty) map.addAll(overrides);
  }

  /// Constructs the canonical build info-block map for a CI build or packfile.
  ///
  /// Every `fastcdc.*` key comes from [fastCdcConfig] (production defaults
  /// when null). The per-field `fastCdc*` arguments override single keys
  /// verbatim. When only chunk sizes are given, the masks are derived from
  /// the average size exactly like [FastCdcConfig.fromInfoBlock] derives
  /// absent masks, so the block always round-trips.
  ///
  /// [zipCompressionLevel] records the libdeflate level archive members are
  /// canonicalized at, which is [kCanonicalArchiveDeflateLevel] for every
  /// build.
  static Map<String, String> createDefault({
    int zstdChunkLevel = 3,
    int zipCompressionLevel = kCanonicalArchiveDeflateLevel,
    int zstdDictSize = 112640,
    FastCdcConfig? fastCdcConfig,
    String? cdcProfile,
    String? compressionPreset,
    String? projectProfile,
    String? gitRevision,
    String? channel,
    DateTime? createdAtUtc,
    int? fastCdcMinSize,
    int? fastCdcAvgSize,
    int? fastCdcMaxSize,
    String? fastCdcMaskS,
    String? fastCdcMaskL,
    int? fastCdcShift,
    int? fastCdcPdbPageSize,
    String? fastCdcGearSeed,
    String? libdeflateVersion,
    String? zstdVersion,
    Map<String, String>? overrides,
  }) {
    final fastCdc =
        fastCdcConfig ??
        FastCdcConfig.withDerivedMasks(
          minSize: fastCdcMinSize ?? FastCDC.defaultMinSize,
          avgSize: fastCdcAvgSize ?? FastCDC.defaultAvgSize,
          maxSize: fastCdcMaxSize ?? FastCDC.defaultMaxSize,
        );
    final map = <String, String>{
      ...fastCdc.toInfoBlockEntries(),
      kBuildCompressionPreset:
          compressionPreset ?? inferCompressionPreset(zstdChunkLevel),
      if (projectProfile != null && projectProfile.isNotEmpty)
        kBuildProjectProfile: projectProfile,
      if (gitRevision != null && gitRevision.isNotEmpty)
        kBuildGitRevision: gitRevision,
      if (channel != null && channel.isNotEmpty) kBuildChannel: channel,
      if (createdAtUtc != null)
        kBuildCreatedAtUtc: createdAtUtc.toUtc().toIso8601String(),
      kLibdeflateVersion: libdeflateVersion ?? LibdeflateFfi.version,
      kZipCompressionLevel: '$zipCompressionLevel',
      kZipCanonicalSpec: 'v1',
      kZucchiniFormatVersion: 'ZREFS\x02',
      kZucchiniRefBlockSize: '4096',
      kZucchiniRefsCdcThreshold: '262144',
      kPartitionThresholdBytes: '52428800',
      kPartitionTargetSliceBytes: '16777216',
      kZstdVersion: zstdVersion ?? ZstdFfi.version,
      kZstdChunkLevel: '$zstdChunkLevel',
      kZstdDictSize: '$zstdDictSize',
      kHashChunk: 'xxh3-128',
      kHashFile: 'sha256',
    };
    _applyFastCdcOverrides(
      map,
      gearSeed: fastCdcGearSeed,
      minSize: fastCdcMinSize,
      avgSize: fastCdcAvgSize,
      maxSize: fastCdcMaxSize,
      maskS: fastCdcMaskS,
      maskL: fastCdcMaskL,
      shift: fastCdcShift,
      pdbPageSize: fastCdcPdbPageSize,
      overrides: overrides,
    );
    map[kBuildCdcProfile] =
        cdcProfile ??
        map[kBuildCdcProfile] ??
        FastCdcConfig.fromInfoBlock(map).profileName;
    return map;
  }
}

/// FastCDC chunking parameters resolved dynamically from a manifest or packfile `info_block`.
///
/// Instances have value semantics: two configs are equal when all eight
/// chunking parameters ([minSize], [avgSize], [maxSize], [maskS], [maskL],
/// [gearSeed], [shift], [pdbPageSize]) match, regardless of how they were
/// constructed or whether a Gear table is cached.
class FastCdcConfig {
  static const int minAllowedChunkSize = 64;
  static const int maxAllowedChunkSize = 64 * 1024 * 1024;
  static const int minAllowedPdbPageSize = 512;
  static const int maxAllowedPdbPageSize = 65536;
  static const int minAllowedShift = 0;
  static const int maxAllowedShift = 63;

  /// Production baseline (`4096 / 32768 / 262144`, `0x7fff / 0x0fff`, shift
  /// 16): an empirical ~24 KiB mean chunk size.
  static const FastCdcConfig t0 = FastCdcConfig();

  /// Alias for [t0] named by its ~24 KiB empirical mean chunk size.
  static const FastCdcConfig c24k = t0;

  /// NC-2 sweep profile around a 32 KiB target (~34.6 KiB empirical mean).
  static const FastCdcConfig c32k = FastCdcConfig(
    minSize: 8192,
    avgSize: 26949,
    maxSize: 131072,
    maskS: 0x1FFFF,
    maskL: 0x1FFF,
  );

  /// NC-2 sweep profile around a 16 KiB target (~17.3 KiB empirical mean).
  static const FastCdcConfig c16k = FastCdcConfig(
    minSize: 4096,
    avgSize: 13474,
    maxSize: 65536,
    maskS: 0xFFFF,
    maskL: 0x0FFF,
  );

  /// NC-2 sweep profile around a 12 KiB target (~13.8 KiB empirical mean).
  static const FastCdcConfig c12k = FastCdcConfig(
    minSize: 3072,
    avgSize: 10106,
    maxSize: 49152,
    maskS: 0xFFFF,
    maskL: 0x0FFF,
  );

  /// NC-2 sweep profile around an 8 KiB target (~8.6 KiB empirical mean).
  static const FastCdcConfig c8k = FastCdcConfig(
    minSize: 2048,
    avgSize: 6737,
    maxSize: 32768,
    maskS: 0x7FFF,
    maskL: 0x07FF,
  );

  /// NC-2 sweep profile around a 4 KiB target (~4.2 KiB empirical mean).
  static const FastCdcConfig c4k = FastCdcConfig(
    minSize: 1024,
    avgSize: 3369,
    maxSize: 16384,
    maskS: 0x3FFF,
    maskL: 0x03FF,
  );

  /// NC-2 sweep profile around a 2 KiB target (~2.1 KiB empirical mean).
  static const FastCdcConfig c2k = FastCdcConfig(
    minSize: 512,
    avgSize: 1684,
    maxSize: 8192,
    maskS: 0x1FFF,
    maskL: 0x01FF,
  );

  /// Named profiles accepted by `--cdc-profile`.
  static const Map<String, FastCdcConfig> namedProfiles = {
    't0': t0,
    'c32k': c32k,
    'c24k': c24k,
    'c16k': c16k,
    'c12k': c12k,
    'c8k': c8k,
    'c4k': c4k,
    'c2k': c2k,
  };

  /// The canonical profile name (e.g. `'t0'`, `'c8k'`, `'c16k'`), or `'custom'`.
  String get profileName {
    if (this == FastCdcConfig.t0) return 't0';
    for (final entry in namedProfiles.entries) {
      if (entry.value == this) return entry.key;
    }
    return 'custom';
  }

  final int minSize;
  final int avgSize;
  final int maxSize;
  final int maskS;
  final int maskL;
  final int gearSeed;
  final int shift;
  final int pdbPageSize;
  final Uint64List? _gearTable;

  const FastCdcConfig({
    this.minSize = FastCDC.defaultMinSize,
    this.avgSize = FastCDC.defaultAvgSize,
    this.maxSize = FastCDC.defaultMaxSize,
    this.maskS = FastCDC.defaultMaskS,
    this.maskL = FastCDC.defaultMaskL,
    this.gearSeed = FastCDC.defaultGearSeed,
    this.shift = FastCDC.defaultShift,
    this.pdbPageSize = FastCDC.msfPageSize4k,
  }) : _gearTable = null;

  const FastCdcConfig._(
    this._gearTable, {
    required this.minSize,
    required this.avgSize,
    required this.maxSize,
    required this.maskS,
    required this.maskL,
    required this.gearSeed,
    required this.shift,
    required this.pdbPageSize,
  });

  /// Creates a config for the given chunk sizes whose masks are derived from
  /// [avgSize] with [deriveMasks] (production masks for production sizes).
  factory FastCdcConfig.withDerivedMasks({
    required int minSize,
    required int avgSize,
    required int maxSize,
  }) {
    final (maskS, maskL) = deriveMasks(avgSize);
    return FastCdcConfig(
      minSize: minSize,
      avgSize: avgSize,
      maxSize: maxSize,
      maskS: maskS,
      maskL: maskL,
    );
  }

  /// Precomputed 256-entry 64-bit Gear lookup table for [gearSeed].
  Uint64List get gearTable =>
      _gearTable ??
      (gearSeed == FastCDC.defaultGearSeed
          ? FastCDC.gearTable
          : FastCDC.buildGearTable(gearSeed));

  /// Derives `(maskS, maskL)` for [avgSize] the way the built-in profiles
  /// pair them: `b = round(log2(avgSize))` bits for the small-phase mask and
  /// `b - 3` bits for the large-phase mask (32 KiB -> `0x7fff / 0x0fff`,
  /// 4 KiB -> `0x0fff / 0x01ff`, 64 KiB -> `0xffff / 0x1fff`).
  ///
  /// Only used when an info block or caller supplies chunk sizes without
  /// explicit masks; tuned profiles (for example [c8k]) always record their
  /// masks explicitly.
  static (int maskS, int maskL) deriveMasks(int avgSize) {
    if (avgSize == FastCDC.defaultAvgSize) {
      return (FastCDC.defaultMaskS, FastCDC.defaultMaskL);
    }
    final clamped = avgSize.clamp(minAllowedChunkSize, maxAllowedChunkSize);
    var bits = clamped.bitLength - 1;
    // Round up when avgSize >= 2^(bits + 0.5), i.e. avgSize^2 >= 2^(2*bits + 1).
    if (clamped * clamped >= 1 << (2 * bits + 1)) bits++;
    final smallBits = bits;
    final largeBits = bits > 4 ? bits - 3 : 1;
    return ((1 << smallBits) - 1, (1 << largeBits) - 1);
  }

  /// Formats [mask] as canonical lowercase hex padded to at least 4 digits
  /// (`0x7fff`, `0x0fff`, `0x07ff`, `0x1ffff`).
  static String formatMaskHex(int mask) =>
      '0x${_unsignedHex(mask).padLeft(4, '0')}';

  /// Formats [seed] as canonical 16-digit lowercase unsigned hex
  /// (`0x853c49e6748fea9b`).
  static String formatGearSeedHex(int seed) =>
      '0x${_unsignedHex(seed).padLeft(16, '0')}';

  static String _unsignedHex(int value) => value >= 0
      ? value.toRadixString(16)
      : BigInt.from(value).toUnsigned(64).toRadixString(16);

  static bool _areValidChunkSizes(int minSize, int avgSize, int maxSize) =>
      minSize >= minAllowedChunkSize &&
      avgSize >= minSize &&
      maxSize >= avgSize &&
      maxSize <= maxAllowedChunkSize;

  static bool _isValidPdbPageSize(int pageSize) =>
      pageSize >= minAllowedPdbPageSize &&
      pageSize <= maxAllowedPdbPageSize &&
      (pageSize & (pageSize - 1)) == 0;

  static int _unsignedBitLength(int mask) => mask < 0 ? 64 : mask.bitLength;

  static bool _isValidShift(int shift, int maskS, int maskL) =>
      shift >= minAllowedShift &&
      shift <= maxAllowedShift &&
      shift + _unsignedBitLength(maskS) <= 64 &&
      shift + _unsignedBitLength(maskL) <= 64;

  static (int minSize, int avgSize, int maxSize) _sanitizeChunkSizes(
    int rawMin,
    int rawAvg,
    int rawMax,
  ) {
    if (_areValidChunkSizes(rawMin, rawAvg, rawMax)) {
      return (rawMin, rawAvg, rawMax);
    }
    return (
      FastCDC.defaultMinSize,
      FastCDC.defaultAvgSize,
      FastCDC.defaultMaxSize,
    );
  }

  static int _sanitizePdbPageSize(int rawPageSize) =>
      _isValidPdbPageSize(rawPageSize) ? rawPageSize : FastCDC.msfPageSize4k;

  static int _sanitizeShift(int? rawShift, int maskS, int maskL) =>
      (rawShift != null && _isValidShift(rawShift, maskS, maskL))
      ? rawShift
      : FastCDC.defaultShift;

  /// Describes why this config cannot drive [FastCDC.computeBoundaries], or
  /// returns `null` when every parameter is within bounds.
  String? get validationError {
    if (!_areValidChunkSizes(minSize, avgSize, maxSize)) {
      return 'chunk sizes must satisfy '
          '$minAllowedChunkSize <= min <= avg <= max <= $maxAllowedChunkSize '
          '(got min=$minSize, avg=$avgSize, max=$maxSize)';
    }
    if (maskS == 0 || maskL == 0) {
      return 'masks must be non-zero (got mask_s=${formatMaskHex(maskS)}, '
          'mask_l=${formatMaskHex(maskL)})';
    }
    if (!_isValidShift(shift, maskS, maskL)) {
      return 'shift must be in $minAllowedShift..$maxAllowedShift with '
          'shift + mask bits <= 64 (got shift=$shift)';
    }
    if (!_isValidPdbPageSize(pdbPageSize)) {
      return 'pdb page size must be a power of two in '
          '$minAllowedPdbPageSize..$maxAllowedPdbPageSize (got $pdbPageSize)';
    }
    return null;
  }

  static bool _hasAnyFastCdcKey(Map<String, String> infoBlock) {
    for (final key in infoBlock.keys) {
      if (key.startsWith('fastcdc.')) return true;
    }
    return false;
  }

  /// Parses FastCDC parameters from [infoBlock], falling back to [fallback]
  /// when no `fastcdc.*` keys are recorded or when [infoBlock] is empty.
  ///
  /// Explicit `mask_s` / `mask_l` values are kept verbatim (legacy `0x7ff8` /
  /// `0x3ff8` masks of default-sized blocks map to the canonical masks). When a
  /// block carries non-default sizes without masks, the masks are derived from
  /// the average size with [deriveMasks] instead of reusing the 32 KiB
  /// production masks.
  factory FastCdcConfig.fromInfoBlock(
    Map<String, String>? infoBlock, {
    FastCdcConfig fallback = FastCdcConfig.t0,
  }) {
    if (infoBlock == null || !_hasAnyFastCdcKey(infoBlock)) {
      return fallback;
    }
    final rawMin =
        parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcMinSize]) ??
        FastCDC.defaultMinSize;
    final rawAvg =
        parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcAvgSize]) ??
        FastCDC.defaultAvgSize;
    final rawMax =
        parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcMaxSize]) ??
        FastCDC.defaultMaxSize;
    final (minSize, avgSize, maxSize) = _sanitizeChunkSizes(
      rawMin,
      rawAvg,
      rawMax,
    );

    final rawPdb =
        parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcPdbPageSize]) ??
        FastCDC.msfPageSize4k;
    final pdbPageSize = _sanitizePdbPageSize(rawPdb);

    final parsedMaskS = parseFlexibleInt(
      infoBlock[BuildInfoBlock.kFastCdcMaskS],
    );
    final parsedMaskL = parseFlexibleInt(
      infoBlock[BuildInfoBlock.kFastCdcMaskL],
    );

    final bool isDefaultSizes =
        minSize == FastCDC.defaultMinSize &&
        avgSize == FastCDC.defaultAvgSize &&
        maxSize == FastCDC.defaultMaxSize;
    final bool isLegacyBlock = !infoBlock.containsKey(
      BuildInfoBlock.kFastCdcVersion,
    );
    final (derivedMaskS, derivedMaskL) = deriveMasks(avgSize);

    final int maskS = _resolveMask(
      parsedMaskS,
      isDefaultSizes: isDefaultSizes,
      isLegacyBlock: isLegacyBlock,
      legacyDefault: 0x7ff8,
      canonicalDefault: FastCDC.defaultMaskS,
      derivedMask: derivedMaskS,
    );
    final int maskL = _resolveMask(
      parsedMaskL,
      isDefaultSizes: isDefaultSizes,
      isLegacyBlock: isLegacyBlock,
      legacyDefault: 0x3ff8,
      canonicalDefault: FastCDC.defaultMaskL,
      derivedMask: derivedMaskL,
    );

    final int gearSeed =
        parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcGearSeed]) ??
        FastCDC.defaultGearSeed;
    final int shift = _sanitizeShift(
      parseFlexibleInt(infoBlock[BuildInfoBlock.kFastCdcShift]),
      maskS,
      maskL,
    );

    return FastCdcConfig._(
      gearSeed == FastCDC.defaultGearSeed
          ? FastCDC.gearTable
          : FastCDC.buildGearTable(gearSeed),
      minSize: minSize,
      avgSize: avgSize,
      maxSize: maxSize,
      maskS: maskS,
      maskL: maskL,
      gearSeed: gearSeed,
      shift: shift,
      pdbPageSize: pdbPageSize,
    );
  }

  static int _resolveMask(
    int? parsedMask, {
    required bool isDefaultSizes,
    required bool isLegacyBlock,
    required int legacyDefault,
    required int canonicalDefault,
    required int derivedMask,
  }) {
    if (parsedMask == null ||
        parsedMask <= 0 ||
        parsedMask.bitLength + minAllowedShift > 64) {
      return isDefaultSizes ? canonicalDefault : derivedMask;
    }
    if (isDefaultSizes &&
        ((isLegacyBlock && parsedMask == legacyDefault) ||
            parsedMask == canonicalDefault)) {
      return canonicalDefault;
    }
    return parsedMask;
  }

  bool get isDefault =>
      minSize == FastCDC.defaultMinSize &&
      avgSize == FastCDC.defaultAvgSize &&
      maxSize == FastCDC.defaultMaxSize &&
      maskS == FastCDC.defaultMaskS &&
      maskL == FastCDC.defaultMaskL &&
      gearSeed == FastCDC.defaultGearSeed &&
      shift == FastCDC.defaultShift &&
      pdbPageSize == FastCDC.msfPageSize4k;

  /// The canonical `fastcdc.*` info-block entries for this config: the
  /// algorithm version plus all eight chunking parameters, with masks and
  /// gear seed as canonical lowercase hex ([formatMaskHex],
  /// [formatGearSeedHex]).
  Map<String, String> toInfoBlockEntries() => {
    BuildInfoBlock.kFastCdcVersion: 'fastcdc64-gear-v1',
    BuildInfoBlock.kFastCdcGearSeed: formatGearSeedHex(gearSeed),
    BuildInfoBlock.kFastCdcMinSize: '$minSize',
    BuildInfoBlock.kFastCdcAvgSize: '$avgSize',
    BuildInfoBlock.kFastCdcMaxSize: '$maxSize',
    BuildInfoBlock.kFastCdcMaskS: formatMaskHex(maskS),
    BuildInfoBlock.kFastCdcMaskL: formatMaskHex(maskL),
    BuildInfoBlock.kFastCdcShift: '$shift',
    BuildInfoBlock.kFastCdcPdbPageSize: '$pdbPageSize',
  };

  Map<String, int> toJson() => {
    'minSize': minSize,
    'avgSize': avgSize,
    'maxSize': maxSize,
    'maskS': maskS,
    'maskL': maskL,
    'gearSeed': gearSeed,
    'shift': shift,
    'pdbPageSize': pdbPageSize,
  };

  factory FastCdcConfig.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const FastCdcConfig();
    final rawMin = (json['minSize'] as int?) ?? FastCDC.defaultMinSize;
    final rawAvg = (json['avgSize'] as int?) ?? FastCDC.defaultAvgSize;
    final rawMax = (json['maxSize'] as int?) ?? FastCDC.defaultMaxSize;
    final (minSize, avgSize, maxSize) = _sanitizeChunkSizes(
      rawMin,
      rawAvg,
      rawMax,
    );
    final bool isDefaultSizes =
        minSize == FastCDC.defaultMinSize &&
        avgSize == FastCDC.defaultAvgSize &&
        maxSize == FastCDC.defaultMaxSize;
    final (derivedMaskS, derivedMaskL) = deriveMasks(avgSize);
    final rawPdb = (json['pdbPageSize'] as int?) ?? FastCDC.msfPageSize4k;
    final maskS = _resolveMask(
      json['maskS'] as int?,
      isDefaultSizes: isDefaultSizes,
      isLegacyBlock: false,
      legacyDefault: 0x7ff8,
      canonicalDefault: FastCDC.defaultMaskS,
      derivedMask: derivedMaskS,
    );
    final maskL = _resolveMask(
      json['maskL'] as int?,
      isDefaultSizes: isDefaultSizes,
      isLegacyBlock: false,
      legacyDefault: 0x3ff8,
      canonicalDefault: FastCDC.defaultMaskL,
      derivedMask: derivedMaskL,
    );
    final gearSeed = (json['gearSeed'] as int?) ?? FastCDC.defaultGearSeed;
    return FastCdcConfig._(
      gearSeed == FastCDC.defaultGearSeed
          ? FastCDC.gearTable
          : FastCDC.buildGearTable(gearSeed),
      minSize: minSize,
      avgSize: avgSize,
      maxSize: maxSize,
      maskS: maskS,
      maskL: maskL,
      gearSeed: gearSeed,
      shift: _sanitizeShift(json['shift'] as int?, maskS, maskL),
      pdbPageSize: _sanitizePdbPageSize(rawPdb),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FastCdcConfig &&
          minSize == other.minSize &&
          avgSize == other.avgSize &&
          maxSize == other.maxSize &&
          maskS == other.maskS &&
          maskL == other.maskL &&
          gearSeed == other.gearSeed &&
          shift == other.shift &&
          pdbPageSize == other.pdbPageSize;

  @override
  int get hashCode => Object.hash(
    minSize,
    avgSize,
    maxSize,
    maskS,
    maskL,
    gearSeed,
    shift,
    pdbPageSize,
  );

  @override
  String toString() =>
      'FastCdcConfig(min: $minSize, avg: $avgSize, max: $maxSize, '
      'maskS: ${formatMaskHex(maskS)}, maskL: ${formatMaskHex(maskL)}, '
      'shift: $shift, gearSeed: ${formatGearSeedHex(gearSeed)}, '
      'pdbPageSize: $pdbPageSize)';
}
