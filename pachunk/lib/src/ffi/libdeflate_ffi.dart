// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// ignore_for_file: camel_case_types, non_constant_identifier_names

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library_loader.dart';

// C function signatures for libdeflate
typedef _deflate_alloc_compressor_c = Pointer<Void> Function(
  Int32 compressionLevel,
);
typedef _deflate_alloc_compressor_dart = Pointer<Void> Function(
  int compressionLevel,
);

typedef _deflate_free_compressor_c = Void Function(Pointer<Void> compressor);
typedef _deflate_free_compressor_dart = void Function(Pointer<Void> compressor);

typedef _deflate_compress_c = Size Function(
  Pointer<Void> compressor,
  Pointer<Void> inData,
  Size inNbytes,
  Pointer<Void> outData,
  Size outNbytesAvailability,
);
typedef _deflate_compress_dart = int Function(
  Pointer<Void> compressor,
  Pointer<Void> inData,
  int inNbytes,
  Pointer<Void> outData,
  int outNbytesAvailability,
);

typedef _deflate_compress_bound_c = Size Function(
  Pointer<Void> compressor,
  Size inNbytes,
);
typedef _deflate_compress_bound_dart = int Function(
  Pointer<Void> compressor,
  int inNbytes,
);

typedef _deflate_alloc_decompressor_c = Pointer<Void> Function();
typedef _deflate_alloc_decompressor_dart = Pointer<Void> Function();

typedef _deflate_free_decompressor_c = Void Function(
  Pointer<Void> decompressor,
);
typedef _deflate_free_decompressor_dart = void Function(
  Pointer<Void> decompressor,
);

typedef _deflate_decompress_c = Int32 Function(
  Pointer<Void> decompressor,
  Pointer<Void> inData,
  Size inNbytes,
  Pointer<Void> outData,
  Size outNbytesAvailability,
  Pointer<Size> actualOutNbytesRet,
);
typedef _deflate_decompress_dart = int Function(
  Pointer<Void> decompressor,
  Pointer<Void> inData,
  int inNbytes,
  Pointer<Void> outData,
  int outNbytesAvailability,
  Pointer<Size> actualOutNbytesRet,
);

typedef _deflate_crc32_c = Uint32 Function(
  Uint32 crc,
  Pointer<Void> buffer,
  Size len,
);
typedef _deflate_crc32_dart = int Function(
  int crc,
  Pointer<Void> buffer,
  int len,
);

typedef _deflate_adler32_c = Uint32 Function(
  Uint32 adler,
  Pointer<Void> buffer,
  Size len,
);
typedef _deflate_adler32_dart = int Function(
  int adler,
  Pointer<Void> buffer,
  int len,
);

/// Thrown when a libdeflate decompression call reports a non-zero result code
/// or produces an output size that differs from the expected size.
///
/// [status] is the libdeflate result code: `1` (`LIBDEFLATE_BAD_DATA`),
/// `2` (`LIBDEFLATE_SHORT_OUTPUT`), or `3` (`LIBDEFLATE_INSUFFICIENT_SPACE`).
class LibdeflateException extends StateError {
  /// The libdeflate result code that caused this exception.
  final int status;

  LibdeflateException(this.status, super.message);
}

/// Resolves a compress function and its matching bound function, either of
/// which may be unavailable in the loaded library.
typedef _CompressFns = (
  _deflate_compress_dart? compress,
  _deflate_compress_bound_dart? bound,
);

/// High-performance in-process bindings to libdeflate via Dart FFI.
/// Provides 2x-3x faster Deflate/Zlib/Gzip compression and decompression
/// along with SIMD-accelerated CRC32 and Adler32 checksums.
class LibdeflateFfi {
  static DynamicLibrary? _lib;
  static bool _initialized = false;

  /// Whether [_lib] was loaded from a bundled (version-pinned) location rather
  /// than a system library of unknown version.
  static bool _isBundled = false;

  static late _deflate_alloc_compressor_dart _allocCompressor;
  static late _deflate_free_compressor_dart _freeCompressor;
  static late _deflate_compress_dart _deflateCompress;
  static late _deflate_compress_bound_dart _deflateCompressBound;

  static _deflate_compress_dart? _zlibCompress;
  static _deflate_compress_bound_dart? _zlibCompressBound;
  static _deflate_compress_dart? _gzipCompress;
  static _deflate_compress_bound_dart? _gzipCompressBound;

  static late _deflate_alloc_decompressor_dart _allocDecompressor;
  static late _deflate_free_decompressor_dart _freeDecompressor;
  static late _deflate_decompress_dart _deflateDecompress;
  static _deflate_decompress_dart? _zlibDecompress;
  static _deflate_decompress_dart? _gzipDecompress;

  static _deflate_crc32_dart? _crc32;
  static _deflate_adler32_dart? _adler32;

  // Cached isolate-local handles
  static final Map<int, Pointer<Void>> _cachedCompressors = {};
  static Pointer<Void>? _cachedDecompressor;

  /// Default upper bound on decompressed output size (512 MiB).
  static const int _kDefaultMaxOutputSize = 512 * 1024 * 1024;

  /// Canonical bundled libdeflate version string (`LIBDEFLATE_VERSION_STRING` in `libdeflate.h`).
  static const String kDefaultVersion = '1.23';

  /// Version string reported when bound to a system libdeflate whose version
  /// cannot be determined.
  static const String _kSystemUnknownVersion = 'system-unknown';

  /// Optional test override for simulating `libdeflate` version mismatches.
  static String? debugVersionOverride;

  /// Active `libdeflate` version string used for Deflate recompression.
  ///
  /// Returns [kDefaultVersion] for the bundled library and `'system-unknown'`
  /// when bound to a system library, since its version may differ.
  static String get version {
    final override = debugVersionOverride;
    if (override != null) return override;
    if (!isAvailable) return kDefaultVersion;
    return _isBundled ? kDefaultVersion : _kSystemUnknownVersion;
  }

  static bool get isAvailable {
    _init();
    return _lib != null;
  }

  static bool get isCrc32Available {
    _init();
    return _lib != null && _crc32 != null;
  }

  static void _init() {
    if (_initialized) return;
    _initialized = true;

    final handle = loadNativeLibrary(
      envVar: 'LIBDEFLATE_PATH',
      bazelSubdir: 'third_party/libdeflate',
      libraryNames: const [
        'libdeflate.dylib',
        'libdeflate.so',
        'libdeflate.so.0',
        'libdeflate.dll',
        'deflate.dll',
      ],
      systemPaths: _systemLibraryPaths(),
      tryBind: _tryBind,
    );
    _lib = handle?.lib;
    _isBundled = handle?.isBundled ?? false;
  }

  /// Absolute system library locations (plus bare sonames on Linux, which
  /// `dlopen` resolves through the trusted linker search path only).
  static List<String> _systemLibraryPaths() => [
    if (Platform.isLinux) ...const [
      '/usr/lib/x86_64-linux-gnu/libdeflate.so.0',
      '/usr/lib/x86_64-linux-gnu/libdeflate.so',
      '/usr/lib/aarch64-linux-gnu/libdeflate.so.0',
      '/usr/lib/aarch64-linux-gnu/libdeflate.so',
      '/usr/lib64/libdeflate.so.0',
      '/usr/lib64/libdeflate.so',
      '/usr/lib/libdeflate.so.0',
      '/usr/lib/libdeflate.so',
      'libdeflate.so.0',
      'libdeflate.so',
    ],
    if (Platform.isMacOS) ...const [
      '/opt/homebrew/lib/libdeflate.dylib',
      '/opt/homebrew/lib/libdeflate.0.dylib',
      '/usr/local/lib/libdeflate.dylib',
      '/usr/local/lib/libdeflate.0.dylib',
    ],
  ];

  /// Binds the required libdeflate symbols from [lib], then any optional ones.
  ///
  /// Returns `false` if a required symbol is missing.
  static bool _tryBind(DynamicLibrary lib) {
    try {
      _allocCompressor = lib
          .lookupFunction<
            _deflate_alloc_compressor_c,
            _deflate_alloc_compressor_dart
          >('libdeflate_alloc_compressor');
      _freeCompressor = lib
          .lookupFunction<
            _deflate_free_compressor_c,
            _deflate_free_compressor_dart
          >('libdeflate_free_compressor');
      _deflateCompress = lib
          .lookupFunction<_deflate_compress_c, _deflate_compress_dart>(
            'libdeflate_deflate_compress',
          );
      _deflateCompressBound = lib
          .lookupFunction<
            _deflate_compress_bound_c,
            _deflate_compress_bound_dart
          >('libdeflate_deflate_compress_bound');

      _allocDecompressor = lib
          .lookupFunction<
            _deflate_alloc_decompressor_c,
            _deflate_alloc_decompressor_dart
          >('libdeflate_alloc_decompressor');
      _freeDecompressor = lib
          .lookupFunction<
            _deflate_free_decompressor_c,
            _deflate_free_decompressor_dart
          >('libdeflate_free_decompressor');
      _deflateDecompress = lib
          .lookupFunction<_deflate_decompress_c, _deflate_decompress_dart>(
            'libdeflate_deflate_decompress',
          );

      // Verify that the loaded library can allocate and free a native
      // compressor context (rejecting both nullptr and legacy shim sentinels).
      final probeCtx = _allocCompressor(6);
      if (probeCtx == nullptr || probeCtx.address <= 0x1000) {
        return false;
      }
      final bound = _deflateCompressBound(probeCtx, 1);
      _freeCompressor(probeCtx);
      if (bound <= 0) {
        return false;
      }
    } catch (_) {
      return false;
    }
    _bindOptional(lib);
    return true;
  }

  /// Binds the optional zlib, gzip, CRC-32, and Adler-32 symbols from [lib],
  /// leaving any missing symbol as `null`.
  static void _bindOptional(DynamicLibrary lib) {
    _zlibCompress = _lookupOrNull(
      () => lib.lookupFunction<_deflate_compress_c, _deflate_compress_dart>(
        'libdeflate_zlib_compress',
      ),
    );
    _zlibCompressBound = _lookupOrNull(
      () =>
          lib.lookupFunction<
            _deflate_compress_bound_c,
            _deflate_compress_bound_dart
          >('libdeflate_zlib_compress_bound'),
    );
    _zlibDecompress = _lookupOrNull(
      () => lib.lookupFunction<_deflate_decompress_c, _deflate_decompress_dart>(
        'libdeflate_zlib_decompress',
      ),
    );
    _gzipCompress = _lookupOrNull(
      () => lib.lookupFunction<_deflate_compress_c, _deflate_compress_dart>(
        'libdeflate_gzip_compress',
      ),
    );
    _gzipCompressBound = _lookupOrNull(
      () =>
          lib.lookupFunction<
            _deflate_compress_bound_c,
            _deflate_compress_bound_dart
          >('libdeflate_gzip_compress_bound'),
    );
    _gzipDecompress = _lookupOrNull(
      () => lib.lookupFunction<_deflate_decompress_c, _deflate_decompress_dart>(
        'libdeflate_gzip_decompress',
      ),
    );
    _crc32 = _lookupOrNull(
      () => lib.lookupFunction<_deflate_crc32_c, _deflate_crc32_dart>(
        'libdeflate_crc32',
      ),
    );
    _adler32 = _lookupOrNull(
      () => lib.lookupFunction<_deflate_adler32_c, _deflate_adler32_dart>(
        'libdeflate_adler32',
      ),
    );
  }

  /// Returns the result of [lookup], or `null` if the symbol is missing.
  static T? _lookupOrNull<T>(T Function() lookup) {
    try {
      return lookup();
    } catch (_) {
      return null;
    }
  }

  static Pointer<Void> _getCompressor(int level) {
    final clampedLevel = level.clamp(1, 12);
    final cached = _cachedCompressors[clampedLevel];
    if (cached != null) return cached;
    final ctx = _allocCompressor(clampedLevel);
    if (ctx == nullptr) {
      throw StateError('Native context allocation failed');
    }
    return _cachedCompressors[clampedLevel] = ctx;
  }

  static Pointer<Void> _getDecompressor() {
    final cached = _cachedDecompressor;
    if (cached != null && cached != nullptr) return cached;
    final ctx = _allocDecompressor();
    if (ctx == nullptr) {
      throw StateError('Native context allocation failed');
    }
    return _cachedDecompressor = ctx;
  }

  /// Frees cached isolate-local compressors and decompressor handles.
  static void freeContext() {
    for (final c in _cachedCompressors.values) {
      if (c != nullptr) {
        try {
          _freeCompressor(c);
        } catch (_) {}
      }
    }
    _cachedCompressors.clear();

    if (_cachedDecompressor != null && _cachedDecompressor != nullptr) {
      try {
        _freeDecompressor(_cachedDecompressor!);
      } catch (_) {}
      _cachedDecompressor = null;
    }
  }

  /// Computes fast hardware-accelerated CRC-32 checksum.
  static int crc32(Uint8List data, [int initialCrc = 0]) {
    if (data.isEmpty) return initialCrc;
    _init();
    if (_crc32 == null) {
      throw StateError('libdeflate_crc32 is not available');
    }

    final ptr = malloc<Uint8>(data.length);
    try {
      ptr.asTypedList(data.length).setAll(0, data);
      return _crc32!(initialCrc, ptr.cast<Void>(), data.length);
    } finally {
      malloc.free(ptr);
    }
  }

  /// Computes fast hardware-accelerated CRC-32 checksum directly on a native [ptr] without copying.
  static int crc32Pointer(
    Pointer<Uint8> ptr,
    int length, [
    int initialCrc = 0,
  ]) {
    if (length == 0 || ptr == nullptr) return initialCrc;
    _init();
    if (_crc32 == null) {
      throw StateError('libdeflate_crc32 is not available');
    }
    return _crc32!(initialCrc, ptr.cast<Void>(), length);
  }

  /// Computes fast hardware-accelerated Adler-32 checksum.
  static int adler32(Uint8List data, [int initialAdler = 1]) {
    if (data.isEmpty) return initialAdler;
    _init();
    if (_adler32 == null) {
      throw StateError('libdeflate_adler32 is not available');
    }

    final ptr = malloc<Uint8>(data.length);
    try {
      ptr.asTypedList(data.length).setAll(0, data);
      return _adler32!(initialAdler, ptr.cast<Void>(), data.length);
    } finally {
      malloc.free(ptr);
    }
  }

  /// Compresses [uncompressed] bytes using raw Deflate (as used in .zip / .jar entries).
  static Uint8List deflateCompress(Uint8List uncompressed, {int level = 9}) =>
      _compressBytes(
        uncompressed,
        level,
        'libdeflate_deflate_compress',
        () => (_deflateCompress, _deflateCompressBound),
      );

  /// Compresses native [srcPtr] of [length] bytes using raw Deflate directly into a
  /// tight native `malloc` buffer and returns `(address, length)` without allocating a Dart [Uint8List].
  static ({int address, int length}) deflateCompressToOffHeap(
    Pointer<Uint8> srcPtr,
    int length, {
    int level = 9,
  }) {
    if (length == 0 || srcPtr == nullptr) return (address: 0, length: 0);
    _requireLibrary();

    final compressor = _getCompressor(level);
    final maxDstSize = _deflateCompressBound(compressor, length);
    final dstPtr = malloc<Uint8>(maxDstSize);
    bool transferred = false;

    try {
      final result = _deflateCompress(
        compressor,
        srcPtr.cast<Void>(),
        length,
        dstPtr.cast<Void>(),
        maxDstSize,
      );

      if (result == 0) {
        throw StateError('libdeflate compression failed');
      }

      if (result == maxDstSize) {
        transferred = true;
        return (address: dstPtr.address, length: result);
      }

      final tightPtr = malloc<Uint8>(result);
      tightPtr.asTypedList(result).setAll(0, dstPtr.asTypedList(result));
      return (address: tightPtr.address, length: result);
    } finally {
      if (!transferred) {
        malloc.free(dstPtr);
      }
    }
  }

  /// Decompresses raw Deflate bytes into an output buffer of [uncompressedSize] bytes.
  ///
  /// Throws a [RangeError] if [uncompressedSize] is negative or exceeds
  /// [maxOutputSize], and a [LibdeflateException] if libdeflate reports an
  /// error or the output size differs from [uncompressedSize].
  static Uint8List deflateDecompress(
    Uint8List compressed,
    int uncompressedSize, {
    int maxOutputSize = _kDefaultMaxOutputSize,
  }) => _decompressBytes(
    compressed,
    uncompressedSize,
    maxOutputSize,
    'libdeflate_deflate_decompress',
    () => _deflateDecompress,
  );

  /// Decompresses raw Deflate bytes directly from native [srcPtr] of [compressedLen]
  /// bytes into a newly allocated off-heap `malloc` buffer of [uncompressedSize] bytes
  /// without allocating or copying into Dart's GC heap.
  ///
  /// Throws a [RangeError] if [uncompressedSize] is negative or exceeds
  /// [maxOutputSize], and a [LibdeflateException] if libdeflate reports an
  /// error or the output size differs from [uncompressedSize].
  static ({int address, int length}) deflateDecompressPointerToOffHeap(
    Pointer<Uint8> srcPtr,
    int compressedLen,
    int uncompressedSize, {
    int maxOutputSize = _kDefaultMaxOutputSize,
  }) {
    _checkOutputSize(uncompressedSize, maxOutputSize);
    if (compressedLen <= 0 || uncompressedSize == 0 || srcPtr == nullptr) {
      return (address: 0, length: 0);
    }
    _requireLibrary();

    final decompressor = _getDecompressor();
    Pointer<Uint8> dstPtr = nullptr;
    Pointer<Size> actualSizePtr = nullptr;
    bool transferred = false;

    try {
      dstPtr = malloc<Uint8>(uncompressedSize);
      actualSizePtr = malloc<Size>();
      final result = _deflateDecompress(
        decompressor,
        srcPtr.cast<Void>(),
        compressedLen,
        dstPtr.cast<Void>(),
        uncompressedSize,
        actualSizePtr,
      );
      _checkDecompressResult(
        'libdeflate_deflate_decompress',
        result,
        actualSizePtr.value,
        uncompressedSize,
      );
      transferred = true;
      return (address: dstPtr.address, length: uncompressedSize);
    } finally {
      if (!transferred && dstPtr != nullptr) malloc.free(dstPtr);
      if (actualSizePtr != nullptr) malloc.free(actualSizePtr);
    }
  }

  /// Compresses [uncompressed] bytes with zlib header/footer using Libdeflate.
  static Uint8List zlibCompress(Uint8List uncompressed, {int level = 9}) =>
      _compressBytes(
        uncompressed,
        level,
        'libdeflate_zlib_compress',
        () => (_zlibCompress, _zlibCompressBound),
      );

  /// Decompresses zlib-framed bytes using Libdeflate.
  ///
  /// See [deflateDecompress] for size limits and error behavior.
  static Uint8List zlibDecompress(
    Uint8List compressed,
    int uncompressedSize, {
    int maxOutputSize = _kDefaultMaxOutputSize,
  }) => _decompressBytes(
    compressed,
    uncompressedSize,
    maxOutputSize,
    'libdeflate_zlib_decompress',
    () => _zlibDecompress,
  );

  /// Compresses [uncompressed] bytes with gzip header/footer using Libdeflate.
  static Uint8List gzipCompress(Uint8List uncompressed, {int level = 9}) =>
      _compressBytes(
        uncompressed,
        level,
        'libdeflate_gzip_compress',
        () => (_gzipCompress, _gzipCompressBound),
      );

  /// Decompresses gzip-framed bytes using Libdeflate.
  ///
  /// See [deflateDecompress] for size limits and error behavior.
  static Uint8List gzipDecompress(
    Uint8List compressed,
    int uncompressedSize, {
    int maxOutputSize = _kDefaultMaxOutputSize,
  }) => _decompressBytes(
    compressed,
    uncompressedSize,
    maxOutputSize,
    'libdeflate_gzip_decompress',
    () => _gzipDecompress,
  );

  /// Initializes the library and throws a [StateError] if it is unavailable.
  static void _requireLibrary() {
    _init();
    if (_lib == null) {
      throw StateError('libdeflate is not available');
    }
  }

  /// Compresses [uncompressed] at [level] with the compress and bound
  /// functions returned by [resolve], named [name] in error messages.
  ///
  /// [resolve] is only called once the library is loaded, so it may read
  /// `late` bindings.
  static Uint8List _compressBytes(
    Uint8List uncompressed,
    int level,
    String name,
    _CompressFns Function() resolve,
  ) {
    if (uncompressed.isEmpty) return Uint8List(0);
    _init();
    final (compress, bound) = _lib == null ? (null, null) : resolve();
    if (compress == null || bound == null) {
      throw StateError('$name is not available');
    }

    final compressor = _getCompressor(level);
    final maxDstSize = bound(compressor, uncompressed.length);
    Pointer<Uint8> srcPtr = nullptr;
    Pointer<Uint8> dstPtr = nullptr;

    try {
      srcPtr = malloc<Uint8>(uncompressed.length);
      dstPtr = malloc<Uint8>(maxDstSize);
      srcPtr.asTypedList(uncompressed.length).setAll(0, uncompressed);
      final result = compress(
        compressor,
        srcPtr.cast<Void>(),
        uncompressed.length,
        dstPtr.cast<Void>(),
        maxDstSize,
      );

      if (result == 0) {
        throw StateError('$name failed');
      }
      return Uint8List.fromList(dstPtr.asTypedList(result));
    } finally {
      if (srcPtr != nullptr) malloc.free(srcPtr);
      if (dstPtr != nullptr) malloc.free(dstPtr);
    }
  }

  /// Decompresses [compressed] into exactly [uncompressedSize] bytes with the
  /// decompress function returned by [resolve], named [name] in error
  /// messages.
  ///
  /// [resolve] is only called once the library is loaded, so it may read
  /// `late` bindings.
  static Uint8List _decompressBytes(
    Uint8List compressed,
    int uncompressedSize,
    int maxOutputSize,
    String name,
    _deflate_decompress_dart? Function() resolve,
  ) {
    _checkOutputSize(uncompressedSize, maxOutputSize);
    if (uncompressedSize == 0) return Uint8List(0);
    _init();
    final decompress = _lib == null ? null : resolve();
    if (decompress == null) {
      throw StateError('$name is not available');
    }
    if (compressed.isEmpty) {
      throw LibdeflateException(_kBadData, '$name failed: empty input');
    }

    final decompressor = _getDecompressor();
    Pointer<Uint8> srcPtr = nullptr;
    Pointer<Uint8> dstPtr = nullptr;
    Pointer<Size> actualSizePtr = nullptr;

    try {
      srcPtr = malloc<Uint8>(compressed.length);
      dstPtr = malloc<Uint8>(uncompressedSize);
      actualSizePtr = malloc<Size>();
      srcPtr.asTypedList(compressed.length).setAll(0, compressed);
      final result = decompress(
        decompressor,
        srcPtr.cast<Void>(),
        compressed.length,
        dstPtr.cast<Void>(),
        uncompressedSize,
        actualSizePtr,
      );
      _checkDecompressResult(
        name,
        result,
        actualSizePtr.value,
        uncompressedSize,
      );
      return Uint8List.fromList(dstPtr.asTypedList(uncompressedSize));
    } finally {
      if (srcPtr != nullptr) malloc.free(srcPtr);
      if (dstPtr != nullptr) malloc.free(dstPtr);
      if (actualSizePtr != nullptr) malloc.free(actualSizePtr);
    }
  }

  /// `LIBDEFLATE_BAD_DATA` result code.
  static const int _kBadData = 1;

  /// `LIBDEFLATE_SHORT_OUTPUT` result code (fewer bytes than expected).
  static const int _kShortOutput = 2;

  /// Throws a [RangeError] unless `0 <= uncompressedSize <= maxOutputSize`.
  static void _checkOutputSize(int uncompressedSize, int maxOutputSize) {
    if (uncompressedSize < 0 || uncompressedSize > maxOutputSize) {
      throw RangeError.range(
        uncompressedSize,
        0,
        maxOutputSize,
        'uncompressedSize',
      );
    }
  }

  /// Throws a [LibdeflateException] if [result] is a non-zero libdeflate
  /// status or [actualSize] differs from [expectedSize].
  static void _checkDecompressResult(
    String name,
    int result,
    int actualSize,
    int expectedSize,
  ) {
    if (result != 0) {
      throw LibdeflateException(result, '$name failed with code $result');
    }
    if (actualSize != expectedSize) {
      throw LibdeflateException(
        _kShortOutput,
        '$name produced $actualSize bytes, expected $expectedSize',
      );
    }
  }
}

/// Standard IEEE 802.3 32-bit CRC table with polynomial 0xEDB88320.
final Uint32List _crc32Table = () {
  final table = Uint32List(256);
  for (int i = 0; i < 256; i++) {
    int c = i;
    for (int j = 0; j < 8; j++) {
      if ((c & 1) != 0) {
        c = (c >>> 1) ^ 0xEDB88320;
      } else {
        c = (c >>> 1);
      }
    }
    table[i] = c;
  }
  return table;
}();

/// Computes standard IEEE 802.3 CRC-32 in pure Dart (falling back from libdeflate SIMD CRC32).
int getCrc32(Uint8List data, [int initialCrc = 0]) {
  int crc = initialCrc ^ 0xFFFFFFFF;
  for (int i = 0; i < data.length; i++) {
    crc = (crc >>> 8) ^ _crc32Table[(crc ^ data[i]) & 0xFF];
  }
  return (crc ^ 0xFFFFFFFF) >>> 0;
}
