import 'dart:convert';
import 'dart:typed_data';

import 'package:flat_buffers/flat_buffers.dart' as fb;

import 'schema.dart';

/// Shared bounds-checked FlatBuffer table and vector reader utilities.
abstract final class FlatBufferTableReader {
  /// Validates [bytes] length and 4-byte file identifier [expectedMagic] at
  /// offset 4..8, returning a bounded [fb.BufferContext].
  static fb.BufferContext createBoundedContext(
    Uint8List bytes,
    String expectedMagic,
  ) {
    if (bytes.length < 8) {
      throw FormatException(
        'Invalid FlatBuffer ($expectedMagic): length (${bytes.length}) < 8 bytes',
      );
    }
    final magic = ascii.decode(
      Uint8List.sublistView(bytes, 4, 8),
      allowInvalid: true,
    );
    if (magic != expectedMagic) {
      throw FormatException(
        'Invalid FlatBuffer magic: expected "$expectedMagic", got "$magic"',
      );
    }
    final bc = fb.BufferContext(ByteData.sublistView(bytes));
    final rootOffset = bc.derefObject(0);
    if (rootOffset < 0 || rootOffset + 4 > bc.buffer.lengthInBytes) {
      throw FormatException(
        'FlatBuffer ($expectedMagic) root table offset out of bounds: $rootOffset',
      );
    }
    return bc;
  }

  /// Resolves the physical byte offset of [field] within the table at
  /// [tableOffset], returning `0` if the field is absent or out of bounds.
  @pragma('vm:prefer-inline')
  static int fieldAddress(fb.BufferContext bc, int tableOffset, int field) {
    final bufLen = bc.buffer.lengthInBytes;
    if (tableOffset < 0 || tableOffset + 4 > bufLen) return 0;
    final vTableOffset =
        tableOffset - bc.buffer.getInt32(tableOffset, Endian.little);
    final fieldOffsetInVTable = 4 + field * 2;
    if (vTableOffset < 0 || vTableOffset + fieldOffsetInVTable + 2 > bufLen) {
      return 0;
    }
    final vTableSize = bc.buffer.getUint16(vTableOffset, Endian.little);
    if (fieldOffsetInVTable >= vTableSize) return 0;
    final fieldOffset = bc.buffer.getUint16(
      vTableOffset + fieldOffsetInVTable,
      Endian.little,
    );
    if (fieldOffset == 0) return 0;
    final addr = tableOffset + fieldOffset;
    return (addr >= 0 && addr <= bufLen) ? addr : 0;
  }

  /// Dereferences an object/vector offset at [field], validating that the
  /// target lies within `[0, bc.buffer.lengthInBytes - 4]`.
  static int? getTableOffset(fb.BufferContext bc, int tableOffset, int field) {
    final addr = fieldAddress(bc, tableOffset, field);
    if (addr == 0 || addr + 4 > bc.buffer.lengthInBytes) return null;
    final deref = bc.derefObject(addr);
    if (deref < 0 || deref > bc.buffer.lengthInBytes - 4) {
      throw FormatException('FlatBuffer object offset out of bounds: $deref');
    }
    return deref;
  }

  /// Reads a length-prefixed byte slice at [vecOffset] bounded to [bc.buffer].
  static Uint8List readBoundedSlice(fb.BufferContext bc, int vecOffset) {
    final bufLen = bc.buffer.lengthInBytes;
    if (vecOffset < 0 || vecOffset + 4 > bufLen) {
      throw FormatException(
        'FlatBuffer vector offset out of bounds: $vecOffset',
      );
    }
    final len = bc.buffer.getUint32(vecOffset, Endian.little);
    final end = vecOffset + 4 + len;
    if (len < 0 || end > bufLen) {
      throw FormatException(
        'FlatBuffer slice length ($len) at $vecOffset exceeds buffer ($bufLen)',
      );
    }
    return Uint8List.sublistView(bc.buffer, vecOffset + 4, end);
  }

  static String? readStringNullable(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final strOffset = getTableOffset(bc, tableOffset, field);
    if (strOffset == null) return null;
    return utf8.decode(readBoundedSlice(bc, strOffset));
  }

  static String readString(
    fb.BufferContext bc,
    int tableOffset,
    int field, [
    String defaultValue = '',
  ]) {
    return readStringNullable(bc, tableOffset, field) ?? defaultValue;
  }

  static int? readUint64Nullable(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final addr = fieldAddress(bc, tableOffset, field);
    if (addr == 0 || addr + 8 > bc.buffer.lengthInBytes) return null;
    return bc.buffer.getUint64(addr, Endian.little);
  }

  static int readUint64(
    fb.BufferContext bc,
    int tableOffset,
    int field, [
    int defaultValue = 0,
  ]) {
    return readUint64Nullable(bc, tableOffset, field) ?? defaultValue;
  }

  static int? readInt64Nullable(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final addr = fieldAddress(bc, tableOffset, field);
    if (addr == 0 || addr + 8 > bc.buffer.lengthInBytes) return null;
    return bc.buffer.getInt64(addr, Endian.little);
  }

  static int readInt64(
    fb.BufferContext bc,
    int tableOffset,
    int field, [
    int defaultValue = 0,
  ]) {
    return readInt64Nullable(bc, tableOffset, field) ?? defaultValue;
  }

  static int? readUint32Nullable(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final addr = fieldAddress(bc, tableOffset, field);
    if (addr == 0 || addr + 4 > bc.buffer.lengthInBytes) return null;
    return bc.buffer.getUint32(addr, Endian.little);
  }

  static int readUint32(
    fb.BufferContext bc,
    int tableOffset,
    int field, [
    int defaultValue = 0,
  ]) {
    return readUint32Nullable(bc, tableOffset, field) ?? defaultValue;
  }

  static int? readInt32Nullable(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final addr = fieldAddress(bc, tableOffset, field);
    if (addr == 0 || addr + 4 > bc.buffer.lengthInBytes) return null;
    return bc.buffer.getInt32(addr, Endian.little);
  }

  static int readInt32(
    fb.BufferContext bc,
    int tableOffset,
    int field, [
    int defaultValue = 0,
  ]) {
    return readInt32Nullable(bc, tableOffset, field) ?? defaultValue;
  }

  static int? readUint16Nullable(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final addr = fieldAddress(bc, tableOffset, field);
    if (addr == 0 || addr + 2 > bc.buffer.lengthInBytes) return null;
    final val = bc.buffer.getUint16(addr, Endian.little);
    return val == 0xFFFF ? null : val;
  }

  static int readUint16(
    fb.BufferContext bc,
    int tableOffset,
    int field, [
    int defaultValue = 0,
  ]) {
    return readUint16Nullable(bc, tableOffset, field) ?? defaultValue;
  }

  static int? readUint8Nullable(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final addr = fieldAddress(bc, tableOffset, field);
    if (addr == 0 || addr + 1 > bc.buffer.lengthInBytes) return null;
    return bc.buffer.getUint8(addr);
  }

  static int readUint8(
    fb.BufferContext bc,
    int tableOffset,
    int field, [
    int defaultValue = 0,
  ]) {
    return readUint8Nullable(bc, tableOffset, field) ?? defaultValue;
  }

  static bool readBool(
    fb.BufferContext bc,
    int tableOffset,
    int field, [
    bool defaultValue = false,
  ]) {
    final addr = fieldAddress(bc, tableOffset, field);
    if (addr == 0 || addr + 1 > bc.buffer.lengthInBytes) return defaultValue;
    return bc.buffer.getUint8(addr) != 0;
  }

  static Uint8List? readUint8Vector(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final vecOffset = getTableOffset(bc, tableOffset, field);
    if (vecOffset == null) return null;
    return readBoundedSlice(bc, vecOffset);
  }

  /// Reads a binary hash vector at [field] and converts non-empty bytes via
  /// [blobToHashString], returning `''` when absent or empty.
  static String readHashField(fb.BufferContext bc, int tableOffset, int field) {
    final bytes = readUint8Vector(bc, tableOffset, field);
    if (bytes == null || bytes.isEmpty) return '';
    return blobToHashString(bytes);
  }

  /// Reads a binary hash vector at [field] and converts non-empty bytes via
  /// [blobToHashString], returning `null` when absent or empty.
  static String? readHashFieldNullable(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final bytes = readUint8Vector(bc, tableOffset, field);
    if (bytes == null || bytes.isEmpty) return null;
    return blobToHashString(bytes);
  }

  static List<int> readUint32Vector(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final vecOffset = getTableOffset(bc, tableOffset, field);
    if (vecOffset == null) return const [];
    final bufLen = bc.buffer.lengthInBytes;
    if (vecOffset < 0 || vecOffset + 4 > bufLen) {
      throw FormatException(
        'FlatBuffer uint32 vector offset out of bounds: $vecOffset',
      );
    }
    final len = bc.buffer.getUint32(vecOffset, Endian.little);
    final dataStart = vecOffset + 4;
    if (len < 0 || len > (bufLen - dataStart) ~/ 4) {
      throw FormatException(
        'FlatBuffer uint32 vector length ($len) exceeds buffer ($bufLen)',
      );
    }
    final byteOffset = bc.buffer.offsetInBytes + dataStart;
    if ((byteOffset & 3) == 0 && Endian.host == Endian.little) {
      return bc.buffer.buffer.asUint32List(byteOffset, len);
    }
    final out = Uint32List(len);
    for (int i = 0; i < len; i++) {
      out[i] = bc.buffer.getUint32(dataStart + i * 4, Endian.little);
    }
    return out;
  }

  static List<int> readInt64Vector(
    fb.BufferContext bc,
    int tableOffset,
    int field,
  ) {
    final vecOffset = getTableOffset(bc, tableOffset, field);
    if (vecOffset == null) return const [];
    final bufLen = bc.buffer.lengthInBytes;
    if (vecOffset < 0 || vecOffset + 4 > bufLen) {
      throw FormatException(
        'FlatBuffer int64 vector offset out of bounds: $vecOffset',
      );
    }
    final len = bc.buffer.getUint32(vecOffset, Endian.little);
    final dataStart = vecOffset + 4;
    if (len < 0 || len > (bufLen - dataStart) ~/ 8) {
      throw FormatException(
        'FlatBuffer int64 vector length ($len) exceeds buffer ($bufLen)',
      );
    }
    final byteOffset = bc.buffer.offsetInBytes + dataStart;
    if ((byteOffset & 7) == 0 && Endian.host == Endian.little) {
      return bc.buffer.buffer.asInt64List(byteOffset, len);
    }
    final out = Int64List(len);
    for (int i = 0; i < len; i++) {
      out[i] = bc.buffer.getInt64(dataStart + i * 8, Endian.little);
    }
    return out;
  }

  static List<T> readTableVector<T>(
    fb.BufferContext bc,
    int tableOffset,
    int field,
    T Function(fb.BufferContext bc, int offset) reader,
  ) {
    final vecOffset = getTableOffset(bc, tableOffset, field);
    if (vecOffset == null) return <T>[];
    final bufLen = bc.buffer.lengthInBytes;
    if (vecOffset < 0 || vecOffset + 4 > bufLen) {
      throw FormatException(
        'FlatBuffer table vector offset out of bounds: $vecOffset',
      );
    }
    final len = bc.buffer.getUint32(vecOffset, Endian.little);
    if (len < 0 || vecOffset + 4 + len * 4 > bufLen) {
      throw FormatException(
        'FlatBuffer table vector length ($len) exceeds buffer ($bufLen)',
      );
    }
    final list = <T>[];
    for (int i = 0; i < len; i++) {
      final elemPtr = vecOffset + 4 + i * 4;
      final elemTableOffset = bc.derefObject(elemPtr);
      if (elemTableOffset < 0 || elemTableOffset > bufLen - 4) {
        throw FormatException(
          'FlatBuffer table vector element offset out of bounds: $elemTableOffset',
        );
      }
      list.add(reader(bc, elemTableOffset));
    }
    return list;
  }

  /// Validates that [value] fits in an unsigned 32-bit integer.
  static void checkUint32(int value, String fieldName) {
    if (value < 0 || value > 0xFFFFFFFF) {
      throw RangeError.range(value, 0, 0xFFFFFFFF, fieldName);
    }
  }
}
