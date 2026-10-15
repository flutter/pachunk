// ignore_for_file: camel_case_types, non_constant_identifier_names

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_library_loader.dart';

/// The result of splitting a binary into a normalized skeleton (`B_norm`)
/// and serialized reference metadata (`B_refs`).
class ZucchiniSplitResult {
  final bool success;
  final int exitCode;
  final Uint8List? skeletonBytes;
  final Uint8List? refsBytes;
  final String? errorMessage;

  ZucchiniSplitResult({
    required this.success,
    required this.exitCode,
    this.skeletonBytes,
    this.refsBytes,
    this.errorMessage,
  });
}

/// The result of splitting a native buffer in place.
///
/// On success, [refsAddress] is either `0` (no references) or the address of
/// a `package:ffi` `malloc` buffer of [refsLength] bytes that the caller owns
/// and must release with `malloc.free`.
class ZucchiniPointerSplitResult {
  final bool success;
  final int exitCode;
  final int refsAddress;
  final int refsLength;
  final String? errorMessage;

  const ZucchiniPointerSplitResult({
    required this.success,
    required this.exitCode,
    this.refsAddress = 0,
    this.refsLength = 0,
    this.errorMessage,
  });
}

/// The result of merging a skeleton and reference metadata back into the
/// original binary.
class ZucchiniMergeResult {
  final bool success;
  final int exitCode;
  final Uint8List? outputBytes;
  final String? errorMessage;

  ZucchiniMergeResult({
    required this.success,
    required this.exitCode,
    this.outputBytes,
    this.errorMessage,
  });
}

typedef _zucchini_split_c = Int32 Function(
  Pointer<Uint8> input_data,
  Size input_size,
  Pointer<Pointer<Uint8>> skeleton_out,
  Pointer<Size> skeleton_size,
  Pointer<Pointer<Uint8>> refs_out,
  Pointer<Size> refs_size,
);
typedef _zucchini_split_dart = int Function(
  Pointer<Uint8> input_data,
  int input_size,
  Pointer<Pointer<Uint8>> skeleton_out,
  Pointer<Size> skeleton_size,
  Pointer<Pointer<Uint8>> refs_out,
  Pointer<Size> refs_size,
);

typedef _zucchini_merge_c = Int32 Function(
  Pointer<Uint8> skeleton_data,
  Size skeleton_size,
  Pointer<Uint8> refs_data,
  Size refs_size,
  Pointer<Pointer<Uint8>> output_out,
  Pointer<Size> output_size,
);
typedef _zucchini_merge_dart = int Function(
  Pointer<Uint8> skeleton_data,
  int skeleton_size,
  Pointer<Uint8> refs_data,
  int refs_size,
  Pointer<Pointer<Uint8>> output_out,
  Pointer<Size> output_size,
);

typedef _zucchini_gen_c = Int32 Function(
  Pointer<Uint8> old_data,
  Size old_size,
  Pointer<Uint8> new_data,
  Size new_size,
  Pointer<Pointer<Uint8>> patch_out,
  Pointer<Size> patch_size,
);
typedef _zucchini_gen_dart = int Function(
  Pointer<Uint8> old_data,
  int old_size,
  Pointer<Uint8> new_data,
  int new_size,
  Pointer<Pointer<Uint8>> patch_out,
  Pointer<Size> patch_size,
);

typedef _zucchini_apply_c = Int32 Function(
  Pointer<Uint8> old_data,
  Size old_size,
  Pointer<Uint8> patch_data,
  Size patch_size,
  Pointer<Pointer<Uint8>> new_out,
  Pointer<Size> new_size,
);
typedef _zucchini_apply_dart = int Function(
  Pointer<Uint8> old_data,
  int old_size,
  Pointer<Uint8> patch_data,
  int patch_size,
  Pointer<Pointer<Uint8>> new_out,
  Pointer<Size> new_size,
);

typedef _zucchini_split_in_place_c = Int32 Function(
  Pointer<Uint8> data,
  Size size,
  Pointer<Pointer<Uint8>> refs_out,
  Pointer<Size> refs_size,
);
typedef _zucchini_split_in_place_dart = int Function(
  Pointer<Uint8> data,
  int size,
  Pointer<Pointer<Uint8>> refs_out,
  Pointer<Size> refs_size,
);

typedef _zucchini_merge_in_place_c = Int32 Function(
  Pointer<Uint8> skeleton_data,
  Size skeleton_size,
  Pointer<Uint8> refs_data,
  Size refs_size,
);
typedef _zucchini_merge_in_place_dart = int Function(
  Pointer<Uint8> skeleton_data,
  int skeleton_size,
  Pointer<Uint8> refs_data,
  int refs_size,
);

typedef _zucchini_free_c = Void Function(Pointer<Uint8> buffer);
typedef _zucchini_free_dart = void Function(Pointer<Uint8> buffer);

/// Shared Dart signature of `zucchini_gen`, `zucchini_apply`, and
/// `zucchini_merge`: two input buffers and a C-allocated output buffer.
typedef _ZucchiniBinaryOp = int Function(
  Pointer<Uint8> first,
  int firstSize,
  Pointer<Uint8> second,
  int secondSize,
  Pointer<Pointer<Uint8>> out,
  Pointer<Size> outSize,
);

const _notLoadedMessage = 'libzucchini native library not loaded';
const _emptyInputMessage = 'Empty input buffer';

/// In-process Zucchini C++ core bindings via Dart FFI.
class ZucchiniFfi {
  static DynamicLibrary? _lib;
  static bool _initialized = false;

  static late _zucchini_split_dart _split;
  static _zucchini_split_in_place_dart? _splitInPlace;
  static late _zucchini_merge_dart _merge;
  static _zucchini_merge_in_place_dart? _mergeInPlace;
  static late _zucchini_gen_dart _gen;
  static late _zucchini_apply_dart _apply;
  static _zucchini_free_dart? _free;

  static bool get isAvailable {
    _init();
    return _lib != null;
  }

  static void _init() {
    if (_initialized) return;
    _initialized = true;
    _lib = loadNativeLibrary(
      envVar: 'LIBZUCCHINI_PATH',
      bazelSubdir: 'zucchini',
      libraryNames: const [
        'libzucchini.dylib',
        'libzucchini.so',
        'zucchini.dll',
        'libzucchini_lib.so',
      ],
      // Bare sonames are only resolved through the trusted loader search path
      // on Linux; macOS and Windows may consult the current directory.
      systemPaths: Platform.isLinux
          ? const ['libzucchini.so', 'libzucchini_lib.so']
          : const [],
      tryBind: _tryBind,
    )?.lib;
  }

  /// Binds the required Zucchini entry points from [lib], plus the optional
  /// in-place and `zucchini_free` entry points when [lib] provides them.
  static bool _tryBind(DynamicLibrary lib) {
    try {
      _split = lib.lookupFunction<_zucchini_split_c, _zucchini_split_dart>(
        'zucchini_split',
      );
      _merge = lib.lookupFunction<_zucchini_merge_c, _zucchini_merge_dart>(
        'zucchini_merge',
      );
      _gen = lib.lookupFunction<_zucchini_gen_c, _zucchini_gen_dart>(
        'zucchini_gen',
      );
      _apply = lib.lookupFunction<_zucchini_apply_c, _zucchini_apply_dart>(
        'zucchini_apply',
      );
    } catch (_) {
      return false;
    }
    final hasInPlace =
        lib.providesSymbol('zucchini_split_in_place') &&
        lib.providesSymbol('zucchini_merge_in_place');
    _splitInPlace = hasInPlace
        ? lib.lookupFunction<
            _zucchini_split_in_place_c,
            _zucchini_split_in_place_dart
          >('zucchini_split_in_place')
        : null;
    _mergeInPlace = hasInPlace
        ? lib.lookupFunction<
            _zucchini_merge_in_place_c,
            _zucchini_merge_in_place_dart
          >('zucchini_merge_in_place')
        : null;
    // Older prebuilt libraries do not export `zucchini_free`.
    _free = lib.providesSymbol('zucchini_free')
        ? lib.lookupFunction<_zucchini_free_c, _zucchini_free_dart>(
            'zucchini_free',
          )
        : null;
    return true;
  }

  /// Releases a buffer allocated by the Zucchini C API with the C runtime
  /// `free` of the library that allocated it.
  ///
  /// Falls back to `package:ffi` `malloc.free` when the loaded library does
  /// not export `zucchini_free`. Does nothing if [buffer] is `nullptr`.
  static void _freeBuffer(Pointer<Uint8> buffer) {
    if (buffer == nullptr) return;
    final free = _free;
    if (free != null) {
      free(buffer);
    } else {
      malloc.free(buffer);
    }
  }

  /// Splits an input binary in memory into skeleton (B_norm) and refs (B_refs).
  static ZucchiniSplitResult splitBytes(Uint8List input) {
    return _splitInternal(input, inPlace: false);
  }

  /// Splits [input] in place, overwriting [input] with the normalized skeleton
  /// bytes on success to avoid allocating a second full-sized Dart [Uint8List].
  /// If splitting fails, [input] is left unmodified.
  static ZucchiniSplitResult splitInPlace(Uint8List input) {
    return _splitInternal(input, inPlace: true);
  }

  /// Splits native [dataPtr] of [dataLen] bytes in place without allocating
  /// a second copy of the input or copying output buffers into Dart's GC heap.
  ///
  /// On success, [dataPtr] is overwritten in place with the normalized skeleton
  /// bytes, and the returned [ZucchiniPointerSplitResult] holds the address and
  /// length of the `B_refs` buffer. That buffer is always allocated with
  /// `package:ffi` `malloc`, so the caller must free it with `malloc.free`.
  /// If splitting fails, [dataPtr] is left unmodified.
  static ZucchiniPointerSplitResult splitInPlacePointer(
    Pointer<Uint8> dataPtr,
    int dataLen,
  ) {
    if (dataLen <= 0 || dataPtr == nullptr) {
      return _pointerSplitFailure(1, _emptyInputMessage);
    }
    if (!isAvailable) return _pointerSplitFailure(1, _notLoadedMessage);

    Pointer<Pointer<Uint8>> refsPtrPtr = nullptr;
    Pointer<Size> refsSizePtr = nullptr;
    try {
      refsPtrPtr = calloc<Pointer<Uint8>>();
      refsSizePtr = calloc<Size>();
      final failure = _splitInPlace != null
          ? _splitInPlaceFastPath(dataPtr, dataLen, refsPtrPtr, refsSizePtr)
          : _splitCopyFallbackPath(dataPtr, dataLen, refsPtrPtr, refsSizePtr);
      return failure ?? _copyRefsToDartMalloc(refsPtrPtr.value, refsSizePtr);
    } catch (e) {
      return _pointerSplitFailure(-1, e.toString());
    } finally {
      // The C-allocated refs buffer is always released here; on success its
      // contents were already copied into a `package:ffi` buffer.
      if (refsPtrPtr != nullptr) {
        _freeBuffer(refsPtrPtr.value);
        calloc.free(refsPtrPtr);
      }
      if (refsSizePtr != nullptr) calloc.free(refsSizePtr);
    }
  }

  /// Runs `zucchini_split_in_place` on [dataPtr], returning a failure result
  /// or `null` on success.
  static ZucchiniPointerSplitResult? _splitInPlaceFastPath(
    Pointer<Uint8> dataPtr,
    int dataLen,
    Pointer<Pointer<Uint8>> refsOut,
    Pointer<Size> refsSizeOut,
  ) {
    final status = _splitInPlace!(dataPtr, dataLen, refsOut, refsSizeOut);
    if (status == 0) return null;
    return _pointerSplitFailure(
      status,
      'zucchini_split_in_place status code $status',
    );
  }

  /// Runs the copying `zucchini_split` and writes the skeleton back into
  /// [dataPtr], returning a failure result or `null` on success.
  static ZucchiniPointerSplitResult? _splitCopyFallbackPath(
    Pointer<Uint8> dataPtr,
    int dataLen,
    Pointer<Pointer<Uint8>> refsOut,
    Pointer<Size> refsSizeOut,
  ) {
    Pointer<Pointer<Uint8>> skelPtrPtr = nullptr;
    Pointer<Size> skelSizePtr = nullptr;
    try {
      skelPtrPtr = calloc<Pointer<Uint8>>();
      skelSizePtr = calloc<Size>();
      final status = _split(
        dataPtr,
        dataLen,
        skelPtrPtr,
        skelSizePtr,
        refsOut,
        refsSizeOut,
      );
      if (status != 0) {
        return _pointerSplitFailure(
          status,
          'zucchini_split status code $status',
        );
      }
      final skelPtr = skelPtrPtr.value;
      if (skelPtr == nullptr || skelSizePtr.value != dataLen) {
        return _pointerSplitFailure(
          1,
          'Skeleton size mismatch for in-place pointer split',
        );
      }
      dataPtr.asTypedList(dataLen).setAll(0, skelPtr.asTypedList(dataLen));
      return null;
    } finally {
      if (skelPtrPtr != nullptr) {
        _freeBuffer(skelPtrPtr.value);
        calloc.free(skelPtrPtr);
      }
      if (skelSizePtr != nullptr) calloc.free(skelSizePtr);
    }
  }

  /// Copies the C-allocated [refsPtr] into a caller-owned `package:ffi`
  /// `malloc` buffer and returns a successful result describing it.
  ///
  /// Does not free [refsPtr]; the caller releases it with [_freeBuffer].
  static ZucchiniPointerSplitResult _copyRefsToDartMalloc(
    Pointer<Uint8> refsPtr,
    Pointer<Size> refsSizePtr,
  ) {
    final refsSize = refsSizePtr.value;
    if (refsPtr == nullptr || refsSize == 0) {
      return const ZucchiniPointerSplitResult(success: true, exitCode: 0);
    }
    final owned = malloc<Uint8>(refsSize);
    owned.asTypedList(refsSize).setAll(0, refsPtr.asTypedList(refsSize));
    return ZucchiniPointerSplitResult(
      success: true,
      exitCode: 0,
      refsAddress: owned.address,
      refsLength: refsSize,
    );
  }

  static ZucchiniPointerSplitResult _pointerSplitFailure(
    int exitCode,
    String message,
  ) {
    return ZucchiniPointerSplitResult(
      success: false,
      exitCode: exitCode,
      errorMessage: message,
    );
  }

  static ZucchiniSplitResult _splitInternal(
    Uint8List input, {
    required bool inPlace,
  }) {
    if (input.isEmpty) return _splitFailure(1, _emptyInputMessage);
    if (!isAvailable) return _splitFailure(1, _notLoadedMessage);

    Pointer<Uint8> inputPtr = nullptr;
    try {
      inputPtr = _copyToNative(input);
      final split = splitInPlacePointer(inputPtr, input.length);
      if (!split.success) {
        return _splitFailure(split.exitCode, split.errorMessage);
      }
      final refsBytes = _takeOwnedBytes(split.refsAddress, split.refsLength);
      final skeleton = inputPtr.asTypedList(input.length);
      return ZucchiniSplitResult(
        success: true,
        exitCode: 0,
        skeletonBytes: inPlace
            ? (input..setAll(0, skeleton))
            : Uint8List.fromList(skeleton),
        refsBytes: refsBytes,
      );
    } catch (e) {
      return _splitFailure(-1, e.toString());
    } finally {
      if (inputPtr != nullptr) malloc.free(inputPtr);
    }
  }

  /// Copies [length] bytes at the `package:ffi` `malloc` [address] into a new
  /// [Uint8List] and frees the native buffer.
  static Uint8List _takeOwnedBytes(int address, int length) {
    if (address == 0) return Uint8List(0);
    final ptr = Pointer<Uint8>.fromAddress(address);
    try {
      return Uint8List.fromList(ptr.asTypedList(length));
    } finally {
      malloc.free(ptr);
    }
  }

  static ZucchiniSplitResult _splitFailure(int exitCode, String? message) {
    return ZucchiniSplitResult(
      success: false,
      exitCode: exitCode,
      errorMessage: message,
    );
  }

  /// Merges skeleton and references in memory to reconstruct the original binary.
  static ZucchiniMergeResult mergeBytes(
    Uint8List skeletonBytes,
    Uint8List refsBytes,
  ) {
    if (refsBytes.isEmpty) {
      return ZucchiniMergeResult(
        success: true,
        exitCode: 0,
        outputBytes: Uint8List.fromList(skeletonBytes),
      );
    }
    if (!isAvailable) return _mergeFailure(1, _notLoadedMessage);

    try {
      return _withNativeCopies(skeletonBytes, refsBytes, (skelPtr, refsPtr) {
        final skelLen = skeletonBytes.length;
        final merged = mergeInPlacePointer(
          skelPtr,
          skelLen,
          refsPtr,
          refsBytes.length,
        );
        if (!merged.success) return merged;
        return ZucchiniMergeResult(
          success: true,
          exitCode: 0,
          outputBytes: Uint8List.fromList(skelPtr.asTypedList(skelLen)),
        );
      });
    } catch (e) {
      return _mergeFailure(-1, e.toString());
    }
  }

  /// Merges [skelPtr] (of [skelLen] bytes) and [refsPtr] (of [refsLen] bytes) directly
  /// in-place inside [skelPtr] without allocating Dart [Uint8List] buffers or copying
  /// to secondary `malloc` buffers.
  static ZucchiniMergeResult mergeInPlacePointer(
    Pointer<Uint8> skelPtr,
    int skelLen,
    Pointer<Uint8> refsPtr,
    int refsLen,
  ) {
    if (refsLen == 0) {
      return ZucchiniMergeResult(success: true, exitCode: 0);
    }
    if (!isAvailable) return _mergeFailure(1, _notLoadedMessage);

    try {
      final mergeInPlace = _mergeInPlace;
      if (mergeInPlace == null) {
        return _mergeCopyFallbackPath(skelPtr, skelLen, refsPtr, refsLen);
      }
      final status = mergeInPlace(skelPtr, skelLen, refsPtr, refsLen);
      if (status != 0) {
        return _mergeFailure(
          status,
          'zucchini_merge_in_place status code $status',
        );
      }
      return ZucchiniMergeResult(success: true, exitCode: 0);
    } catch (e) {
      return _mergeFailure(-1, e.toString());
    }
  }

  /// Runs the copying `zucchini_merge` and writes its output back into
  /// [skelPtr], failing rather than truncating if the output size differs.
  static ZucchiniMergeResult _mergeCopyFallbackPath(
    Pointer<Uint8> skelPtr,
    int skelLen,
    Pointer<Uint8> refsPtr,
    int refsLen,
  ) {
    return _withNativeOutput(_merge, skelPtr, skelLen, refsPtr, refsLen, (
      status,
      outPtr,
      outSize,
    ) {
      if (status != 0) {
        return _mergeFailure(status, 'zucchini_merge status code $status');
      }
      if (outSize != skelLen) {
        return _mergeFailure(
          1,
          'Merged output size mismatch for in-place pointer merge',
        );
      }
      if (outPtr != nullptr) {
        skelPtr.asTypedList(skelLen).setAll(0, outPtr.asTypedList(outSize));
      }
      return ZucchiniMergeResult(success: true, exitCode: 0);
    });
  }

  static ZucchiniMergeResult _mergeFailure(int exitCode, String message) {
    return ZucchiniMergeResult(
      success: false,
      exitCode: exitCode,
      errorMessage: message,
    );
  }

  /// Generates a patch between [oldBytes] and [newBytes] in memory.
  static Uint8List? generatePatch(Uint8List oldBytes, Uint8List newBytes) {
    if (!isAvailable) return null;
    return _runBytesOp(_gen, oldBytes, newBytes);
  }

  /// Applies a patch to [oldBytes] in memory.
  static Uint8List? applyPatch(Uint8List oldBytes, Uint8List patchBytes) {
    if (!isAvailable) return null;
    return _runBytesOp(_apply, oldBytes, patchBytes);
  }

  /// Runs [op] on native copies of [first] and [second] and returns its
  /// output as a Dart [Uint8List], or `null` on failure or empty output.
  static Uint8List? _runBytesOp(
    _ZucchiniBinaryOp op,
    Uint8List first,
    Uint8List second,
  ) {
    try {
      return _withNativeCopies(
        first,
        second,
        (firstPtr, secondPtr) => _withNativeOutput(
          op,
          firstPtr,
          first.length,
          secondPtr,
          second.length,
          (status, outPtr, outSize) =>
              (status == 0 && outPtr != nullptr && outSize > 0)
              ? Uint8List.fromList(outPtr.asTypedList(outSize))
              : null,
        ),
      );
    } catch (_) {
      return null;
    }
  }

  /// Calls [op] with fresh output parameters and passes its status and
  /// C-allocated output buffer to [handle].
  ///
  /// The output buffer is released with [_freeBuffer] after [handle] returns,
  /// so [handle] must copy any bytes it needs to keep.
  static R _withNativeOutput<R>(
    _ZucchiniBinaryOp op,
    Pointer<Uint8> first,
    int firstLen,
    Pointer<Uint8> second,
    int secondLen,
    R Function(int status, Pointer<Uint8> outPtr, int outSize) handle,
  ) {
    Pointer<Pointer<Uint8>> outPtrPtr = nullptr;
    Pointer<Size> outSizePtr = nullptr;
    try {
      outPtrPtr = calloc<Pointer<Uint8>>();
      outSizePtr = calloc<Size>();
      final status = op(
        first,
        firstLen,
        second,
        secondLen,
        outPtrPtr,
        outSizePtr,
      );
      return handle(status, outPtrPtr.value, outSizePtr.value);
    } finally {
      if (outPtrPtr != nullptr) {
        _freeBuffer(outPtrPtr.value);
        calloc.free(outPtrPtr);
      }
      if (outSizePtr != nullptr) calloc.free(outSizePtr);
    }
  }

  /// Copies [first] and [second] into native `malloc` buffers, passes them to
  /// [body], and frees both buffers afterwards.
  static R _withNativeCopies<R>(
    Uint8List first,
    Uint8List second,
    R Function(Pointer<Uint8> firstPtr, Pointer<Uint8> secondPtr) body,
  ) {
    Pointer<Uint8> firstPtr = nullptr;
    Pointer<Uint8> secondPtr = nullptr;
    try {
      firstPtr = _copyToNative(first);
      secondPtr = _copyToNative(second);
      return body(firstPtr, secondPtr);
    } finally {
      if (firstPtr != nullptr) malloc.free(firstPtr);
      if (secondPtr != nullptr) malloc.free(secondPtr);
    }
  }

  /// Copies [bytes] into a new `package:ffi` `malloc` buffer of at least one
  /// byte, which the caller must free with `malloc.free`.
  static Pointer<Uint8> _copyToNative(Uint8List bytes) {
    final ptr = malloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return ptr;
  }
}
