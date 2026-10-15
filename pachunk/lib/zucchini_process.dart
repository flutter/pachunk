import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'src/ffi/zucchini_ffi.dart';

export 'src/ffi/zucchini_ffi.dart'
    show ZucchiniMergeResult, ZucchiniPointerSplitResult, ZucchiniSplitResult;

/// In-process Zucchini C++ core runner using Dart FFI bindings.
class ZucchiniRunner {
  /// Splits an input binary file into skeleton (B_norm) and refs (B_refs) using in-process FFI.
  static ZucchiniSplitResult split(String inputPath) {
    final file = File(inputPath);
    if (!file.existsSync()) {
      return ZucchiniSplitResult(
        success: false,
        exitCode: -1,
        errorMessage: 'File not found: $inputPath',
      );
    }
    return ZucchiniFfi.splitInPlace(file.readAsBytesSync());
  }

  /// Splits an input binary from in-memory bytes into skeleton and refs using in-process FFI.
  static ZucchiniSplitResult splitBytes(Uint8List inputBytes) {
    return ZucchiniFfi.splitBytes(inputBytes);
  }

  /// Splits [inputBytes] in-place, overwriting [inputBytes] with skeleton bytes on success.
  static ZucchiniSplitResult splitInPlace(Uint8List inputBytes) {
    return ZucchiniFfi.splitInPlace(inputBytes);
  }

  /// Splits native [dataPtr] of [dataLen] bytes in-place without Dart heap allocations.
  /// On success, [dataPtr] contains the normalized skeleton bytes and the returned
  /// [ZucchiniPointerSplitResult] holds the `package:ffi` `malloc` address and length
  /// of `B_refs`, which the caller must free with `malloc.free`.
  static ZucchiniPointerSplitResult splitInPlacePointer(
    Pointer<Uint8> dataPtr,
    int dataLen,
  ) {
    return ZucchiniFfi.splitInPlacePointer(dataPtr, dataLen);
  }

  /// Merges from memory buffers using in-process FFI.
  static ZucchiniMergeResult mergeBytes(
    Uint8List skeletonBytes,
    Uint8List refsBytes,
  ) {
    return ZucchiniFfi.mergeBytes(skeletonBytes, refsBytes);
  }

  /// Merges native [skelPtr] and [refsPtr] in-place inside [skelPtr] without Dart heap allocations.
  static ZucchiniMergeResult mergeInPlacePointer(
    Pointer<Uint8> skelPtr,
    int skelLen,
    Pointer<Uint8> refsPtr,
    int refsLen,
  ) {
    return ZucchiniFfi.mergeInPlacePointer(skelPtr, skelLen, refsPtr, refsLen);
  }
}
