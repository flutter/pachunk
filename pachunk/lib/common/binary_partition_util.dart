// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'schema.dart';

/// Magic-number and size predicates that classify large ELF, Mach-O, and PE
/// binaries for parallel ingestion across worker isolates.
class BinaryPartitionUtil {
  /// Threshold for activating intra-binary section parallelization (50 MB).
  static const int kLargeBinaryThreshold = 50 * 1024 * 1024;

  /// Target maximum partition slice size (16 MB).
  static const int kTargetPartitionSize = 16 * 1024 * 1024;

  /// Detects if [bytes] is any large binary exceeding [thresholdBytes].
  static bool isLargeBinary(
    Uint8List bytes, [
    int thresholdBytes = kLargeBinaryThreshold,
  ]) {
    return bytes.length >= thresholdBytes;
  }

  /// Detects if [bytes] is an ELF, Mach-O, or PE binary exceeding [thresholdBytes].
  static bool isLargeElfOrMacho(
    Uint8List bytes, [
    int thresholdBytes = kLargeBinaryThreshold,
  ]) {
    if (bytes.length < thresholdBytes) return false;
    return isElf(bytes) || isMacho(bytes) || isPe(bytes);
  }

  /// Checks if [bytes] starts with ELF magic (`0x7F 'E' 'L' 'F'`).
  static bool isElf(Uint8List bytes) {
    return bytes.length >= 4 &&
        bytes[0] == 0x7F &&
        bytes[1] == 0x45 &&
        bytes[2] == 0x4C &&
        bytes[3] == 0x46;
  }

  /// Checks if [bytes] starts with Mach-O / Fat binary magic.
  static bool isMacho(Uint8List bytes) {
    if (bytes.length < 4) return false;
    final magic = ByteData.sublistView(bytes).getUint32(0, Endian.little);
    if (magic == 0xFEEDFACF || // MH_MAGIC_64 (LE)
        magic == 0xCFFAEDFE || // MH_CIGAM_64 (BE)
        magic == 0xFEEDFACE || // MH_MAGIC (32-bit LE)
        magic == 0xCEFAEDFE) {
      // MH_CIGAM (32-bit BE)
      return true;
    }
    return isUniversalMachO(bytes);
  }

  /// Checks if [bytes] starts with Windows PE / MZ magic ('MZ' + 'PE\0\0').
  static bool isPe(Uint8List bytes) {
    if (bytes.length < 64) return false;
    if (bytes[0] != 0x4D || bytes[1] != 0x5A) return false; // 'MZ'
    final bd = ByteData.sublistView(bytes);
    final peOffset = bd.getUint32(0x3C, Endian.little);
    if (peOffset + 4 > bytes.length) return false;
    return bytes[peOffset] == 0x50 &&
        bytes[peOffset + 1] == 0x45 &&
        bytes[peOffset + 2] == 0x00 &&
        bytes[peOffset + 3] == 0x00; // 'PE\0\0'
  }
}
