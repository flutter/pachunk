// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';
import 'dart:typed_data';

import 'package:pachunk/src/ffi/crypto_ffi.dart';
import 'package:pachunk/xxh3_128.dart';
import 'package:test/test.dart';

void main() {
  group('CryptoFfi & SIMD Acceleration Tests', () {
    test('1. CryptoFfi hardware acceleration inspection and single digest', () {
      expect(CryptoFfi.isAvailable, isTrue);
      expect(CryptoFfi.isHardwareAccelerated, isFalse);

      final sample = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
      final digest = CryptoFfi.computeXxh3_128(sample);
      expect(digest.toHex(), equals(xxh3_128(sample).toHex()));

      final shaHex = CryptoFfi.computeSha256(sample);
      expect(shaHex, startsWith('sha256:'));
      expect(CryptoFfi.verifySha256(sample, shaHex), isTrue);
      expect(
        CryptoFfi.verifySha256(sample, shaHex.replaceFirst('sha256:', '')),
        isTrue,
      );
      expect(CryptoFfi.verifyXxh3_128(sample, digest.toHex()), isTrue);
      expect(
        CryptoFfi.verifyXxh3_128(sample, 'xxh128:${digest.toHex()}'),
        isTrue,
      );
    });

    test('2. Batch hashing acceleration', () {
      final inputs = List.generate(
        10,
        (i) => Uint8List.fromList(List.generate(64, (j) => (i * 10 + j) % 256)),
      );

      final batchXxh = CryptoFfi.computeBatchXxh3_128(inputs);
      expect(batchXxh.length, equals(10));
      for (int i = 0; i < 10; i++) {
        expect(batchXxh[i].toHex(), equals(xxh3_128(inputs[i]).toHex()));
      }

      final batchSha = CryptoFfi.computeBatchSha256(inputs);
      expect(batchSha.length, equals(10));
      for (int i = 0; i < 10; i++) {
        expect(batchSha[i], equals(CryptoFfi.computeSha256(inputs[i])));
      }
    });

    test('3. File SHA-256 computation (sync & async)', () async {
      final tempDir = Directory.systemTemp.createTempSync('crypto_ffi_test_');
      try {
        final file = File('${tempDir.path}/test.bin');
        file.writeAsBytesSync(Uint8List.fromList([10, 20, 30, 40, 50]));

        final syncSha = CryptoFfi.computeSha256FileSync(file);
        final asyncSha = await CryptoFfi.computeSha256File(file);

        expect(syncSha, equals(asyncSha));
        expect(syncSha, startsWith('sha256:'));
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('4. verifySha256 / verifyXxh3_128 are case-insensitive', () {
      final sample = Uint8List.fromList([1, 2, 3, 4, 5]);
      final sha = CryptoFfi.computeSha256(sample);
      final shaHex = sha.substring('sha256:'.length);
      expect(CryptoFfi.verifySha256(sample, sha), isTrue);
      expect(CryptoFfi.verifySha256(sample, shaHex), isTrue);
      expect(CryptoFfi.verifySha256(sample, sha.toUpperCase()), isTrue);
      expect(CryptoFfi.verifySha256(sample, shaHex.toUpperCase()), isTrue);
      expect(CryptoFfi.verifySha256(sample, 'sha256:${'0' * 64}'), isFalse);

      final xxh = CryptoFfi.computeXxh3_128(sample).toHex();
      expect(
        CryptoFfi.verifyXxh3_128(sample, 'XXH128:${xxh.toUpperCase()}'),
        isTrue,
      );
      expect(CryptoFfi.verifyXxh3_128(sample, '0' * 32), isFalse);
    });
  });
}
