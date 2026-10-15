import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as dart_crypto;

import '../../common/schema.dart';
import '../../xxh3_128.dart';

/// SHA-256 and XXH3-128 hashing helpers.
///
/// Despite the name, these helpers do not call native code: SHA-256 uses
/// `package:crypto` and XXH3-128 uses the pure-Dart `xxh3_128.dart`.
class CryptoFfi {
  static bool get isAvailable => true;

  /// Always `false`: hashing runs in pure Dart without native or hardware
  /// instruction acceleration.
  static bool get isHardwareAccelerated => false;

  /// Computes the XXH3-128 digest of [input] using the pure-Dart
  /// implementation in `xxh3_128.dart`.
  static XXH128Digest computeXxh3_128(Uint8List input) {
    return xxh3_128(input);
  }

  /// Computes raw SHA-256 byte digest (32 bytes).
  static Uint8List computeSha256Raw(Uint8List input) {
    final digest = dart_crypto.sha256.convert(input);
    return Uint8List.fromList(digest.bytes);
  }

  /// Computes SHA-256 string (e.g. 'sha256:<hex>').
  static String computeSha256(Uint8List input) {
    return 'sha256:${dart_crypto.sha256.convert(input).toString()}';
  }

  /// Computes SHA-256 for a file directly via stream.
  static Future<String> computeSha256File(File file) async {
    final digest = await dart_crypto.sha256.bind(file.openRead()).first;
    return 'sha256:$digest';
  }

  /// Synchronously computes SHA-256 for a file.
  static String computeSha256FileSync(File file) {
    return computeSha256(file.readAsBytesSync());
  }

  /// Batch computes XXH3-128 digests across multiple byte slices.
  static List<XXH128Digest> computeBatchXxh3_128(List<Uint8List> inputs) {
    return inputs.map(computeXxh3_128).toList();
  }

  /// Batch computes SHA-256 digests across multiple byte slices.
  static List<String> computeBatchSha256(List<Uint8List> inputs) {
    return inputs.map(computeSha256).toList();
  }

  /// Verifies if [input] matches [expectedSha256] (with or without a
  /// 'sha256:' prefix). The prefix and hex digits are compared
  /// case-insensitively.
  static bool verifySha256(Uint8List input, String expectedSha256) {
    final expected = cleanHashPrefix(expectedSha256).toLowerCase();
    return dart_crypto.sha256.convert(input).toString() == expected;
  }

  /// Verifies if [input] matches [expectedHex] XXH3-128 hash (with or without
  /// an 'xxh128:'/'xxh3:' prefix), compared case-insensitively.
  static bool verifyXxh3_128(Uint8List input, String expectedHex) {
    final expected = cleanHashPrefix(expectedHex).toLowerCase();
    return computeXxh3_128(input).toHex() == expected;
  }
}
