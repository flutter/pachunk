// ignore_for_file: camel_case_types, non_constant_identifier_names

import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library_loader.dart';

// Type definitions for libzstd C functions
typedef _zstd_versionString_c = Pointer<Utf8> Function();
typedef _zstd_versionString_dart = Pointer<Utf8> Function();

typedef _zstd_isError_c = Uint32 Function(Size code);
typedef _zstd_isError_dart = int Function(int code);

typedef _zstd_getErrorName_c = Pointer<Utf8> Function(Size code);
typedef _zstd_getErrorName_dart = Pointer<Utf8> Function(int code);

typedef _zstd_getFrameContentSize_c = Uint64 Function(
  Pointer<Void> src,
  Size srcSize,
);
typedef _zstd_getFrameContentSize_dart = int Function(
  Pointer<Void> src,
  int srcSize,
);

typedef _zstd_compressBound_c = Size Function(Size srcSize);
typedef _zstd_compressBound_dart = int Function(int srcSize);

typedef _zstd_decompress_c = Size Function(
  Pointer<Void> dst,
  Size dstCapacity,
  Pointer<Void> src,
  Size compressedSize,
);
typedef _zstd_decompress_dart = int Function(
  Pointer<Void> dst,
  int dstCapacity,
  Pointer<Void> src,
  int compressedSize,
);

typedef _zstd_compress_c = Size Function(
  Pointer<Void> dst,
  Size dstCapacity,
  Pointer<Void> src,
  Size srcSize,
  Int32 compressionLevel,
);
typedef _zstd_compress_dart = int Function(
  Pointer<Void> dst,
  int dstCapacity,
  Pointer<Void> src,
  int srcSize,
  int compressionLevel,
);

// Dictionary & Context management
typedef _zstd_createDCtx_c = Pointer<Void> Function();
typedef _zstd_createDCtx_dart = Pointer<Void> Function();

typedef _zstd_freeDCtx_c = Size Function(Pointer<Void> dctx);
typedef _zstd_freeDCtx_dart = int Function(Pointer<Void> dctx);

typedef _zstd_createDDict_c = Pointer<Void> Function(
  Pointer<Void> dict,
  Size dictSize,
);
typedef _zstd_createDDict_dart = Pointer<Void> Function(
  Pointer<Void> dict,
  int dictSize,
);

typedef _zstd_freeDDict_c = Size Function(Pointer<Void> ddict);
typedef _zstd_freeDDict_dart = int Function(Pointer<Void> ddict);

typedef _zstd_decompress_usingDDict_c = Size Function(
  Pointer<Void> dctx,
  Pointer<Void> dst,
  Size dstCapacity,
  Pointer<Void> src,
  Size srcSize,
  Pointer<Void> ddict,
);
typedef _zstd_decompress_usingDDict_dart = int Function(
  Pointer<Void> dctx,
  Pointer<Void> dst,
  int dstCapacity,
  Pointer<Void> src,
  int srcSize,
  Pointer<Void> ddict,
);

typedef _zstd_createCCtx_c = Pointer<Void> Function();
typedef _zstd_createCCtx_dart = Pointer<Void> Function();

typedef _zstd_freeCCtx_c = Size Function(Pointer<Void> cctx);
typedef _zstd_freeCCtx_dart = int Function(Pointer<Void> cctx);

typedef _zstd_createCDict_c = Pointer<Void> Function(
  Pointer<Void> dict,
  Size dictSize,
  Int32 compressionLevel,
);
typedef _zstd_createCDict_dart = Pointer<Void> Function(
  Pointer<Void> dict,
  int dictSize,
  int compressionLevel,
);

typedef _zstd_freeCDict_c = Size Function(Pointer<Void> cdict);
typedef _zstd_freeCDict_dart = int Function(Pointer<Void> cdict);

typedef _zstd_compress_usingCDict_c = Size Function(
  Pointer<Void> cctx,
  Pointer<Void> dst,
  Size dstCapacity,
  Pointer<Void> src,
  Size srcSize,
  Pointer<Void> cdict,
);
typedef _zstd_compress_usingCDict_dart = int Function(
  Pointer<Void> cctx,
  Pointer<Void> dst,
  int dstCapacity,
  Pointer<Void> src,
  int srcSize,
  Pointer<Void> cdict,
);

// ZDICT Dictionary Training Structs & Function Pointer typedefs
final class ZdictParams extends Struct {
  @Int32()
  external int compressionLevel;
  @Uint32()
  external int notificationLevel;
  @Uint32()
  external int dictID;
}

final class ZdictCoverParams extends Struct {
  @Uint32()
  external int k;
  @Uint32()
  external int d;
  @Uint32()
  external int steps;
  @Uint32()
  external int nbThreads;
  @Double()
  external double splitPoint;
  @Uint32()
  external int shrinkDict;
  @Uint32()
  external int shrinkDictMaxRegression;
  external ZdictParams zParams;
}

final class ZdictFastCoverParams extends Struct {
  @Uint32()
  external int k;
  @Uint32()
  external int d;
  @Uint32()
  external int f;
  @Uint32()
  external int steps;
  @Uint32()
  external int nbThreads;
  @Double()
  external double splitPoint;
  @Uint32()
  external int accel;
  @Uint32()
  external int shrinkDict;
  @Uint32()
  external int shrinkDictMaxRegression;
  external ZdictParams zParams;
}

typedef _zdict_isError_c = Uint32 Function(Size code);
typedef _zdict_isError_dart = int Function(int code);

typedef _zdict_getErrorName_c = Pointer<Utf8> Function(Size code);
typedef _zdict_getErrorName_dart = Pointer<Utf8> Function(int code);

typedef _zdict_trainFromBuffer_c = Size Function(
  Pointer<Void> dictBuffer,
  Size dictBufferCapacity,
  Pointer<Void> samplesBuffer,
  Pointer<Size> samplesSizes,
  Uint32 nbSamples,
);
typedef _zdict_trainFromBuffer_dart = int Function(
  Pointer<Void> dictBuffer,
  int dictBufferCapacity,
  Pointer<Void> samplesBuffer,
  Pointer<Size> samplesSizes,
  int nbSamples,
);

typedef _zdict_trainFromBuffer_cover_c = Size Function(
  Pointer<Void> dictBuffer,
  Size dictBufferCapacity,
  Pointer<Void> samplesBuffer,
  Pointer<Size> samplesSizes,
  Uint32 nbSamples,
  ZdictCoverParams parameters,
);
typedef _zdict_trainFromBuffer_cover_dart = int Function(
  Pointer<Void> dictBuffer,
  int dictBufferCapacity,
  Pointer<Void> samplesBuffer,
  Pointer<Size> samplesSizes,
  int nbSamples,
  ZdictCoverParams parameters,
);

typedef _zdict_trainFromBuffer_fastCover_c = Size Function(
  Pointer<Void> dictBuffer,
  Size dictBufferCapacity,
  Pointer<Void> samplesBuffer,
  Pointer<Size> samplesSizes,
  Uint32 nbSamples,
  ZdictFastCoverParams parameters,
);
typedef _zdict_trainFromBuffer_fastCover_dart = int Function(
  Pointer<Void> dictBuffer,
  int dictBufferCapacity,
  Pointer<Void> samplesBuffer,
  Pointer<Size> samplesSizes,
  int nbSamples,
  ZdictFastCoverParams parameters,
);

typedef _zstd_versionNumber_c = Uint32 Function();
typedef _zstd_versionNumber_dart = int Function();

typedef _zstd_getErrorCode_c = Int32 Function(Size functionResult);
typedef _zstd_getErrorCode_dart = int Function(int functionResult);

/// Natively allocated decompression output whose ownership belongs to the
/// caller, who must release [ptr] with `malloc.free`.
typedef _RawNativeOutput = ({Pointer<Uint8> ptr, int length, int capacity});

/// High-performance in-process Zstandard bindings leveraging libzstd via Dart FFI.
class ZstdFfi {
  static DynamicLibrary? _lib;
  static bool _initialized = false;

  static late _zstd_isError_dart _isError;
  static late _zstd_getErrorName_dart _getErrorName;
  static late _zstd_getFrameContentSize_dart _getFrameContentSize;
  static late _zstd_compressBound_dart _compressBound;
  static late _zstd_decompress_dart _decompress;
  static late _zstd_compress_dart _compress;

  static late _zstd_createDCtx_dart _createDCtx;
  static late _zstd_freeDCtx_dart _freeDCtx;
  static late _zstd_createDDict_dart _createDDict;
  static late _zstd_freeDDict_dart _freeDDict;
  static late _zstd_decompress_usingDDict_dart _decompressUsingDDict;

  static late _zstd_createCCtx_dart _createCCtx;
  static late _zstd_freeCCtx_dart _freeCCtx;
  static late _zstd_createCDict_dart _createCDict;
  static late _zstd_freeCDict_dart _freeCDict;
  static late _zstd_compress_usingCDict_dart _compressUsingCDict;

  // Optional function pointers (absent in some system builds of libzstd).
  static _zstd_getErrorCode_dart? _getErrorCode;
  static _zstd_versionString_dart? _versionString;
  static _zdict_isError_dart? _zdictIsError;
  static _zdict_getErrorName_dart? _zdictGetErrorName;
  static _zdict_trainFromBuffer_dart? _trainFromBuffer;
  static _zdict_trainFromBuffer_cover_dart? _trainFromBufferCover;
  static _zdict_trainFromBuffer_fastCover_dart? _trainFromBufferFastCover;

  // Cached isolate-local decompression context and dictionary handles
  static Pointer<Void>? _cachedDctx;
  static Pointer<Void>? _cachedDDict;
  static Uint8List? _cachedDictBytes;
  static Uint8List? _cachedDictRef;

  // Cached isolate-local compression context and dictionary handles
  static Pointer<Void>? _cachedCctx;
  static Pointer<Void>? _cachedCDict;
  static int? _cachedCDictLevel;
  static Uint8List? _cachedCDictBytes;
  static Uint8List? _cachedCDictRef;

  /// Canonical bundled Zstd version string (`ZSTD_VERSION_STRING` in `zstd.h`).
  static const String kDefaultVersion = '1.5.7';

  /// Default upper bound on the decompressed size of a single frame.
  static const int kDefaultMaxOutputSize = 512 * 1024 * 1024;

  /// `ZSTD_CONTENTSIZE_UNKNOWN` (`0xFFFFFFFFFFFFFFFF`) as a signed 64-bit int.
  static const int _contentSizeUnknown = -1;

  /// `ZSTD_CONTENTSIZE_ERROR` (`0xFFFFFFFFFFFFFFFE`) as a signed 64-bit int.
  static const int _contentSizeError = -2;

  /// `ZSTD_error_dstSize_tooSmall` from `zstd_errors.h`.
  static const int _errorDstSizeTooSmall = 70;

  /// First libzstd release (`1.4.0`) with stable COVER/FASTCOVER training APIs.
  static const int _minCoverVersionNumber = 10400;

  static const List<String> _libraryNames = [
    'libzstd.dylib',
    'libzstd.so',
    'zstd.dll',
    'libzstd.dll',
  ];

  /// Absolute system locations (and loader-resolved sonames on Linux, where
  /// `dlopen` never searches the current working directory).
  static List<String> get _systemPaths => switch (Platform.operatingSystem) {
    'linux' => const [
      '/usr/lib/x86_64-linux-gnu/libzstd.so.1',
      '/usr/lib/aarch64-linux-gnu/libzstd.so.1',
      '/usr/lib64/libzstd.so.1',
      '/usr/lib/libzstd.so.1',
      'libzstd.so.1',
      'libzstd.so',
    ],
    'macos' => const [
      '/opt/homebrew/lib/libzstd.dylib',
      '/opt/homebrew/lib/libzstd.1.dylib',
      '/usr/local/lib/libzstd.dylib',
      '/usr/local/lib/libzstd.1.dylib',
    ],
    _ => const <String>[],
  };

  /// Optional test override for Zstd version string.
  static String? debugVersionOverride;

  /// Active `libzstd` version string.
  static String get version {
    if (debugVersionOverride != null) return debugVersionOverride!;
    _init();
    final versionString = _versionString;
    if (_lib == null || versionString == null) return kDefaultVersion;
    try {
      final ptr = versionString();
      final str = ptr == nullptr ? '' : ptr.toDartString();
      return str.isEmpty ? kDefaultVersion : str;
    } catch (_) {
      return kDefaultVersion;
    }
  }

  static bool get isAvailable {
    _init();
    return _lib != null;
  }

  static bool get isTrainingAvailable {
    _init();
    return _lib != null &&
        (_trainFromBufferFastCover != null ||
            _trainFromBufferCover != null ||
            _trainFromBuffer != null);
  }

  static bool get isFastCoverAvailable {
    _init();
    return _lib != null && _trainFromBufferFastCover != null;
  }

  static void _init() {
    if (_initialized) return;
    _initialized = true;
    _lib = loadNativeLibrary(
      envVar: 'LIBZSTD_PATH',
      bazelSubdir: 'third_party/zstd',
      libraryNames: _libraryNames,
      systemPaths: _systemPaths,
      tryBind: _tryBind,
    )?.lib;
  }

  static void _ensureAvailable() {
    _init();
    if (_lib == null) throw StateError('libzstd is not available');
  }

  /// Returns the result of [lookup], or `null` if the symbol is absent.
  static T? _optional<T>(T Function() lookup) {
    try {
      return lookup();
    } catch (_) {
      return null;
    }
  }

  static bool _tryBind(DynamicLibrary lib) {
    try {
      _bindRequired(lib);
      final probeCtx = _createCCtx();
      if (probeCtx == nullptr) {
        return false;
      }
      _freeCCtx(probeCtx);
    } catch (_) {
      return false;
    }
    _bindOptional(lib);
    return true;
  }

  static void _bindRequired(DynamicLibrary lib) {
    _isError = lib.lookupFunction<_zstd_isError_c, _zstd_isError_dart>(
      'ZSTD_isError',
    );
    _getErrorName = lib
        .lookupFunction<_zstd_getErrorName_c, _zstd_getErrorName_dart>(
          'ZSTD_getErrorName',
        );
    _getFrameContentSize = lib
        .lookupFunction<
          _zstd_getFrameContentSize_c,
          _zstd_getFrameContentSize_dart
        >('ZSTD_getFrameContentSize');
    _compressBound = lib
        .lookupFunction<_zstd_compressBound_c, _zstd_compressBound_dart>(
          'ZSTD_compressBound',
        );
    _decompress = lib.lookupFunction<_zstd_decompress_c, _zstd_decompress_dart>(
      'ZSTD_decompress',
    );
    _compress = lib.lookupFunction<_zstd_compress_c, _zstd_compress_dart>(
      'ZSTD_compress',
    );

    _createDCtx = lib.lookupFunction<_zstd_createDCtx_c, _zstd_createDCtx_dart>(
      'ZSTD_createDCtx',
    );
    _freeDCtx = lib.lookupFunction<_zstd_freeDCtx_c, _zstd_freeDCtx_dart>(
      'ZSTD_freeDCtx',
    );
    _createDDict = lib
        .lookupFunction<_zstd_createDDict_c, _zstd_createDDict_dart>(
          'ZSTD_createDDict',
        );
    _freeDDict = lib.lookupFunction<_zstd_freeDDict_c, _zstd_freeDDict_dart>(
      'ZSTD_freeDDict',
    );
    _decompressUsingDDict = lib
        .lookupFunction<
          _zstd_decompress_usingDDict_c,
          _zstd_decompress_usingDDict_dart
        >('ZSTD_decompress_usingDDict');

    _createCCtx = lib.lookupFunction<_zstd_createCCtx_c, _zstd_createCCtx_dart>(
      'ZSTD_createCCtx',
    );
    _freeCCtx = lib.lookupFunction<_zstd_freeCCtx_c, _zstd_freeCCtx_dart>(
      'ZSTD_freeCCtx',
    );
    _createCDict = lib
        .lookupFunction<_zstd_createCDict_c, _zstd_createCDict_dart>(
          'ZSTD_createCDict',
        );
    _freeCDict = lib.lookupFunction<_zstd_freeCDict_c, _zstd_freeCDict_dart>(
      'ZSTD_freeCDict',
    );
    _compressUsingCDict = lib
        .lookupFunction<
          _zstd_compress_usingCDict_c,
          _zstd_compress_usingCDict_dart
        >('ZSTD_compress_usingCDict');
  }

  static void _bindOptional(DynamicLibrary lib) {
    _getErrorCode = _optional(
      () => lib.lookupFunction<_zstd_getErrorCode_c, _zstd_getErrorCode_dart>(
        'ZSTD_getErrorCode',
      ),
    );
    _versionString = _optional(
      () => lib.lookupFunction<_zstd_versionString_c, _zstd_versionString_dart>(
        'ZSTD_versionString',
      ),
    );
    _zdictIsError = _optional(
      () => lib.lookupFunction<_zdict_isError_c, _zdict_isError_dart>(
        'ZDICT_isError',
      ),
    );
    _zdictGetErrorName = _optional(
      () => lib.lookupFunction<_zdict_getErrorName_c, _zdict_getErrorName_dart>(
        'ZDICT_getErrorName',
      ),
    );
    _trainFromBuffer = _optional(
      () =>
          lib.lookupFunction<
            _zdict_trainFromBuffer_c,
            _zdict_trainFromBuffer_dart
          >('ZDICT_trainFromBuffer'),
    );
    _bindCoverTraining(lib);
  }

  /// Binds COVER/FASTCOVER only for libzstd >= 1.4.0, whose
  /// `ZDICT_cover_params_t` / `ZDICT_fastCover_params_t` layouts match
  /// [ZdictCoverParams] / [ZdictFastCoverParams].
  static void _bindCoverTraining(DynamicLibrary lib) {
    final versionNumber = _optional(
      () => lib.lookupFunction<_zstd_versionNumber_c, _zstd_versionNumber_dart>(
        'ZSTD_versionNumber',
      ),
    );
    final supported = (versionNumber?.call() ?? 0) >= _minCoverVersionNumber;
    _trainFromBufferCover = supported
        ? _optional(
            () =>
                lib.lookupFunction<
                  _zdict_trainFromBuffer_cover_c,
                  _zdict_trainFromBuffer_cover_dart
                >('ZDICT_trainFromBuffer_cover'),
          )
        : null;
    _trainFromBufferFastCover = supported
        ? _optional(
            () =>
                lib.lookupFunction<
                  _zdict_trainFromBuffer_fastCover_c,
                  _zdict_trainFromBuffer_fastCover_dart
                >('ZDICT_trainFromBuffer_fastCover'),
          )
        : null;
  }

  static bool _bytesEqualFast(Uint8List a, Uint8List b) {
    if (identical(a, b)) return true;
    final len = a.length;
    if (len != b.length) return false;
    final bdA = ByteData.sublistView(a);
    final bdB = ByteData.sublistView(b);
    final wordLimit = len & ~7;
    for (int i = 0; i < wordLimit; i += 8) {
      if (bdA.getUint64(i, Endian.host) != bdB.getUint64(i, Endian.host)) {
        return false;
      }
    }
    for (int i = wordLimit; i < len; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Frees cached isolate-local compression/decompression context and dictionary handles.
  static void freeContext() {
    _cachedDctx = _freeHandle(_cachedDctx, (h) => _freeDCtx(h));
    _cachedDDict = _freeHandle(_cachedDDict, (h) => _freeDDict(h));
    _cachedDictBytes = null;
    _cachedDictRef = null;

    _cachedCctx = _freeHandle(_cachedCctx, (h) => _freeCCtx(h));
    _cachedCDict = _freeHandle(_cachedCDict, (h) => _freeCDict(h));
    _cachedCDictBytes = null;
    _cachedCDictRef = null;
    _cachedCDictLevel = null;
  }

  /// Releases a non-null native [handle] with [free] (swallowing errors) and
  /// returns `null` so callers can clear their cache slot in one expression.
  ///
  /// [free] must be a closure rather than a tear-off of a `late` binding so
  /// that an unloaded library never triggers a `LateInitializationError`.
  static Pointer<Void>? _freeHandle(
    Pointer<Void>? handle,
    int Function(Pointer<Void> handle) free,
  ) {
    if (handle == null || handle == nullptr) return null;
    try {
      free(handle);
    } catch (_) {}
    return null;
  }

  /// Throws if a native constructor returned `NULL`, so a failed allocation is
  /// never cached and reused.
  static Pointer<Void> _checkedHandle(Pointer<Void> handle, String what) {
    if (handle == nullptr) {
      throw StateError('Native context allocation failed ($what)');
    }
    return handle;
  }

  /// Copies [bytes] into a temporary native buffer, invokes [create] (which
  /// must copy the contents, as `ZSTD_createCDict`/`ZSTD_createDDict` do), and
  /// releases the buffer.
  static Pointer<Void> _createFromBytes(
    Uint8List bytes,
    String what,
    Pointer<Void> Function(Pointer<Void> ptr, int length) create,
  ) {
    final ptr = _copyToNative(bytes);
    try {
      return _checkedHandle(create(ptr.cast<Void>(), bytes.length), what);
    } finally {
      malloc.free(ptr);
    }
  }

  static Pointer<Void> _getCCtx() {
    final cached = _cachedCctx;
    if (cached != null && cached != nullptr) return cached;
    return _cachedCctx = _checkedHandle(_createCCtx(), 'ZSTD_createCCtx');
  }

  static Pointer<Void>? _getCDict(Uint8List? dict, int level) {
    if (dict == null || dict.isEmpty) return null;
    final cached = _cachedCDict;
    if (cached != null && _cachedCDictLevel == level) {
      if (identical(_cachedCDictRef, dict)) return cached;
      if (_bytesEqualFast(_cachedCDictBytes!, dict)) {
        _cachedCDictRef = dict;
        return cached;
      }
    }
    _cachedCDict = _freeHandle(cached, (h) => _freeCDict(h));
    final created = _createFromBytes(
      dict,
      'ZSTD_createCDict',
      (ptr, len) => _createCDict(ptr, len, level),
    );
    _cachedCDict = created;
    _cachedCDictBytes = Uint8List.fromList(dict);
    _cachedCDictRef = dict;
    _cachedCDictLevel = level;
    return created;
  }

  static Pointer<Void> _getDCtx() {
    final cached = _cachedDctx;
    if (cached != null && cached != nullptr) return cached;
    return _cachedDctx = _checkedHandle(_createDCtx(), 'ZSTD_createDCtx');
  }

  static Pointer<Void>? _getDDict(Uint8List? dict) {
    if (dict == null || dict.isEmpty) return null;
    final cached = _cachedDDict;
    if (cached != null) {
      if (identical(_cachedDictRef, dict)) return cached;
      if (_bytesEqualFast(_cachedDictBytes!, dict)) {
        _cachedDictRef = dict;
        return cached;
      }
    }
    _cachedDDict = _freeHandle(cached, (h) => _freeDDict(h));
    final created = _createFromBytes(
      dict,
      'ZSTD_createDDict',
      (ptr, len) => _createDDict(ptr, len),
    );
    _cachedDDict = created;
    _cachedDictBytes = Uint8List.fromList(dict);
    _cachedDictRef = dict;
    return created;
  }

  /// Allocates a native buffer holding a copy of [bytes].
  static Pointer<Uint8> _copyToNative(Uint8List bytes) {
    final ptr = malloc<Uint8>(bytes.length);
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return ptr;
  }

  static void _freeIfSet(Pointer<NativeType> ptr) {
    if (ptr != nullptr) malloc.free(ptr);
  }

  static void _throwIfError(int result, String label) {
    if (_isError(result) == 0) return;
    throw StateError('$label: ${_getErrorName(result).toDartString()}');
  }

  /// Whether [result] is the `dstSize_tooSmall` error, i.e. growing the
  /// destination buffer could make decompression succeed.
  static bool _isDstSizeTooSmall(int result) {
    if (_isError(result) == 0) return false;
    final getErrorCode = _getErrorCode;
    if (getErrorCode != null) {
      return getErrorCode(result) == _errorDstSizeTooSmall;
    }
    return _getErrorName(result)
        .toDartString()
        .contains('Destination buffer is too small');
  }

  /// Computes the initial destination capacity for a frame whose header
  /// declares [contentSize], rejecting frames larger than [maxOutputSize].
  static int _initialCapacity(int contentSize, int srcLen, int maxOutputSize) {
    if (maxOutputSize < 1) {
      throw RangeError.value(maxOutputSize, 'maxOutputSize', 'must be >= 1');
    }
    if (contentSize == _contentSizeError) {
      throw StateError('Zstd frame content size error (corrupted header)');
    }
    if (contentSize == _contentSizeUnknown) {
      return math.min(math.max(srcLen * 4, 65536), maxOutputSize);
    }
    if (contentSize < 0 || contentSize > maxOutputSize) {
      throw RangeError.range(contentSize, 0, maxOutputSize, 'contentSize');
    }
    return contentSize == 0 ? 1 : contentSize;
  }

  static int _decodeInto(
    Pointer<Uint8> dst,
    int dstCapacity,
    Pointer<Uint8> src,
    int srcLen,
    Pointer<Void>? ddict,
  ) {
    if (ddict == null) {
      return _decompress(dst.cast(), dstCapacity, src.cast(), srcLen);
    }
    return _decompressUsingDDict(
      _getDCtx(),
      dst.cast(),
      dstCapacity,
      src.cast(),
      srcLen,
      ddict,
    );
  }

  /// Decompresses the frame at [src] into a newly allocated native buffer
  /// whose ownership passes to the caller.
  ///
  /// The buffer only grows when the frame header omits the content size and
  /// libzstd reports `dstSize_tooSmall`; capacity never exceeds
  /// [maxOutputSize]. Corrupt input or a wrong dictionary fails immediately.
  static _RawNativeOutput _decompressToRawNative(
    Pointer<Uint8> src,
    int srcLen,
    Uint8List? dict,
    int maxOutputSize,
  ) {
    final contentSize = _getFrameContentSize(src.cast(), srcLen);
    final canGrow = contentSize == _contentSizeUnknown;
    var capacity = _initialCapacity(contentSize, srcLen, maxOutputSize);
    final ddict = _getDDict(dict);

    Pointer<Uint8> dst = nullptr;
    try {
      dst = malloc<Uint8>(capacity);
      var result = _decodeInto(dst, capacity, src, srcLen, ddict);
      while (canGrow &&
          capacity < maxOutputSize &&
          _isDstSizeTooSmall(result)) {
        malloc.free(dst);
        dst = nullptr;
        capacity = math.min(capacity * 4, maxOutputSize);
        dst = malloc<Uint8>(capacity);
        result = _decodeInto(dst, capacity, src, srcLen, ddict);
      }
      _throwIfError(result, 'Zstd decompression error');
      final out = (ptr: dst, length: result, capacity: capacity);
      dst = nullptr; // Ownership transferred to the caller.
      return out;
    } finally {
      _freeIfSet(dst);
    }
  }

  /// Decompresses [compressed] bytes using in-process libzstd FFI with optional trained [dict].
  /// Returns decompressed bytes or throws on error.
  ///
  /// Throws a [RangeError] if the frame declares more than [maxOutputSize]
  /// decompressed bytes.
  static Uint8List decompress(
    Uint8List compressed, {
    Uint8List? dict,
    int maxOutputSize = kDefaultMaxOutputSize,
  }) {
    if (compressed.isEmpty) return Uint8List(0);
    _ensureAvailable();

    final srcPtr = _copyToNative(compressed);
    try {
      final raw = _decompressToRawNative(
        srcPtr,
        compressed.length,
        dict,
        maxOutputSize,
      );
      try {
        return Uint8List.fromList(raw.ptr.asTypedList(raw.length));
      } finally {
        malloc.free(raw.ptr);
      }
    } finally {
      malloc.free(srcPtr);
    }
  }

  /// Decompresses [compressed] bytes (or native [srcAddress]/[srcLength]) directly into a
  /// native `malloc` buffer and returns `(address, length)` without allocating a Dart [Uint8List].
  ///
  /// Throws a [RangeError] if the frame declares more than [maxOutputSize]
  /// decompressed bytes.
  static ({int address, int length}) decompressToOffHeap(
    Uint8List compressed, {
    int? srcAddress,
    int? srcLength,
    Uint8List? dict,
    int maxOutputSize = kDefaultMaxOutputSize,
  }) {
    final bool hasNativeSrc =
        srcAddress != null &&
        srcAddress != 0 &&
        srcLength != null &&
        srcLength > 0;
    final int effectiveSrcLen = hasNativeSrc ? srcLength : compressed.length;
    if (effectiveSrcLen == 0) return (address: 0, length: 0);
    _ensureAvailable();

    final Pointer<Uint8> srcPtr = hasNativeSrc
        ? Pointer<Uint8>.fromAddress(srcAddress)
        : _copyToNative(compressed);
    try {
      return _shrinkToFit(
        _decompressToRawNative(srcPtr, effectiveSrcLen, dict, maxOutputSize),
      );
    } finally {
      if (!hasNativeSrc) malloc.free(srcPtr);
    }
  }

  /// Returns [raw] as an exactly sized native allocation, consuming [raw].
  static ({int address, int length}) _shrinkToFit(_RawNativeOutput raw) {
    if (raw.length > 0 && raw.length == raw.capacity) {
      return (address: raw.ptr.address, length: raw.length);
    }
    try {
      if (raw.length == 0) return (address: 0, length: 0);
      final tightPtr = malloc<Uint8>(raw.length);
      tightPtr
          .asTypedList(raw.length)
          .setAll(0, raw.ptr.asTypedList(raw.length));
      return (address: tightPtr.address, length: raw.length);
    } finally {
      malloc.free(raw.ptr);
    }
  }

  /// Compresses [uncompressed] bytes using in-process libzstd FFI with optional trained [dict].
  static Uint8List compress(
    Uint8List uncompressed, {
    Uint8List? dict,
    int level = 19,
  }) {
    if (uncompressed.isEmpty) return Uint8List(0);
    _ensureAvailable();

    final maxDstSize = _compressBound(uncompressed.length);
    Pointer<Uint8> srcPtr = nullptr;
    Pointer<Uint8> dstPtr = nullptr;
    try {
      srcPtr = _copyToNative(uncompressed);
      dstPtr = malloc<Uint8>(maxDstSize);
      final cdict = _getCDict(dict, level);
      final result = cdict == null
          ? _compress(
              dstPtr.cast(),
              maxDstSize,
              srcPtr.cast(),
              uncompressed.length,
              level,
            )
          : _compressUsingCDict(
              _getCCtx(),
              dstPtr.cast(),
              maxDstSize,
              srcPtr.cast(),
              uncompressed.length,
              cdict,
            );
      _throwIfError(result, 'Zstd compression error');
      return Uint8List.fromList(dstPtr.asTypedList(result));
    } finally {
      _freeIfSet(srcPtr);
      _freeIfSet(dstPtr);
    }
  }

  static void _throwIfZdictError(int result, String label) {
    final isErr = _zdictIsError?.call(result) ?? _isError(result);
    if (isErr == 0) return;
    final namePtr = _zdictGetErrorName?.call(result) ?? _getErrorName(result);
    throw StateError('$label: ${namePtr.toDartString()}');
  }

  /// Packs [samples] contiguously into native memory, invokes [train] with
  /// `(dictBuffer, samplesBuffer, samplesSizes)`, and returns the trained
  /// dictionary. All native buffers are released before returning.
  static Uint8List _withPackedTrainingSamples(
    List<Uint8List> samples,
    int maxDictSize,
    String errorLabel,
    int Function(
      Pointer<Void> dictBuffer,
      Pointer<Void> samplesBuffer,
      Pointer<Size> samplesSizes,
    )
    train,
  ) {
    var totalBytes = 0;
    for (final s in samples) {
      totalBytes += s.length;
    }

    Pointer<Uint8> dictBuffer = nullptr;
    Pointer<Uint8> samplesBuffer = nullptr;
    Pointer<Size> samplesSizes = nullptr;
    try {
      dictBuffer = malloc<Uint8>(maxDictSize);
      samplesBuffer = malloc<Uint8>(totalBytes);
      samplesSizes = malloc<Size>(samples.length);

      final packed = samplesBuffer.asTypedList(totalBytes);
      var offset = 0;
      for (var i = 0; i < samples.length; i++) {
        final sample = samples[i];
        packed.setRange(offset, offset + sample.length, sample);
        offset += sample.length;
        samplesSizes[i] = sample.length;
      }

      final result = train(
        dictBuffer.cast(),
        samplesBuffer.cast(),
        samplesSizes,
      );
      _throwIfZdictError(result, errorLabel);
      return Uint8List.fromList(dictBuffer.asTypedList(result));
    } finally {
      _freeIfSet(dictBuffer);
      _freeIfSet(samplesBuffer);
      _freeIfSet(samplesSizes);
    }
  }

  static double _normalizeSplitPoint(double splitPoint) =>
      (splitPoint <= 0.0 || splitPoint >= 1.0) ? 0.75 : splitPoint;

  static void _fillZParams(
    ZdictParams z,
    int compressionLevel,
    int notificationLevel,
    int dictID,
  ) {
    z.compressionLevel = compressionLevel;
    z.notificationLevel = notificationLevel;
    z.dictID = dictID;
  }

  /// Trains a Zstandard dictionary using the FASTCOVER algorithm via Dart FFI.
  static Uint8List trainFastCover(
    List<Uint8List> samples, {
    int maxDictSize = 112640,
    int k = 200,
    int d = 8,
    int f = 20,
    int steps = 0,
    int nbThreads = 0,
    double splitPoint = 0.75,
    int accel = 10,
    int shrinkDict = 0,
    int shrinkDictMaxRegression = 0,
    int compressionLevel = 19,
    int notificationLevel = 0,
    int dictID = 0,
  }) {
    final validSamples = samples.where((s) => s.isNotEmpty).toList();
    if (validSamples.isEmpty) return Uint8List(0);
    _init();
    final train = _trainFromBufferFastCover;
    if (train == null) {
      throw StateError('ZDICT_trainFromBuffer_fastCover is not available');
    }

    final paramsPtr = calloc<ZdictFastCoverParams>();
    try {
      final p = paramsPtr.ref;
      p.k = k == 0 ? 200 : k;
      p.d = d == 0 ? 8 : d;
      p.f = f == 0 ? 20 : f;
      p.steps = steps;
      p.nbThreads = nbThreads;
      p.splitPoint = _normalizeSplitPoint(splitPoint);
      p.accel = accel <= 0 ? 10 : accel;
      p.shrinkDict = shrinkDict;
      p.shrinkDictMaxRegression = shrinkDictMaxRegression;
      _fillZParams(p.zParams, compressionLevel, notificationLevel, dictID);

      return _withPackedTrainingSamples(
        validSamples,
        maxDictSize,
        'Zstd FastCover dictionary training failed',
        (dictBuf, samplesBuf, sizes) => train(
          dictBuf,
          maxDictSize,
          samplesBuf,
          sizes,
          validSamples.length,
          paramsPtr.ref,
        ),
      );
    } finally {
      calloc.free(paramsPtr);
    }
  }

  /// Trains a Zstandard dictionary using the COVER algorithm via Dart FFI.
  static Uint8List trainCover(
    List<Uint8List> samples, {
    int maxDictSize = 112640,
    int k = 0,
    int d = 0,
    int steps = 0,
    int nbThreads = 0,
    double splitPoint = 0.75,
    int shrinkDict = 0,
    int shrinkDictMaxRegression = 0,
    int compressionLevel = 19,
    int notificationLevel = 0,
    int dictID = 0,
  }) {
    final validSamples = samples.where((s) => s.isNotEmpty).toList();
    if (validSamples.isEmpty) return Uint8List(0);
    _init();
    final train = _trainFromBufferCover;
    if (train == null) {
      throw StateError('ZDICT_trainFromBuffer_cover is not available');
    }

    final paramsPtr = calloc<ZdictCoverParams>();
    try {
      final p = paramsPtr.ref;
      p.k = (k == 0 && steps == 0) ? 200 : k;
      p.d = (d == 0 && steps == 0) ? 8 : d;
      p.steps = steps;
      p.nbThreads = nbThreads;
      p.splitPoint = _normalizeSplitPoint(splitPoint);
      p.shrinkDict = shrinkDict;
      p.shrinkDictMaxRegression = shrinkDictMaxRegression;
      _fillZParams(p.zParams, compressionLevel, notificationLevel, dictID);

      return _withPackedTrainingSamples(
        validSamples,
        maxDictSize,
        'Zstd Cover dictionary training failed',
        (dictBuf, samplesBuf, sizes) => train(
          dictBuf,
          maxDictSize,
          samplesBuf,
          sizes,
          validSamples.length,
          paramsPtr.ref,
        ),
      );
    } finally {
      calloc.free(paramsPtr);
    }
  }

  /// Trains with the legacy `ZDICT_trainFromBuffer` algorithm.
  static Uint8List _trainLegacy(List<Uint8List> samples, int maxDictSize) {
    final train = _trainFromBuffer!;
    return _withPackedTrainingSamples(
      samples,
      maxDictSize,
      'Zstd dictionary training failed',
      (dictBuf, samplesBuf, sizes) =>
          train(dictBuf, maxDictSize, samplesBuf, sizes, samples.length),
    );
  }

  /// Trains a Zstandard dictionary with automatic fallback (fastCover -> cover -> trainFromBuffer -> concatenation).
  static Uint8List trainDictionary(
    List<Uint8List> samples, {
    int maxDictSize = 112640,
    int compressionLevel = 19,
    int notificationLevel = 0,
    int dictID = 0,
    bool preferFastCover = true,
  }) {
    final validSamples = samples.where((s) => s.isNotEmpty).toList();
    if (validSamples.isEmpty) return Uint8List(0);
    _init();

    final attempts = <Uint8List Function()>[
      if (preferFastCover && _trainFromBufferFastCover != null)
        () => trainFastCover(
          validSamples,
          maxDictSize: maxDictSize,
          compressionLevel: compressionLevel,
          notificationLevel: notificationLevel,
          dictID: dictID,
        ),
      if (_trainFromBufferCover != null)
        () => trainCover(
          validSamples,
          maxDictSize: maxDictSize,
          compressionLevel: compressionLevel,
          notificationLevel: notificationLevel,
          dictID: dictID,
        ),
      if (_trainFromBuffer != null)
        () => _trainLegacy(validSamples, maxDictSize),
    ];
    for (final attempt in attempts) {
      try {
        final trained = attempt();
        if (trained.isNotEmpty) return trained;
      } catch (_) {}
    }
    return _concatenationDictionary(validSamples, maxDictSize);
  }

  /// Fallback: builds a synthetic dictionary from sample byte concatenation.
  static Uint8List _concatenationDictionary(
    List<Uint8List> samples,
    int maxDictSize,
  ) {
    final bb = BytesBuilder(copy: false);
    // ASCII 'ZDICTRAW' (8 bytes). Ensures a raw-content fallback dictionary
    // never begins at offset 0 with an executable 'MZ' header copied from the
    // first sample chunk (which causes Windows antivirus minifilters to
    // quarantine the dictionary .tmp file in %TEMP%), while also staying
    // distinct from ZDICT_MAGICNUMBER (0xEC30A437) so libzstd treats it as a
    // raw-content dictionary.
    const prefix = <int>[0x5A, 0x44, 0x49, 0x43, 0x54, 0x52, 0x41, 0x57];
    if (maxDictSize >= prefix.length) {
      bb.add(prefix);
    }
    for (final s in samples) {
      final rem = maxDictSize - bb.length;
      if (s.length > rem) {
        if (rem > 0) bb.add(s.sublist(0, rem));
        break;
      }
      bb.add(s);
    }
    return bb.toBytes();
  }
}
