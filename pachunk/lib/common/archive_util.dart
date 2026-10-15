// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:ffi';
import 'dart:io' as io;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:pachunk/src/ffi/libdeflate_ffi.dart';

import 'off_heap_arena.dart';
import 'schema.dart';

export 'off_heap_arena.dart' show OffHeapBuffer;

/// Maximum number of bytes a single archive entry may inflate to (512 MiB).
///
/// Matches the default `maxOutputSize` enforced by [LibdeflateFfi], so the
/// `io.ZLibDecoder` fallback can never exceed the native decoder's bound.
const int kMaxArchiveEntryInflateBytes = 512 * 1024 * 1024;

/// Maximum cumulative number of uncompressed bytes (2 GiB) that an eager
/// unroll ([ArchiveUtil.unrollArchive] or
/// [ArchiveUtil.unrollArchiveFromPointer]) may materialize for one archive.
const int kMaxTotalUnrolledBytes = 2 * 1024 * 1024 * 1024;

/// `PK\x03\x04` local file header signature.
const int _kSigLocal = 0x04034B50;

/// `PK\x01\x02` central directory file header signature.
const int _kSigCentral = 0x02014B50;

/// `PK\x05\x06` end of central directory record signature.
const int _kSigEocd = 0x06054B50;

/// `PK\x07\x08` optional data descriptor signature.
const int _kSigDataDescriptor = 0x08074B50;

/// Largest window (22-byte EOCD + 65,535-byte comment) searched for the EOCD.
const int _kMaxEocdSearch = 65557;

/// Largest value representable in a ZIP32 16-bit field.
const int _kZip16Max = 0xFFFF;

/// Largest value representable in a ZIP32 32-bit field.
const int _kZip32Max = 0xFFFFFFFF;

/// ZIP compression method `0` (STORE).
const int _kMethodStore = 0;

/// ZIP compression method `8` (DEFLATE).
const int _kMethodDeflate = 8;

/// `LIBDEFLATE_INSUFFICIENT_SPACE` from `libdeflate.h`.
const int _kLibdeflateInsufficientSpace = 3;

/// Whether [error] from a [LibdeflateFfi] inflate call must propagate instead
/// of triggering the bounded `io.ZLibDecoder` fallback.
///
/// `LIBDEFLATE_INSUFFICIENT_SPACE` (status `3`) means the stream inflates to
/// more bytes than the archive declared, a [RangeError] means the declared
/// size exceeds the native output cap, and a [FormatException] means the
/// archive itself is malformed. Retrying any of them would let a malicious
/// entry bypass the declared-size bound.
bool _isInflateSizeViolation(Object error) =>
    error is RangeError ||
    error is FormatException ||
    (error is LibdeflateException &&
        error.status == _kLibdeflateInsufficientSpace);

/// Represents a single file entry within an archive (JAR / ZIP / TAR).
class ArchiveEntry {
  final String name;
  final Uint8List _data;
  final int mode;
  final int lastModTime;
  final OffHeapBuffer? offHeapBuffer;
  final Uint8List? precompressedData;
  final int? precompressedOffHeapAddress;
  final int? precompressedOffHeapLength;
  final int? precomputedCrc32;
  final int? compressionMethod;
  final int? precomputedUncompressedSize;

  /// Default DOS Epoch: 1980-01-01 00:00:00 UTC (315532800 seconds).
  static const int kDosEpochTimestamp = 315532800;

  /// Default POSIX permissions: 0644 (420 decimal / 0x1A4).
  static const int kDefaultPosixMode = 0x1A4;

  ArchiveEntry({
    required this.name,
    required this._data,
    this.mode = kDefaultPosixMode,
    this.lastModTime = kDosEpochTimestamp,
    this.offHeapBuffer,
    this.precompressedData,
    this.precompressedOffHeapAddress,
    this.precompressedOffHeapLength,
    this.precomputedCrc32,
    this.compressionMethod,
    this.precomputedUncompressedSize,
  });

  /// The entry's uncompressed bytes.
  ///
  /// For entries backed by [offHeapBuffer], this is a fresh zero-copy view
  /// that throws a [StateError] once the buffer has been freed, so a freed
  /// entry never exposes a dangling view of released native memory.
  Uint8List get data =>
      offHeapBuffer != null ? offHeapBuffer!.asTypedList() : _data;

  /// The native off-heap memory address of the uncompressed entry payload, if backed by [offHeapBuffer].
  int? get offHeapAddress => offHeapBuffer?.address;

  /// The byte length of the off-heap buffer, if backed by [offHeapBuffer].
  int? get offHeapLength => offHeapBuffer?.length;

  /// Zero-copy [Uint8List] view of the entry's uncompressed bytes.
  Uint8List get bytes => data;

  /// Whether [mode] carries the POSIX symbolic link file type (`S_IFLNK`).
  bool get isSymlink => (mode & 0xF000) == 0xA000;

  /// Whether any underlying off-heap buffer has been freed.
  bool get isFreed =>
      (offHeapBuffer?.isFreed ?? false) || _precompressedOffHeapFreed;

  /// The pre-compressed payload, read from the off-heap address when present.
  ///
  /// Throws a [StateError] if the off-heap pre-compressed buffer was freed.
  Uint8List? get effectivePrecompressedData {
    if (_precompressedOffHeapFreed) {
      throw StateError(
        'ArchiveEntry precompressed off-heap buffer has already been freed',
      );
    }
    final address = precompressedOffHeapAddress;
    final length = precompressedOffHeapLength;
    if (address == null || length == null) return precompressedData;
    if (length <= 0 || address == 0) return Uint8List(0);
    return Pointer<Uint8>.fromAddress(address).asTypedList(length);
  }

  /// Creates an [ArchiveEntry] backed by an off-heap native memory [offHeapBuffer].
  factory ArchiveEntry.offHeap({
    required String name,
    required OffHeapBuffer offHeapBuffer,
    int mode = kDefaultPosixMode,
    int lastModTime = kDosEpochTimestamp,
    int? precomputedCrc32,
    int? compressionMethod,
  }) {
    return ArchiveEntry(
      name: name,
      data: Uint8List(0),
      mode: mode,
      lastModTime: lastModTime,
      offHeapBuffer: offHeapBuffer,
      precomputedCrc32: precomputedCrc32,
      compressionMethod: compressionMethod,
      precomputedUncompressedSize: offHeapBuffer.length,
    );
  }

  /// Creates an [ArchiveEntry] with pre-deflated data and pre-computed CRC32 for O(1) container assembly.
  factory ArchiveEntry.precompressed({
    required String name,
    required Uint8List data,
    required Uint8List precompressedData,
    required int precomputedCrc32,
    required int compressionMethod,
    int mode = kDefaultPosixMode,
    int lastModTime = kDosEpochTimestamp,
    int? precomputedUncompressedSize,
    int? precompressedOffHeapAddress,
    int? precompressedOffHeapLength,
  }) {
    return ArchiveEntry(
      name: name,
      data: data,
      mode: mode,
      lastModTime: lastModTime,
      precompressedData: precompressedData,
      precompressedOffHeapAddress: precompressedOffHeapAddress,
      precompressedOffHeapLength: precompressedOffHeapLength,
      precomputedCrc32: precomputedCrc32,
      compressionMethod: compressionMethod,
      precomputedUncompressedSize: precomputedUncompressedSize ?? data.length,
    );
  }

  bool _precompressedOffHeapFreed = false;

  /// Frees the underlying off-heap memory buffer if present.
  void free() {
    offHeapBuffer?.free();
    _freePrecompressed();
  }

  /// Frees the off-heap pre-compressed payload at
  /// [precompressedOffHeapAddress], if any, exactly once.
  void _freePrecompressed() {
    final address = precompressedOffHeapAddress;
    if (_precompressedOffHeapFreed || address == null || address == 0) return;
    _precompressedOffHeapFreed = true;
    malloc.free(Pointer<Uint8>.fromAddress(address));
  }
}

/// Frees every entry in [entries].
void _freeAll(Iterable<ArchiveEntry> entries) {
  for (final entry in entries) {
    entry.free();
  }
}

// =============================================================================
// ZIP record parsing
// =============================================================================

/// The fields of the End of Central Directory record used by the readers.
typedef _EocdRecord = ({
  int totalEntries,
  int centralDirSize,
  int centralDirOffset,
});

/// One parsed Central Directory file header.
typedef _CentralDirHeader = ({
  String rawName,
  int compressionMethod,
  int dosTime,
  int dosDate,
  int crc32,
  int compressedSize,
  int uncompressedSize,
  int externalAttrs,
  int localHeaderOffset,
  int nextOffset,
});

/// One local file header found by the sequential (EOCD-less) scanner.
typedef _LocalEntryHeader = ({
  String rawName,
  int compressionMethod,
  int dosTime,
  int dosDate,
  int crc32,
  int uncompressedSize,
  int dataStart,
  int compressedSize,
  int nextOffset,
});

/// The resolved payload of an entry: its absolute [start] offset and a view.
typedef _EntryPayload = ({int start, Uint8List slice});

/// A wanted entry whose raw compressed payload will be copied from disk.
typedef _RawCandidate = ({String name, _CentralDirHeader cd});

/// Locates the End of Central Directory record within the last 65,557 bytes
/// of the [len]-byte buffer viewed by [data], or returns `null`.
_EocdRecord? _locateEocd(ByteData data, int len) {
  final searchEnd = len >= _kMaxEocdSearch ? len - _kMaxEocdSearch : 0;
  for (int i = len - 22; i >= searchEnd; i--) {
    if (data.getUint32(i, Endian.little) == _kSigEocd) {
      return (
        totalEntries: data.getUint16(i + 10, Endian.little),
        centralDirSize: data.getUint32(i + 12, Endian.little),
        centralDirOffset: data.getUint32(i + 16, Endian.little),
      );
    }
  }
  return null;
}

/// Yields the Central Directory headers stored in `bytes[start, end)`.
///
/// When [totalEntries] is the ZIP64 sentinel `0xFFFF`, the directory is walked
/// by byte range instead of trusting the 16-bit counter.
///
/// Throws a [FormatException] if the directory is truncated or corrupt.
Iterable<_CentralDirHeader> _iterateCentralDir(
  ByteData data,
  Uint8List bytes,
  int start,
  int end,
  int totalEntries,
) sync* {
  final walkByRange = totalEntries == _kZip16Max;
  int cur = start;
  for (int e = 0; walkByRange || e < totalEntries; e++) {
    if (cur + 46 > end) {
      if (walkByRange) return;
      throw FormatException(
        'ZIP central directory truncated after $e of $totalEntries entries',
      );
    }
    final header = _parseCentralDirHeader(data, bytes, cur, end);
    yield header;
    cur = header.nextOffset;
  }
}

/// Parses the Central Directory file header at [cur], which must end at or
/// before [end].
_CentralDirHeader _parseCentralDirHeader(
  ByteData data,
  Uint8List bytes,
  int cur,
  int end,
) {
  if (data.getUint32(cur, Endian.little) != _kSigCentral) {
    throw FormatException(
      'Invalid ZIP central directory header signature at offset $cur',
    );
  }
  final nameLen = data.getUint16(cur + 28, Endian.little);
  final nextOffset =
      cur +
      46 +
      nameLen +
      data.getUint16(cur + 30, Endian.little) +
      data.getUint16(cur + 32, Endian.little);
  if (nextOffset > end) {
    throw FormatException(
      'ZIP central directory header at offset $cur overruns the directory',
    );
  }
  return (
    rawName: utf8.decode(
      Uint8List.sublistView(bytes, cur + 46, cur + 46 + nameLen),
      allowMalformed: true,
    ),
    compressionMethod: data.getUint16(cur + 10, Endian.little),
    dosTime: data.getUint16(cur + 12, Endian.little),
    dosDate: data.getUint16(cur + 14, Endian.little),
    crc32: data.getUint32(cur + 16, Endian.little),
    compressedSize: data.getUint32(cur + 20, Endian.little),
    uncompressedSize: data.getUint32(cur + 24, Endian.little),
    externalAttrs: data.getUint32(cur + 38, Endian.little),
    localHeaderOffset: data.getUint32(cur + 42, Endian.little),
    nextOffset: nextOffset,
  );
}

/// Resolves the payload of the Central Directory entry [cd] through its local
/// file header.
///
/// Throws a [FormatException] if the local header is missing or the payload
/// overruns [bytes].
_EntryPayload _resolveEntryPayloadSlice(
  ByteData data,
  Uint8List bytes,
  _CentralDirHeader cd,
) {
  final lho = cd.localHeaderOffset;
  if (lho + 30 > bytes.length ||
      data.getUint32(lho, Endian.little) != _kSigLocal) {
    throw FormatException(
      'Missing ZIP local file header for "${cd.rawName}" at offset $lho',
    );
  }
  final start =
      lho +
      30 +
      data.getUint16(lho + 26, Endian.little) +
      data.getUint16(lho + 28, Endian.little);
  final end = start + cd.compressedSize;
  if (end > bytes.length) {
    throw FormatException(
      'ZIP entry "${cd.rawName}" payload overruns the archive',
    );
  }
  return (start: start, slice: Uint8List.sublistView(bytes, start, end));
}

/// Parses the local file header at [cur] for the sequential scanner, or
/// returns `null` at the end of the local file records.
_LocalEntryHeader? _scanNextSequentialEntry(
  ByteData data,
  Uint8List bytes,
  int cur,
) {
  final len = bytes.length;
  if (cur + 30 > len || data.getUint32(cur, Endian.little) != _kSigLocal) {
    return null;
  }
  final nameLen = data.getUint16(cur + 26, Endian.little);
  if (cur + 30 + nameLen > len) return null;
  final dataStart =
      cur + 30 + nameLen + data.getUint16(cur + 28, Endian.little);
  final hasDataDescriptor = (data.getUint16(cur + 6, Endian.little) & 8) != 0;
  int compressedSize = data.getUint32(cur + 18, Endian.little);
  if (hasDataDescriptor && compressedSize == 0) {
    compressedSize = _findNextZipSignature(data, dataStart, len) - dataStart;
  }
  final dataEnd = dataStart + compressedSize;
  if (dataEnd > len) return null;
  return (
    rawName: utf8.decode(
      Uint8List.sublistView(bytes, cur + 30, cur + 30 + nameLen),
      allowMalformed: true,
    ),
    compressionMethod: data.getUint16(cur + 8, Endian.little),
    dosTime: data.getUint16(cur + 10, Endian.little),
    dosDate: data.getUint16(cur + 12, Endian.little),
    crc32: data.getUint32(cur + 14, Endian.little),
    uncompressedSize: data.getUint32(cur + 22, Endian.little),
    dataStart: dataStart,
    compressedSize: compressedSize,
    nextOffset: _skipDataDescriptor(data, dataEnd, len, hasDataDescriptor),
  );
}

/// Returns the offset of the next local, central, or data-descriptor
/// signature at or after [from].
int _findNextZipSignature(ByteData data, int from, int len) {
  int offset = from;
  while (offset + 4 <= len) {
    final sig = data.getUint32(offset, Endian.little);
    if (sig == _kSigLocal ||
        sig == _kSigCentral ||
        sig == _kSigDataDescriptor) {
      break;
    }
    offset++;
  }
  return offset;
}

/// Returns the offset after the optional data descriptor that starts at [cur].
int _skipDataDescriptor(ByteData data, int cur, int len, bool present) {
  if (!present || cur + 12 > len) return cur;
  return data.getUint32(cur, Endian.little) == _kSigDataDescriptor
      ? cur + 16
      : cur + 12;
}

/// The declared uncompressed size of a sequentially scanned entry, or `null`
/// when the local header leaves it unknown (zero).
int? _sequentialExpectedSize(_LocalEntryHeader local) =>
    local.uncompressedSize > 0 ? local.uncompressedSize : null;

/// Converts a DOS [dosDate] and [dosTime] pair to UNIX epoch seconds.
int _dosToUnixEpoch(int dosDate, int dosTime) {
  if (dosDate == 0) return ArchiveEntry.kDosEpochTimestamp;
  try {
    return DateTime.utc(
          ((dosDate >> 9) & 0x7F) + 1980,
          ((dosDate >> 5) & 0x0F).clamp(1, 12),
          (dosDate & 0x1F).clamp(1, 31),
          ((dosTime >> 11) & 0x1F).clamp(0, 23),
          ((dosTime >> 5) & 0x3F).clamp(0, 59),
          ((dosTime & 0x1F) * 2).clamp(0, 59),
        ).millisecondsSinceEpoch ~/
        1000;
  } catch (_) {
    return ArchiveEntry.kDosEpochTimestamp;
  }
}

/// A DOS time/date pair written into ZIP headers.
typedef _DosStamp = ({int dosTime, int dosDate});

/// Converts [overrideTimestamp] (UNIX seconds) to a DOS time/date pair,
/// defaulting to the DOS epoch (1980-01-01 00:00:00 UTC).
_DosStamp _unixEpochToDos(int? overrideTimestamp) {
  if (overrideTimestamp == null) return (dosTime: 0x0000, dosDate: 0x0021);
  final dt = DateTime.fromMillisecondsSinceEpoch(
    overrideTimestamp * 1000,
    isUtc: true,
  );
  return (
    dosTime: ((dt.hour << 11) | (dt.minute << 5) | (dt.second ~/ 2)) & 0xFFFF,
    dosDate: (((dt.year - 1980) << 9) | (dt.month << 5) | dt.day) & 0xFFFF,
  );
}

// =============================================================================
// Bounded entry decoding
// =============================================================================

/// Accumulates inflated chunks, throwing once more than [limit] bytes arrive.
final class _BoundedByteSink implements Sink<List<int>> {
  _BoundedByteSink(this.limit);

  /// The maximum number of bytes accepted.
  final int limit;

  final BytesBuilder _builder = BytesBuilder();

  @override
  void add(List<int> chunk) {
    if (_builder.length + chunk.length > limit) {
      throw FormatException(
        'Inflated DEFLATE stream exceeds the $limit-byte limit',
      );
    }
    _builder.add(chunk);
  }

  @override
  void close() {}

  /// Returns the accumulated bytes.
  Uint8List takeBytes() => _builder.takeBytes();
}

/// Inflates the raw DEFLATE [payloadSlice] with `io.ZLibDecoder`, aborting
/// with a [FormatException] as soon as the output exceeds [maxEntryBytes]
/// (or [expectedSize] when it is positive).
Uint8List _inflateBounded(
  Uint8List payloadSlice, {
  required int expectedSize,
  int maxEntryBytes = kMaxArchiveEntryInflateBytes,
}) {
  final limit = expectedSize > 0 && expectedSize < maxEntryBytes
      ? expectedSize
      : maxEntryBytes;
  final sink = _BoundedByteSink(limit);
  try {
    io.ZLibDecoder(raw: true).startChunkedConversion(sink)
      ..add(payloadSlice)
      ..close();
  } on FormatException {
    rethrow;
  } catch (error) {
    throw FormatException('Raw DEFLATE stream failed to inflate: $error');
  }
  return sink.takeBytes();
}

/// Throws a [FormatException] unless [method] is STORE (`0`) or DEFLATE (`8`).
void _requireSupportedMethod(String name, int method) {
  if (method != _kMethodStore && method != _kMethodDeflate) {
    throw FormatException(
      'Unsupported ZIP compression method $method for entry "$name"',
    );
  }
}

/// Whether an entry with a [payloadLength]-byte payload decodes to zero bytes.
///
/// A `null` [expectedSize] means the size is unknown. Throws a
/// [FormatException] when a non-empty entry has no payload.
bool _isEmptyPayload(String name, int payloadLength, int? expectedSize) {
  if (expectedSize == 0) return true;
  if (payloadLength > 0) return false;
  if (expectedSize == null) return true;
  throw FormatException(
    'ZIP entry "$name" declares $expectedSize bytes but has no payload',
  );
}

/// Throws a [FormatException] if [actual] differs from a known [expected].
void _verifyInflatedSize(String name, int actual, int? expected) {
  if (expected != null && actual != expected) {
    throw FormatException(
      'ZIP entry "$name" decoded to $actual bytes but declares $expected',
    );
  }
}

/// Decodes a STORE or DEFLATE [slice] onto the Dart heap.
Uint8List _inflateEntryToHeap(
  String name,
  int method,
  Uint8List slice,
  int? expectedSize,
  int maxEntryBytes,
) {
  _requireSupportedMethod(name, method);
  if (_isEmptyPayload(name, slice.length, expectedSize)) return Uint8List(0);
  final out = method == _kMethodStore
      ? Uint8List.fromList(slice)
      : _inflateDeflateToHeap(slice, expectedSize, maxEntryBytes);
  _verifyInflatedSize(name, out.length, expectedSize);
  return out;
}

/// Inflates a DEFLATE [slice] onto the Dart heap.
Uint8List _inflateDeflateToHeap(
  Uint8List slice,
  int? expectedSize,
  int maxEntryBytes,
) {
  if (expectedSize != null && LibdeflateFfi.isAvailable) {
    try {
      return LibdeflateFfi.deflateDecompress(
        slice,
        expectedSize,
        maxOutputSize: maxEntryBytes,
      );
    } catch (error) {
      if (_isInflateSizeViolation(error)) rethrow;
    }
  }
  return _inflateBounded(
    slice,
    expectedSize: expectedSize ?? 0,
    maxEntryBytes: maxEntryBytes,
  );
}

/// Decodes a STORE or DEFLATE [slice] (located at native [src]) into a new
/// [OffHeapBuffer].
OffHeapBuffer _inflateEntryToOffHeap(
  String name,
  int method,
  Pointer<Uint8> src,
  Uint8List slice,
  int? expectedSize,
  int maxEntryBytes,
) {
  _requireSupportedMethod(name, method);
  if (_isEmptyPayload(name, slice.length, expectedSize)) {
    return OffHeapBuffer.fromPointer(nullptr, 0);
  }
  final buf = method == _kMethodStore
      ? OffHeapBuffer.fromBytes(slice)
      : _inflateDeflateToOffHeap(src, slice, expectedSize, maxEntryBytes);
  try {
    _verifyInflatedSize(name, buf.length, expectedSize);
  } catch (_) {
    buf.free();
    rethrow;
  }
  return buf;
}

/// Inflates a DEFLATE [slice] (located at native [src]) off-heap.
OffHeapBuffer _inflateDeflateToOffHeap(
  Pointer<Uint8> src,
  Uint8List slice,
  int? expectedSize,
  int maxEntryBytes,
) {
  if (expectedSize != null && LibdeflateFfi.isAvailable) {
    try {
      final decomp = LibdeflateFfi.deflateDecompressPointerToOffHeap(
        src,
        slice.length,
        expectedSize,
        maxOutputSize: maxEntryBytes,
      );
      return OffHeapBuffer.fromAddress(decomp.address, decomp.length);
    } catch (error) {
      if (_isInflateSizeViolation(error)) rethrow;
    }
  }
  return OffHeapBuffer.fromBytes(
    _inflateBounded(
      slice,
      expectedSize: expectedSize ?? 0,
      maxEntryBytes: maxEntryBytes,
    ),
  );
}

/// Tracks the cumulative uncompressed bytes of an eager unroll.
final class _UnrollBudget {
  _UnrollBudget(this.maxTotalBytes);

  /// The cap, or `null` for no cap.
  final int? maxTotalBytes;

  int _total = 0;

  /// Adds [bytes] to the running total, throwing a [FormatException] once the
  /// total exceeds [maxTotalBytes].
  void reserve(int bytes) {
    _total += bytes;
    final max = maxTotalBytes;
    if (max != null && _total > max) {
      throw FormatException('Archive unrolls to more than $max bytes');
    }
  }
}

/// Returns the POSIX mode stored in [externalAttrs], or the canonical mode
/// derived from [name] and [view] when none is stored.
int _resolveCentralDirMode(int externalAttrs, String name, Uint8List view) {
  final posixMode = (externalAttrs >> 16) & 0xFFFF;
  return posixMode != 0
      ? posixMode
      : ArchiveUtil.determineEffectiveMode(name, view);
}

/// Wraps [buf] in an off-heap [ArchiveEntry], freeing [buf] if that fails.
ArchiveEntry _offHeapEntry(
  OffHeapBuffer buf,
  String name, {
  required int Function(Uint8List view) resolveMode,
  required int lastModTime,
  required int crc32,
  required int compressionMethod,
}) {
  try {
    return ArchiveEntry.offHeap(
      name: name,
      offHeapBuffer: buf,
      mode: resolveMode(buf.asTypedList()),
      lastModTime: lastModTime,
      precomputedCrc32: crc32,
      compressionMethod: compressionMethod,
    );
  } catch (_) {
    buf.free();
    rethrow;
  }
}

/// Walks every Central Directory entry of the in-memory ZIP [bytes],
/// invoking [onEntry] with the sanitized name and payload of each accepted
/// file entry.
///
/// Returns `false` without invoking [onEntry] when [bytes] has no usable End
/// of Central Directory record.
bool _walkCentralDir(
  Uint8List bytes, {
  required void Function(_CentralDirHeader cd, String name, _EntryPayload p)
  onEntry,
  bool Function(String entryName, int uncompressedSize)? shouldExtract,
  int? maxTotalBytes,
}) {
  final data = ByteData.sublistView(bytes);
  final eocd = _locateEocd(data, bytes.length);
  if (eocd == null) return false;
  final centralDirEnd = eocd.centralDirOffset + eocd.centralDirSize;
  if (centralDirEnd > bytes.length) return false;
  final budget = _UnrollBudget(maxTotalBytes);
  final headers = _iterateCentralDir(
    data,
    bytes,
    eocd.centralDirOffset,
    centralDirEnd,
    eocd.totalEntries,
  );
  for (final cd in headers) {
    final name = sanitizeArchiveEntryName(cd.rawName);
    if (name == null) continue;
    if (shouldExtract != null && !shouldExtract(name, cd.uncompressedSize)) {
      continue;
    }
    budget.reserve(cd.uncompressedSize);
    onEntry(cd, name, _resolveEntryPayloadSlice(data, bytes, cd));
  }
  return true;
}

/// Walks the local file headers of [bytes] in order, invoking [onEntry] for
/// each entry whose name survives sanitization.
void _walkSequentialEntries(
  Uint8List bytes,
  void Function(_LocalEntryHeader local, String name, Uint8List slice) onEntry,
) {
  final data = ByteData.sublistView(bytes);
  int cur = 0;
  while (true) {
    final local = _scanNextSequentialEntry(data, bytes, cur);
    if (local == null) return;
    final name = sanitizeArchiveEntryName(local.rawName);
    if (name != null) {
      final end = local.dataStart + local.compressedSize;
      onEntry(local, name, Uint8List.sublistView(bytes, local.dataStart, end));
    }
    cur = local.nextOffset;
  }
}

/// Releases the native buffers of [ArchiveEntry]s written by
/// [ArchiveUtil.createDeterministicZipToOffHeap], freeing every distinct
/// native address exactly once.
final class _EntryReleaser {
  final Map<int, int> _lastUse = <int, int>{};
  final Set<int> _released = <int>{};

  /// Records, for each native address, the index of its last user in
  /// [entries].
  void indexLastUses(Iterable<ArchiveEntry> entries) {
    int index = 0;
    for (final entry in entries) {
      for (final address in _nativeAddresses(entry)) {
        _lastUse[address] = index;
      }
      index++;
    }
  }

  /// Releases [entry] (at position [index]) unless a later entry shares one
  /// of its native buffers.
  void releaseIfLastUse(ArchiveEntry entry, int index) {
    if (_nativeAddresses(entry).every((a) => _lastUse[a] == index)) {
      _release(entry);
    }
  }

  /// Releases every entry in [entries] that is not yet released.
  void releaseAll(Iterable<ArchiveEntry> entries) {
    for (final entry in entries) {
      _release(entry);
    }
  }

  void _release(ArchiveEntry entry) {
    final offHeap = entry.offHeapAddress;
    if (offHeap == null || offHeap == 0 || _released.add(offHeap)) {
      entry.offHeapBuffer?.free();
    }
    final precompressed = entry.precompressedOffHeapAddress;
    if (precompressed == null ||
        precompressed == 0 ||
        _released.add(precompressed)) {
      entry._freePrecompressed();
    }
  }

  static Iterable<int> _nativeAddresses(ArchiveEntry entry) => <int?>[
    entry.offHeapAddress,
    entry.precompressedOffHeapAddress,
  ].nonNulls.where((address) => address != 0);
}

/// One entry encoded for a deterministic ZIP writer.
typedef _PreparedZipEntry = ({
  ArchiveEntry entry,
  Uint8List nameBytes,
  Uint8List compressedData,
  int uncompressedSize,
  int compressionMethod,
  int crc,
  int mode,
});

/// Options shared by the deterministic ZIP writers.
typedef _ZipWriteOptions = ({
  int level,
  int? overrideMode,
  bool allowUnsafeEntryNames,
  io.ZLibEncoder zlibEncoder,
});

/// Collaborators for [ArchiveUtil.atomicRenameWithTombstone].
final class _RenameOps {
  _RenameOps({
    required this.isWindows,
    required this.rename,
    required this.sleep,
    required this.delete,
    required this.backoffMs,
  });

  final bool isWindows;
  final void Function(io.File file, String newPath) rename;
  final void Function(Duration duration) sleep;
  final void Function(io.File file) delete;
  final List<int> backoffMs;

  /// Renames [source] to [targetPath], retrying transient failures with
  /// [backoffMs] delays on Windows.
  void renameWithBackoff(io.File source, String targetPath) {
    try {
      rename(source, targetPath);
      return;
    } on io.FileSystemException {
      if (!isWindows || backoffMs.isEmpty) rethrow;
    }
    io.FileSystemException? lastException;
    for (final delayMs in backoffMs) {
      sleep(Duration(milliseconds: delayMs));
      try {
        rename(source, targetPath);
        return;
      } on io.FileSystemException catch (e) {
        lastException = e;
      }
    }
    throw lastException!;
  }

  /// Moves the locked [destFile] aside to a tombstone, renames [tmpFile] into
  /// place, and best-effort deletes the tombstone.
  ///
  /// Returns `false` (after restoring [destFile] if it was moved) on failure.
  bool replaceViaTombstone(io.File tmpFile, io.File destFile) {
    final tombstone = _tombstoneFor(destFile);
    try {
      renameWithBackoff(destFile, tombstone.path);
    } catch (_) {
      return false;
    }
    try {
      renameWithBackoff(tmpFile, destFile.path);
    } catch (_) {
      _restore(tombstone, destFile);
      return false;
    }
    _deleteBestEffort(tombstone);
    return true;
  }

  void _restore(io.File tombstone, io.File destFile) {
    try {
      if (!destFile.existsSync() && tombstone.existsSync()) {
        rename(tombstone, destFile.path);
      }
    } catch (_) {}
  }

  void _deleteBestEffort(io.File tombstone) {
    try {
      if (tombstone.existsSync()) delete(tombstone);
    } catch (_) {}
  }

  /// Returns the `.<name>.old_<pid>_<micros>` tombstone sibling of [destFile].
  static io.File _tombstoneFor(io.File destFile) {
    final destBase = p.basename(destFile.path);
    final prefix = destBase.startsWith('.') ? '' : '.';
    final stamp = '${io.pid}_${DateTime.now().microsecondsSinceEpoch}';
    return io.File(
      p.join(p.dirname(destFile.path), '$prefix$destBase.old_$stamp'),
    );
  }
}

/// Deterministic Archive (.jar / .zip / .tar) Packer and Unroller using native libdeflate.
class ArchiveUtil {
  /// Computes CRC32 using hardware/SIMD acceleration if available, falling back to pure Dart.
  static int computeCrc32(Uint8List data) {
    return LibdeflateFfi.isCrc32Available
        ? LibdeflateFfi.crc32(data)
        : getCrc32(data);
  }

  /// Checks if [path] has an archive extension (.jar, .zip).
  static bool isArchive(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.jar') || lower.endsWith('.zip');
  }

  /// Unrolls in-memory bytes of a `.jar` or `.zip` from a native off-heap [Pointer]
  /// into a list of off-heap [ArchiveEntry]s backed by [OffHeapBuffer] allocations.
  ///
  /// Callers own the returned [ArchiveEntry] instances and must call [ArchiveEntry.free]
  /// when finished with each entry.
  ///
  /// Throws a [FormatException] if an entry uses an unsupported compression
  /// method, fails to inflate to its declared size, inflates past
  /// [maxEntryBytes], or if all entries together exceed [maxTotalBytes].
  static List<ArchiveEntry> unrollArchiveFromPointer(
    Pointer<Uint8> pointer,
    int length, {
    int maxEntryBytes = kMaxArchiveEntryInflateBytes,
    int maxTotalBytes = kMaxTotalUnrolledBytes,
  }) {
    if (length <= 0 || pointer == nullptr) return <ArchiveEntry>[];
    final entries = <ArchiveEntry>[];
    try {
      final viaCentralDir = _walkCentralDirOffHeap(
        pointer,
        length,
        maxEntryBytes: maxEntryBytes,
        maxTotalBytes: maxTotalBytes,
        onEntry: entries.add,
      );
      if (viaCentralDir) return entries;
    } catch (_) {
      _freeAll(entries);
      rethrow;
    }
    return _unrollArchiveSequentialOffHeap(
      pointer,
      length,
      maxEntryBytes,
      maxTotalBytes,
    );
  }

  /// Iterates through entries of a `.jar` or `.zip` stored in off-heap memory at
  /// [pointer] of [length] bytes, decompressing only entries accepted by [shouldExtract]
  /// one at a time into a temporary [OffHeapBuffer] that is freed immediately after
  /// [onEntry] returns.
  static void forEachEntryOffHeap(
    Pointer<Uint8> pointer,
    int length, {
    bool Function(String entryName, int uncompressedSize)? shouldExtract,
    required void Function(ArchiveEntry entry) onEntry,
  }) {
    if (length <= 0 || pointer == nullptr) return;
    void visit(ArchiveEntry entry) {
      try {
        onEntry(entry);
      } finally {
        entry.free();
      }
    }

    final viaCentralDir = _walkCentralDirOffHeap(
      pointer,
      length,
      shouldExtract: shouldExtract,
      maxEntryBytes: kMaxArchiveEntryInflateBytes,
      onEntry: visit,
    );
    if (viaCentralDir) return;

    // Fallback: Sequential Local File Header Scanner
    final entries = _unrollArchiveSequentialOffHeap(
      pointer,
      length,
      kMaxArchiveEntryInflateBytes,
      null,
    );
    try {
      for (final entry in entries) {
        if (shouldExtract == null ||
            shouldExtract(entry.name, entry.data.length)) {
          onEntry(entry);
        }
        entry.free();
      }
    } finally {
      _freeAll(entries);
    }
  }

  /// Walks the Central Directory of the off-heap ZIP at [pointer], decoding
  /// each accepted entry into an off-heap [ArchiveEntry] owned by [onEntry].
  static bool _walkCentralDirOffHeap(
    Pointer<Uint8> pointer,
    int length, {
    required int maxEntryBytes,
    required void Function(ArchiveEntry entry) onEntry,
    bool Function(String entryName, int uncompressedSize)? shouldExtract,
    int? maxTotalBytes,
  }) {
    return _walkCentralDir(
      pointer.asTypedList(length),
      shouldExtract: shouldExtract,
      maxTotalBytes: maxTotalBytes,
      onEntry: (cd, name, payload) {
        final buf = _inflateEntryToOffHeap(
          name,
          cd.compressionMethod,
          Pointer<Uint8>.fromAddress(pointer.address + payload.start),
          payload.slice,
          cd.uncompressedSize,
          maxEntryBytes,
        );
        onEntry(
          _offHeapEntry(
            buf,
            name,
            resolveMode: (view) =>
                _resolveCentralDirMode(cd.externalAttrs, name, view),
            lastModTime: _dosToUnixEpoch(cd.dosDate, cd.dosTime),
            crc32: cd.crc32,
            compressionMethod: cd.compressionMethod,
          ),
        );
      },
    );
  }

  /// Extracts raw compressed (or stored) payloads for [wantedNames] directly
  /// from an existing `.jar` or `.zip` [archiveFile] without decompressing them.
  ///
  /// Each returned [ArchiveEntry] is constructed via [ArchiveEntry.precompressed]
  /// with an off-heap buffer holding the exact compressed stream from [archiveFile],
  /// enabling O(1) passthrough when rerolling an archive with mostly unchanged entries.
  static Map<String, ArchiveEntry> extractRawCompressedEntriesFromFile(
    io.File archiveFile,
    Set<String> wantedNames, {
    Map<String, int>? expectedUncompressedSizes,
  }) {
    final result = <String, ArchiveEntry>{};
    if (wantedNames.isEmpty || !archiveFile.existsSync()) return result;

    final raf = archiveFile.openSync(mode: io.FileMode.read);
    try {
      final len = raf.lengthSync();
      final candidates = _collectRawCandidates(
        raf,
        len,
        wantedNames,
        expectedUncompressedSizes,
      );
      for (final c in candidates) {
        final entry = _readRawCandidate(raf, len, c);
        if (entry == null) continue;
        result.remove(c.name)?.free();
        result[c.name] = entry;
      }
      return result;
    } catch (_) {
      _freeAll(result.values);
      result.clear();
      return result;
    } finally {
      raf.closeSync();
    }
  }

  /// Reads the Central Directory of the [len]-byte archive open in [raf] and
  /// returns the wanted STORE/DEFLATE entries sorted by local header offset.
  static List<_RawCandidate> _collectRawCandidates(
    io.RandomAccessFile raf,
    int len,
    Set<String> wantedNames,
    Map<String, int>? expectedSizes,
  ) {
    final centralDir = _readCentralDirFromRaf(raf, len);
    if (centralDir == null) return const <_RawCandidate>[];
    final bytes = centralDir.bytes;
    final headers = _iterateCentralDir(
      ByteData.sublistView(bytes),
      bytes,
      0,
      bytes.length,
      centralDir.totalEntries,
    );
    final candidates = <_RawCandidate>[];
    for (final cd in headers) {
      final name = sanitizeArchiveEntryName(cd.rawName);
      if (name != null &&
          _isWantedRawCandidate(name, cd, wantedNames, expectedSizes)) {
        candidates.add((name: name, cd: cd));
      }
    }
    return candidates..sort(
      (a, b) => a.cd.localHeaderOffset.compareTo(b.cd.localHeaderOffset),
    );
  }

  /// Reads the raw Central Directory bytes of the [len]-byte archive in [raf].
  static ({Uint8List bytes, int totalEntries})? _readCentralDirFromRaf(
    io.RandomAccessFile raf,
    int len,
  ) {
    if (len < 22) return null;
    final tailSize = len < _kMaxEocdSearch ? len : _kMaxEocdSearch;
    raf.setPositionSync(len - tailSize);
    final tail = raf.readSync(tailSize);
    final eocd = _locateEocd(ByteData.sublistView(tail), tail.length);
    if (eocd == null || eocd.centralDirOffset + eocd.centralDirSize > len) {
      return null;
    }
    raf.setPositionSync(eocd.centralDirOffset);
    final bytes = raf.readSync(eocd.centralDirSize);
    if (bytes.length != eocd.centralDirSize) return null;
    return (bytes: bytes, totalEntries: eocd.totalEntries);
  }

  /// Whether the Central Directory entry [cd] named [name] is a wanted,
  /// passthrough-compatible entry of the expected size.
  static bool _isWantedRawCandidate(
    String name,
    _CentralDirHeader cd,
    Set<String> wantedNames,
    Map<String, int>? expectedSizes,
  ) {
    if (!wantedNames.contains(name)) return false;
    if (cd.compressionMethod != _kMethodStore &&
        cd.compressionMethod != _kMethodDeflate) {
      return false;
    }
    final expectedSize = expectedSizes?[name];
    return expectedSize == null || expectedSize == cd.uncompressedSize;
  }

  /// Copies the raw payload of candidate [c] off-heap, or returns `null` when
  /// its local file header is missing or truncated.
  static ArchiveEntry? _readRawCandidate(
    io.RandomAccessFile raf,
    int len,
    _RawCandidate c,
  ) {
    final cd = c.cd;
    final dataStart = _readLocalPayloadStart(raf, len, cd.localHeaderOffset);
    if (dataStart == null || dataStart + cd.compressedSize > len) return null;
    final rawBuf = cd.compressedSize > 0
        ? OffHeapBuffer.fromRandomAccessFile(raf, dataStart, cd.compressedSize)
        : null;
    final posixMode = (cd.externalAttrs >> 16) & 0xFFFF;
    return ArchiveEntry.precompressed(
      name: c.name,
      data: Uint8List(0),
      precompressedData: Uint8List(0),
      precompressedOffHeapAddress: rawBuf?.address,
      precompressedOffHeapLength: rawBuf?.length,
      precomputedCrc32: cd.crc32,
      compressionMethod: cd.compressionMethod,
      mode: posixMode != 0 ? posixMode : ArchiveEntry.kDefaultPosixMode,
      precomputedUncompressedSize: cd.uncompressedSize,
    );
  }

  /// Returns the payload offset of the local file header at [lho] in [raf].
  static int? _readLocalPayloadStart(
    io.RandomAccessFile raf,
    int len,
    int lho,
  ) {
    if (lho + 30 > len) return null;
    raf.setPositionSync(lho);
    final header = raf.readSync(30);
    if (header.length != 30) return null;
    final data = ByteData.sublistView(header);
    if (data.getUint32(0, Endian.little) != _kSigLocal) return null;
    return lho +
        30 +
        data.getUint16(26, Endian.little) +
        data.getUint16(28, Endian.little);
  }

  /// Fast deterministic unroller for `.jar` / `.zip` files using native `libdeflate`.
  /// Skips directory entries and normalizes path separators to forward slashes.
  ///
  /// Throws a [FormatException] if an entry uses an unsupported compression
  /// method, fails to inflate to its declared size, inflates past
  /// [maxEntryBytes], or if all entries together exceed [maxTotalBytes].
  static List<ArchiveEntry> unrollArchive(
    Uint8List archiveBytes, {
    int maxEntryBytes = kMaxArchiveEntryInflateBytes,
    int maxTotalBytes = kMaxTotalUnrolledBytes,
  }) {
    if (archiveBytes.isEmpty) return <ArchiveEntry>[];
    final entries = <ArchiveEntry>[];
    final viaCentralDir = _walkCentralDir(
      archiveBytes,
      maxTotalBytes: maxTotalBytes,
      onEntry: (cd, name, payload) {
        final data = _inflateEntryToHeap(
          name,
          cd.compressionMethod,
          payload.slice,
          cd.uncompressedSize,
          maxEntryBytes,
        );
        entries.add(
          ArchiveEntry(
            name: name,
            data: data,
            mode: _resolveCentralDirMode(cd.externalAttrs, name, data),
            lastModTime: _dosToUnixEpoch(cd.dosDate, cd.dosTime),
            precomputedCrc32: cd.crc32,
            compressionMethod: cd.compressionMethod,
          ),
        );
      },
    );
    if (viaCentralDir) return entries;

    // Fallback: Sequential Local File Header Scanner (if EOCD missing or truncated)
    return _unrollArchiveSequential(archiveBytes, maxEntryBytes, maxTotalBytes);
  }

  static List<ArchiveEntry> _unrollArchiveSequentialOffHeap(
    Pointer<Uint8> pointer,
    int length,
    int maxEntryBytes,
    int? maxTotalBytes,
  ) {
    final entries = <ArchiveEntry>[];
    final budget = _UnrollBudget(maxTotalBytes);
    try {
      _walkSequentialEntries(pointer.asTypedList(length), (local, name, slice) {
        final buf = _inflateEntryToOffHeap(
          name,
          local.compressionMethod,
          Pointer<Uint8>.fromAddress(pointer.address + local.dataStart),
          slice,
          _sequentialExpectedSize(local),
          maxEntryBytes,
        );
        entries.add(
          _offHeapEntry(
            buf,
            name,
            resolveMode: (view) => determineEffectiveMode(name, view),
            lastModTime: _dosToUnixEpoch(local.dosDate, local.dosTime),
            crc32: local.crc32,
            compressionMethod: local.compressionMethod,
          ),
        );
        budget.reserve(buf.length);
      });
      return entries;
    } catch (_) {
      _freeAll(entries);
      rethrow;
    }
  }

  static List<ArchiveEntry> _unrollArchiveSequential(
    Uint8List archiveBytes,
    int maxEntryBytes,
    int? maxTotalBytes,
  ) {
    final entries = <ArchiveEntry>[];
    final budget = _UnrollBudget(maxTotalBytes);
    _walkSequentialEntries(archiveBytes, (local, name, slice) {
      final data = _inflateEntryToHeap(
        name,
        local.compressionMethod,
        slice,
        _sequentialExpectedSize(local),
        maxEntryBytes,
      );
      budget.reserve(data.length);
      entries.add(
        ArchiveEntry(
          name: name,
          data: data,
          mode: determineEffectiveMode(name, data),
          lastModTime: _dosToUnixEpoch(local.dosDate, local.dosTime),
          precomputedCrc32: local.crc32,
          compressionMethod: local.compressionMethod,
        ),
      );
    });
    return entries;
  }

  /// Determines the effective POSIX file mode for an artifact or archive member.
  /// Checks ELF/PE/Mach-O magic and path heuristics (`/bin/`, `.sh`, `.dylib`, `.so`)
  /// to guarantee canonical `0755` (`0x1ED`) execution bits across all builder OSes.
  /// Canonicalizes all permissions to `0755` (executables) / `0644` (regular files).
  ///
  /// A [currentMode] carrying the symbolic link file type (`S_IFLNK`) is
  /// returned unchanged so symlinks are never flattened into regular files.
  static int determineEffectiveMode(
    String relativePath,
    Uint8List bytes, [
    int? currentMode,
  ]) {
    if (currentMode != null && (currentMode & 0xF000) == 0xA000) {
      return currentMode;
    }
    final cleanPath = p.posix.normalize(relativePath.replaceAll('\\', '/'));
    final lower = cleanPath.toLowerCase();

    // 1. Non-executable file extensions that should remain non-executable (0644)
    final isExplicitNonExec =
        lower.endsWith('.jar') ||
        lower.endsWith('.zip') ||
        lower.endsWith('.tar') ||
        lower.endsWith('.gz') ||
        lower.endsWith('.xz') ||
        lower.endsWith('.zst') ||
        lower.endsWith('.class') ||
        lower.endsWith('.json') ||
        lower.endsWith('.txt') ||
        lower.endsWith('.md') ||
        lower.endsWith('.version') ||
        lower.endsWith('.stamp') ||
        lower.endsWith('.yaml') ||
        lower.endsWith('.xml') ||
        lower.endsWith('.dart') ||
        lower.endsWith('.pdb') ||
        lower.endsWith('.dll') ||
        lower.endsWith('.dex');

    final isExecByPath =
        (cleanPath.startsWith('bin/') && !cleanPath.startsWith('bin/cache/')) ||
        cleanPath.contains('/bin/') ||
        lower.endsWith('.sh') ||
        lower.endsWith('.dylib') ||
        lower.endsWith('.so');

    final isElfOrMachoOrPe =
        isElfMagic(bytes) ||
        isPeMagic(bytes) ||
        isSingleArchMachO(bytes) ||
        isUniversalMachO(bytes);

    final isExecutable =
        !isExplicitNonExec &&
        (isExecByPath ||
            isElfOrMachoOrPe ||
            (!io.Platform.isWindows &&
                currentMode != null &&
                (currentMode & 0x49) != 0));

    return isExecutable ? 0x1ED : ArchiveEntry.kDefaultPosixMode;
  }

  // ===========================================================================
  // Deterministic ZIP writers
  // ===========================================================================

  /// Computes the final canonical size and SHA-256 hash of the deterministic ZIP
  /// without holding the entire compressed archive in memory simultaneously.
  ///
  /// Guarantees bit-exact match with [createDeterministicZip].
  static ({int finalSize, String finalHash}) computeDeterministicZipSummary(
    Iterable<ArchiveEntry> entries, {
    int level = 9,
    int? overrideTimestamp,
    int? overrideMode,
  }) {
    final sortedEntries = _prepareSortedZipEntries(entries);
    final options = _zipOptions(level, overrideMode, false);

    dart_crypto.Digest? outputDigest;
    final sink = dart_crypto.sha256.startChunkedConversion(
      ChunkedConversionSink<dart_crypto.Digest>.withCallback((accumulated) {
        if (accumulated.isNotEmpty) {
          outputDigest = accumulated.first;
        }
      }),
    );
    final totalSize = _emitDeterministicZip(
      sortedEntries.map((e) => _encodeZipEntryPayload(e, options)),
      sortedEntries.length,
      _unixEpochToDos(overrideTimestamp),
      sink.add,
    );
    sink.close();
    return (
      finalSize: totalSize,
      finalHash: 'sha256:${outputDigest.toString()}',
    );
  }

  /// Deterministically packs and compresses a collection of [ArchiveEntry]s into a `.jar` or `.zip` byte array
  /// using C-accelerated `libdeflate` (falling back to pure Dart / zlib).
  ///
  /// Guarantees:
  /// - Lexicographically sorted entry order (by normalized path).
  /// - DOS Epoch timestamp (`1980-01-01 00:00:00 UTC`).
  /// - POSIX `0644` (or specified mode).
  /// - Deflate level 9 (best compression).
  /// - Timezone-independent bit-exact reproducibility.
  ///
  /// Throws a [FormatException] if the archive exceeds ZIP32 limits (more
  /// than 65,535 entries, names longer than 65,535 bytes, or sizes and
  /// offsets above `0xFFFFFFFF`).
  static Uint8List createDeterministicZip(
    Iterable<ArchiveEntry> entries, {
    int level = 9,
    int? overrideTimestamp,
    int? overrideMode,
    bool allowUnsafeEntryNames = false,
  }) {
    final sortedEntries = _prepareSortedZipEntries(entries);
    final options = _zipOptions(level, overrideMode, allowUnsafeEntryNames);
    final out = BytesBuilder(copy: false);
    _emitDeterministicZip(
      sortedEntries.map((e) => _encodeZipEntryPayload(e, options)),
      sortedEntries.length,
      _unixEpochToDos(overrideTimestamp),
      out.add,
    );
    return out.takeBytes();
  }

  /// Deterministically packs and compresses a collection of [ArchiveEntry]s directly into an
  /// [OffHeapBuffer] without allocating the output `.jar`/`.zip` on the Dart GC heap.
  ///
  /// Every input entry is freed before this returns. Each entry is freed as
  /// soon as its payload is copied unless a later entry shares its native
  /// buffer.
  static OffHeapBuffer createDeterministicZipToOffHeap(
    Iterable<ArchiveEntry> entries, {
    int level = 9,
    int? overrideTimestamp,
    int? overrideMode,
    bool allowUnsafeEntryNames = false,
  }) {
    final inputs = entries.toList();
    final releaser = _EntryReleaser();
    OffHeapBuffer? outBuf;
    try {
      final options = _zipOptions(level, overrideMode, allowUnsafeEntryNames);
      final prepared = <_PreparedZipEntry>[
        for (final entry in _prepareSortedZipEntries(inputs))
          _encodeZipEntryPayload(entry, options),
      ];
      final buf = outBuf = OffHeapBuffer(
        _deterministicZipSize(prepared),
        zeroMemory: false,
      );
      _writePreparedZipToOffHeap(
        prepared,
        buf,
        _unixEpochToDos(overrideTimestamp),
        releaser,
      );
      outBuf = null;
      return buf;
    } finally {
      releaser.releaseAll(inputs);
      outBuf?.free();
    }
  }

  /// Deterministically packs and compresses a collection of [ArchiveEntry]s in parallel
  /// across worker isolates using `libdeflate`.
  static Future<Uint8List> createDeterministicZipParallel(
    Iterable<ArchiveEntry> entries, {
    int level = 9,
    int? overrideTimestamp,
    int? overrideMode,
    int? cores,
  }) async {
    final entryList = entries.toList();
    for (final entry in entryList) {
      _resolveArchiveEntryName(entry.name, false);
    }
    final numCores = cores ?? io.Platform.numberOfProcessors.clamp(1, 8);
    var toZip = entryList;
    if (numCores > 1 && entryList.length > 1) {
      // Pre-compress entries in parallel across worker isolates
      final batchSize = (entryList.length / numCores).ceil();
      final batches = await Future.wait(<Future<List<ArchiveEntry>>>[
        for (int i = 0; i < entryList.length; i += batchSize)
          _precompressBatchInIsolate(
            entryList.sublist(
              i,
              i + batchSize < entryList.length
                  ? i + batchSize
                  : entryList.length,
            ),
            level,
          ),
      ]);
      toZip = batches.expand((b) => b).toList();
    }
    return createDeterministicZip(
      toZip,
      level: level,
      overrideTimestamp: overrideTimestamp,
      overrideMode: overrideMode,
    );
  }

  /// Pre-compresses [batch] on a worker isolate.
  static Future<List<ArchiveEntry>> _precompressBatchInIsolate(
    List<ArchiveEntry> batch,
    int level,
  ) => Isolate.run(() => [for (final e in batch) _precompressEntry(e, level)]);

  /// Returns [entry] with its CRC32 and best-of STORE/DEFLATE payload computed.
  static ArchiveEntry _precompressEntry(ArchiveEntry entry, int level) {
    final raw = entry.data;
    final deflated = raw.isEmpty ? raw : _deflateRaw(raw, level, null);
    final method = deflated.length < raw.length
        ? _kMethodDeflate
        : _kMethodStore;
    return ArchiveEntry.precompressed(
      name: entry.name,
      data: raw,
      precompressedData: method == _kMethodDeflate ? deflated : raw,
      precomputedCrc32: computeCrc32(raw),
      compressionMethod: method,
      mode: entry.mode,
      lastModTime: entry.lastModTime,
    );
  }

  /// Bundles writer options with a shared fallback `io.ZLibEncoder`.
  static _ZipWriteOptions _zipOptions(
    int level,
    int? overrideMode,
    bool allowUnsafeEntryNames,
  ) => (
    level: level,
    overrideMode: overrideMode,
    allowUnsafeEntryNames: allowUnsafeEntryNames,
    zlibEncoder: io.ZLibEncoder(raw: true, level: level.clamp(1, 9)),
  );

  /// Sorts [entries] by name and enforces the ZIP32 entry-count limit.
  static List<ArchiveEntry> _prepareSortedZipEntries(
    Iterable<ArchiveEntry> entries,
  ) {
    final sorted = entries.toList()..sort((a, b) => a.name.compareTo(b.name));
    if (sorted.length > _kZip16Max) {
      throw FormatException(
        'ZIP32 archives hold at most 65535 entries, got ${sorted.length}',
      );
    }
    return sorted;
  }

  /// Returns the sanitized name of an entry, or the slash-normalized raw
  /// [name] when [allowUnsafe] permits an unsafe name.
  static String _resolveArchiveEntryName(String name, bool allowUnsafe) {
    final sanitized = sanitizeArchiveEntryName(name);
    if (sanitized != null) return sanitized;
    if (!allowUnsafe) {
      throw ArgumentError.value(
        name,
        'entry.name',
        'Unsafe archive entry name',
      );
    }
    return name.replaceAll('\\', '/');
  }

  /// Encodes the name, CRC32, and best-of STORE/DEFLATE payload of [entry].
  static _PreparedZipEntry _encodeZipEntryPayload(
    ArchiveEntry entry,
    _ZipWriteOptions options,
  ) {
    final name = _resolveArchiveEntryName(
      entry.name,
      options.allowUnsafeEntryNames,
    );
    final nameBytes = utf8.encode(name);
    final uncompressedSize =
        entry.precomputedUncompressedSize ?? entry.data.length;
    final payload = _compressEntryPayload(entry, uncompressedSize, options);
    if (nameBytes.length > _kZip16Max) {
      throw FormatException('ZIP entry name "$name" exceeds 65535 bytes');
    }
    _checkZip32('compressedSize', payload.data.length);
    _checkZip32('uncompressedSize', uncompressedSize);
    return (
      entry: entry,
      nameBytes: nameBytes,
      compressedData: payload.data,
      uncompressedSize: uncompressedSize,
      compressionMethod: payload.method,
      crc: payload.crc,
      mode: (options.overrideMode ?? entry.mode) & 0xFFFF,
    );
  }

  /// Returns the pre-compressed payload of [entry], or compresses its data.
  static ({Uint8List data, int method, int crc}) _compressEntryPayload(
    ArchiveEntry entry,
    int uncompressedSize,
    _ZipWriteOptions options,
  ) {
    final precomp = entry.effectivePrecompressedData;
    final precomputedCrc = entry.precomputedCrc32;
    if (precomp != null && precomputedCrc != null) {
      final inferred =
          uncompressedSize != 0 && precomp.length < uncompressedSize
          ? _kMethodDeflate
          : _kMethodStore;
      return (
        data: precomp,
        method: entry.compressionMethod ?? inferred,
        crc: precomputedCrc,
      );
    }
    final raw = entry.data;
    final crc = computeCrc32(raw);
    if (uncompressedSize == 0) {
      return (data: Uint8List(0), method: _kMethodStore, crc: crc);
    }
    final deflated = _deflateRaw(raw, options.level, options.zlibEncoder);
    return deflated.length < uncompressedSize
        ? (data: deflated, method: _kMethodDeflate, crc: crc)
        : (data: raw, method: _kMethodStore, crc: crc);
  }

  /// Raw-DEFLATEs [raw] with `libdeflate`, falling back to [zlibEncoder] (or a
  /// new `io.ZLibEncoder`).
  static Uint8List _deflateRaw(
    Uint8List raw,
    int level,
    io.ZLibEncoder? zlibEncoder,
  ) {
    if (LibdeflateFfi.isAvailable) {
      try {
        return LibdeflateFfi.deflateCompress(raw, level: level);
      } catch (_) {}
    }
    final encoder =
        zlibEncoder ?? io.ZLibEncoder(raw: true, level: level.clamp(1, 9));
    return Uint8List.fromList(encoder.convert(raw));
  }

  /// Throws a [FormatException] if [value] does not fit a ZIP32 field.
  static void _checkZip32(String field, int value) {
    if (value > _kZip32Max) {
      throw FormatException(
        'ZIP32 $field $value exceeds 0xFFFFFFFF; ZIP64 is not supported',
      );
    }
  }

  /// Serializes the 30-byte local file header of [e].
  static Uint8List _writeLocalFileHeader(_PreparedZipEntry e, _DosStamp dos) {
    final header = ByteData(30)
      ..setUint32(0, _kSigLocal, Endian.little)
      ..setUint16(4, 20, Endian.little) // Version needed (2.0)
      ..setUint16(6, 0x0800, Endian.little) // Flags (UTF-8)
      ..setUint16(8, e.compressionMethod, Endian.little)
      ..setUint16(10, dos.dosTime, Endian.little)
      ..setUint16(12, dos.dosDate, Endian.little)
      ..setUint32(14, e.crc, Endian.little)
      ..setUint32(18, e.compressedData.length, Endian.little)
      ..setUint32(22, e.uncompressedSize, Endian.little)
      ..setUint16(26, e.nameBytes.length, Endian.little)
      ..setUint16(28, 0, Endian.little); // Extra field length
    return header.buffer.asUint8List();
  }

  /// Serializes the 46-byte Central Directory header of [e], whose local
  /// header starts at [localHeaderOffset].
  static Uint8List _writeCentralDirHeader(
    _PreparedZipEntry e,
    _DosStamp dos,
    int localHeaderOffset,
  ) {
    _checkZip32('localHeaderOffset', localHeaderOffset);
    final header = ByteData(46)
      ..setUint32(0, _kSigCentral, Endian.little)
      ..setUint16(4, 0x0314, Endian.little) // Version made by (UNIX 2.0)
      ..setUint16(6, 20, Endian.little) // Version needed (2.0)
      ..setUint16(8, 0x0800, Endian.little) // Flags (UTF-8)
      ..setUint16(10, e.compressionMethod, Endian.little)
      ..setUint16(12, dos.dosTime, Endian.little)
      ..setUint16(14, dos.dosDate, Endian.little)
      ..setUint32(16, e.crc, Endian.little)
      ..setUint32(20, e.compressedData.length, Endian.little)
      ..setUint32(24, e.uncompressedSize, Endian.little)
      ..setUint16(28, e.nameBytes.length, Endian.little)
      ..setUint16(30, 0, Endian.little) // Extra field length
      ..setUint16(32, 0, Endian.little) // Comment length
      ..setUint16(34, 0, Endian.little) // Disk number start
      ..setUint16(36, 0, Endian.little) // Internal attributes
      ..setUint32(38, (e.mode << 16) | 0x8000, Endian.little) // UNIX mode
      ..setUint32(42, localHeaderOffset, Endian.little);
    return header.buffer.asUint8List();
  }

  /// Serializes the 22-byte End of Central Directory record.
  static Uint8List _writeEocdRecord(
    int entryCount,
    int centralDirSize,
    int centralDirOffset,
  ) {
    _checkZip32('centralDirSize', centralDirSize);
    _checkZip32('centralDirOffset', centralDirOffset);
    final record = ByteData(22)
      ..setUint32(0, _kSigEocd, Endian.little)
      ..setUint16(4, 0, Endian.little) // Disk number
      ..setUint16(6, 0, Endian.little) // Start disk
      ..setUint16(8, entryCount, Endian.little) // Records on this disk
      ..setUint16(10, entryCount, Endian.little) // Total records
      ..setUint32(12, centralDirSize, Endian.little)
      ..setUint32(16, centralDirOffset, Endian.little)
      ..setUint16(20, 0, Endian.little); // Comment length
    return record.buffer.asUint8List();
  }

  /// Streams the deterministic ZIP for [prepared] (of [entryCount] entries)
  /// to [emit] in file order and returns the total archive size.
  ///
  /// [onEntryEmitted] runs after each entry's payload has been emitted.
  static int _emitDeterministicZip(
    Iterable<_PreparedZipEntry> prepared,
    int entryCount,
    _DosStamp dos,
    void Function(Uint8List chunk) emit, {
    void Function(_PreparedZipEntry entry)? onEntryEmitted,
  }) {
    final centralDir = BytesBuilder(copy: false);
    int offset = 0;
    for (final e in prepared) {
      emit(_writeLocalFileHeader(e, dos));
      emit(e.nameBytes);
      emit(e.compressedData);
      centralDir
        ..add(_writeCentralDirHeader(e, dos, offset))
        ..add(e.nameBytes);
      offset += 30 + e.nameBytes.length + e.compressedData.length;
      onEntryEmitted?.call(e);
    }
    final centralDirBytes = centralDir.takeBytes();
    emit(centralDirBytes);
    emit(_writeEocdRecord(entryCount, centralDirBytes.length, offset));
    return offset + centralDirBytes.length + 22;
  }

  /// The total size of the deterministic ZIP holding [prepared].
  static int _deterministicZipSize(List<_PreparedZipEntry> prepared) {
    int total = 22;
    for (final e in prepared) {
      total += 30 + 46 + 2 * e.nameBytes.length + e.compressedData.length;
    }
    return total;
  }

  /// Writes the deterministic ZIP for [prepared] into [outBuf], releasing
  /// each entry's native buffers once no later entry needs them.
  static void _writePreparedZipToOffHeap(
    List<_PreparedZipEntry> prepared,
    OffHeapBuffer outBuf,
    _DosStamp dos,
    _EntryReleaser releaser,
  ) {
    final outView = outBuf.asTypedList();
    releaser.indexLastUses(prepared.map((e) => e.entry));
    int cursor = 0;
    int index = 0;
    _emitDeterministicZip(prepared, prepared.length, dos, (chunk) {
      outView.setRange(cursor, cursor + chunk.length, chunk);
      cursor += chunk.length;
    }, onEntryEmitted: (e) => releaser.releaseIfLastUse(e.entry, index++));
  }

  // ===========================================================================
  // Deterministic Tar Utilities (No package:archive required)
  // ===========================================================================

  /// Packs [entries] into a standard UStar POSIX TAR archive.
  static Uint8List createTar(
    Iterable<ArchiveEntry> entries, {
    bool allowUnsafeEntryNames = false,
  }) {
    final bb = BytesBuilder(copy: false);

    for (final entry in entries) {
      final name = _resolveArchiveEntryName(entry.name, allowUnsafeEntryNames);
      final data = entry.data;
      bb.add(
        _buildTarHeader(
          name,
          entry.mode & 0x1FF,
          data.length,
          entry.lastModTime,
        ),
      );
      bb.add(data);

      // Pad to 512-byte boundary
      final pad = (512 - (data.length % 512)) % 512;
      if (pad > 0) {
        bb.add(Uint8List(pad));
      }
    }

    // End of archive: two 512-byte zero blocks
    bb.add(Uint8List(1024));
    return bb.takeBytes();
  }

  /// Builds the 512-byte UStar header for a regular file.
  static Uint8List _buildTarHeader(String name, int mode, int size, int mtime) {
    final header = Uint8List(512);

    // Name (bytes 0..99), using the prefix (bytes 345..499) if needed
    final nameBytes = utf8.encode(name);
    if (nameBytes.length > 100) {
      final prefixEnd = nameBytes.length - 100;
      header.setRange(0, 100, nameBytes.sublist(prefixEnd));
      header.setRange(345, 345 + prefixEnd, nameBytes.sublist(0, prefixEnd));
    } else {
      header.setRange(0, nameBytes.length, nameBytes);
    }

    // Mode (bytes 100..107): 8 octal chars
    header.setRange(
      100,
      108,
      ascii.encode('${mode.toRadixString(8).padLeft(6, '0')}\x00 '),
    );

    // UID & GID (bytes 108..123): 8 octal chars
    header.setRange(108, 116, ascii.encode('0000000\x00'));
    header.setRange(116, 124, ascii.encode('0000000\x00'));

    // Size (bytes 124..135) and Mtime (bytes 136..147): 12 octal chars
    header.setRange(124, 136, ascii.encode(_tarOctal11(size)));
    header.setRange(136, 148, ascii.encode(_tarOctal11(mtime)));

    // Typeflag (byte 156): '0' (regular file)
    header[156] = 0x30;

    // Magic (bytes 257..262): "ustar\0", Version (bytes 263..264): "00"
    header.setRange(257, 263, ascii.encode('ustar\x00'));
    header.setRange(263, 265, ascii.encode('00'));

    // Checksum: sum of all 512 bytes with the chksum field (148..155) as spaces
    header.fillRange(148, 156, 0x20);
    final chksum = header.fold<int>(0, (sum, b) => sum + b);
    header.setRange(
      148,
      156,
      ascii.encode('${chksum.toRadixString(8).padLeft(6, '0')}\x00 '),
    );
    return header;
  }

  /// Formats [value] as an 11-digit NUL-terminated octal TAR field.
  static String _tarOctal11(int value) =>
      '${value.toRadixString(8).padLeft(11, '0')}\x00';

  /// Unrolls a standard UStar POSIX TAR archive from in-memory [tarBytes].
  static List<ArchiveEntry> unrollTar(Uint8List tarBytes) {
    final List<ArchiveEntry> entries = [];
    final len = tarBytes.length;
    int offset = 0;

    while (offset + 512 <= len) {
      final header = Uint8List.sublistView(tarBytes, offset, offset + 512);
      if (header.every((b) => b == 0)) break; // End of archive

      final size = _parseTarOctal(header, 124, 136, 0);
      final dataStart = offset + 512;
      if (size < 0 || dataStart + size > len) break;

      // Skip file payload and padding
      offset = dataStart + size + (512 - (size % 512)) % 512;

      final entry = _tarEntryFromHeader(
        header,
        Uint8List.sublistView(tarBytes, dataStart, dataStart + size),
      );
      if (entry != null) entries.add(entry);
    }

    return entries;
  }

  /// Builds the [ArchiveEntry] for a regular-file TAR [header], or returns
  /// `null` for other entry types and unsafe names.
  static ArchiveEntry? _tarEntryFromHeader(
    Uint8List header,
    Uint8List payload,
  ) {
    // Typeflag (byte 156): '0' or '\0' is a regular file
    final typeFlag = header[156];
    if (typeFlag != 0x30 && typeFlag != 0) return null;
    final normalizedName = sanitizeArchiveEntryName(_readTarName(header));
    if (normalizedName == null) return null;
    return ArchiveEntry(
      name: normalizedName,
      data: Uint8List.fromList(payload),
      mode: _parseTarOctal(header, 100, 108, ArchiveEntry.kDefaultPosixMode),
      lastModTime: _parseTarOctal(
        header,
        136,
        148,
        ArchiveEntry.kDosEpochTimestamp,
      ),
    );
  }

  /// Reads the entry name (bytes 0..99) joined with the UStar prefix (bytes
  /// 345..499) when present.
  static String _readTarName(Uint8List header) {
    final name = _readTarString(header, 0, 100);
    if (header[345] == 0) return name;
    return '${_readTarString(header, 345, 500)}/$name';
  }

  /// Decodes the NUL-terminated UTF-8 string in `header[start, max)`.
  static String _readTarString(Uint8List header, int start, int max) {
    int end = start;
    while (end < max && header[end] != 0) {
      end++;
    }
    return utf8.decode(header.sublist(start, end), allowMalformed: true);
  }

  /// Parses the octal TAR field in `header[start, end)`, or returns
  /// [fallback] when it is not a number.
  static int _parseTarOctal(
    Uint8List header,
    int start,
    int end,
    int fallback,
  ) {
    final text = ascii
        .decode(header.sublist(start, end))
        .trim()
        .replaceAll('\x00', '');
    return int.tryParse(text, radix: 8) ?? fallback;
  }

  /// Exponential backoff intervals (in milliseconds) for transient Windows file lock retries
  /// (e.g., Windows Defender `MsMpEng.exe` filter-driver scans).
  static const List<int> kWindowsRenameBackoffMs = <int>[5, 15, 45, 100, 250];

  /// Atomically replaces [destFile] with [tmpFile], supporting bounded exponential
  /// backoff retries (`[5, 15, 45, 100, 250]` ms) for transient `FileSystemException`s
  /// and Windows tombstone renaming (`.<name>.old_<pid>_<ts>`) when active binaries
  /// or DLLs are locked with `FILE_SHARE_DELETE`.
  ///
  /// The Windows retry and tombstone behavior applies when [isWindowsOverride]
  /// is `true`, or when it is `null` and the host is Windows.
  static void atomicRenameWithTombstone(
    io.File tmpFile,
    io.File destFile, {
    bool? isWindowsOverride,
    void Function(io.File file, String newPath)? renameFn,
    void Function(Duration duration)? sleepFn,
    void Function(io.File file)? deleteFn,
    List<int> backoffMs = kWindowsRenameBackoffMs,
  }) {
    final ops = _RenameOps(
      isWindows: isWindowsOverride ?? io.Platform.isWindows,
      rename: renameFn ?? (io.File f, String target) => f.renameSync(target),
      sleep: sleepFn ?? io.sleep,
      delete: deleteFn ?? (io.File f) => f.deleteSync(),
      backoffMs: backoffMs,
    );
    try {
      ops.renameWithBackoff(tmpFile, destFile.path);
    } on io.FileSystemException {
      final replaced =
          ops.isWindows &&
          destFile.existsSync() &&
          ops.replaceViaTombstone(tmpFile, destFile);
      if (!replaced) rethrow;
    }
  }
}

/// Atomically replaces [destFile] with [tmpFile], supporting bounded exponential
/// backoff retries and Windows tombstone renaming (`.<name>.old_<pid>_<ts>`)
/// when active binaries or DLLs are locked with `FILE_SHARE_DELETE`.
void atomicRenameWithTombstone(
  io.File tmpFile,
  io.File destFile, {
  bool? isWindowsOverride,
  void Function(io.File file, String newPath)? renameFn,
  void Function(Duration duration)? sleepFn,
  void Function(io.File file)? deleteFn,
  List<int> backoffMs = ArchiveUtil.kWindowsRenameBackoffMs,
}) {
  ArchiveUtil.atomicRenameWithTombstone(
    tmpFile,
    destFile,
    isWindowsOverride: isWindowsOverride,
    renameFn: renameFn,
    sleepFn: sleepFn,
    deleteFn: deleteFn,
    backoffMs: backoffMs,
  );
}
