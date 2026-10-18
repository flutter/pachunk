import 'dart:typed_data';

// ============================================================================
// XXH3 128-bit Pure Dart Implementation
//
// Compliant with Yann Collet's XXH3-128 specification.
//
// TODO(upstream): Upstream this implementation to package:xxh3 on pub.dev
// (https://github.com/SamJakob/xxh3) so the entire Dart ecosystem can benefit
// from 128-bit hashing support.
//
// NOTE: If XXH3 hashing throughput becomes a bottleneck on extreme workloads
// (> 10 GB/s), this module can be accelerated via Dart Native Assets
// (hook/build.dart compiling xxhash.c with AVX2/NEON intrinsics).
// ============================================================================

const int kXXHPrime32_1 = 0x9E37_79B1;
const int kXXHPrime32_2 = 0x85EB_CA77;
const int kXXHPrime32_3 = 0xC2B2_AE3D;
const int kXXHPrime64_1 = 0x9E37_79B1_85EB_CA87;
const int kXXHPrime64_2 = 0xC2B2_AE3D_27D4_EB4F;
const int kXXHPrime64_3 = 0x1656_67B1_9E37_79F9;
const int kXXHPrime64_4 = 0x85EB_CA77_C2B2_AE63;
const int kXXHPrime64_5 = 0x27D4_EB2F_1656_67C5;
const int kPrimeMx2 = 0x9FB2_1C65_1E98_DF25;

const int kStripeLength = 64;
const int kSecretConsumeRate = 8;
const int kSecretSizeMin = 136;

final Uint8List kDefaultSecret = Uint8List.fromList([
  0xb8, 0xfe, 0x6c, 0x39, 0x23, 0xa4, 0x4b, 0xbe, // fmt
  0x7c, 0x01, 0x81, 0x2c, 0xf7, 0x21, 0xad, 0x1c,
  0xde, 0xd4, 0x6d, 0xe9, 0x83, 0x90, 0x97, 0xdb,
  0x72, 0x40, 0xa4, 0xa4, 0xb7, 0xb3, 0x67, 0x1f,
  0xcb, 0x79, 0xe6, 0x4e, 0xcc, 0xc0, 0xe5, 0x78,
  0x82, 0x5a, 0xd0, 0x7d, 0xcc, 0xff, 0x72, 0x21,
  0xb8, 0x08, 0x46, 0x74, 0xf7, 0x43, 0x24, 0x8e,
  0xe0, 0x35, 0x90, 0xe6, 0x81, 0x3a, 0x26, 0x4c,
  0x3c, 0x28, 0x52, 0xbb, 0x91, 0xc3, 0x00, 0xcb,
  0x88, 0xd0, 0x65, 0x8b, 0x1b, 0x53, 0x2e, 0xa3,
  0x71, 0x64, 0x48, 0x97, 0xa2, 0x0d, 0xf9, 0x4e,
  0x38, 0x19, 0xef, 0x46, 0xa9, 0xde, 0xac, 0xd8,
  0xa8, 0xfa, 0x76, 0x3f, 0xe3, 0x9c, 0x34, 0x3f,
  0xf9, 0xdc, 0xbb, 0xc7, 0xc7, 0x0b, 0x4f, 0x1d,
  0x8a, 0x51, 0xe0, 0x4b, 0xcd, 0xb4, 0x59, 0x31,
  0xc8, 0x9f, 0x7e, 0xc9, 0xd9, 0x78, 0x73, 0x64,
  0xea, 0xc5, 0xac, 0x83, 0x34, 0xd3, 0xeb, 0xc3,
  0xc5, 0x81, 0xa0, 0xff, 0xfa, 0x13, 0x63, 0xeb,
  0x17, 0x0d, 0xdd, 0x51, 0xb7, 0xf0, 0xda, 0x49,
  0xd3, 0x16, 0x55, 0x26, 0x29, 0xd4, 0x68, 0x9e,
  0x2b, 0x16, 0xbe, 0x58, 0x7d, 0x47, 0xa1, 0xfc,
  0x8f, 0xf8, 0xb8, 0xd1, 0x7a, 0xd0, 0x31, 0xce,
  0x45, 0xcb, 0x3a, 0x8f, 0x95, 0x16, 0x04, 0x28,
  0xaf, 0xd7, 0xfb, 0xca, 0xbb, 0x4b, 0x40, 0x7e,
]);

final ByteData kSecretView = ByteData.view(
  kDefaultSecret.buffer,
  kDefaultSecret.offsetInBytes,
  kDefaultSecret.lengthInBytes,
);

/// 128-bit hash output digest (low 64-bit word, high 64-bit word)
class XXH128Digest implements Comparable<XXH128Digest> {
  final int low;
  final int high;

  const XXH128Digest(this.low, this.high);

  /// 32-character hexadecimal representation
  String toHex() {
    final hHi = (high >>> 32) & 0xFFFFFFFF;
    final hLo = high & 0xFFFFFFFF;
    final lHi = (low >>> 32) & 0xFFFFFFFF;
    final lLo = low & 0xFFFFFFFF;
    return '${hHi.toRadixString(16).padLeft(8, '0')}'
        '${hLo.toRadixString(16).padLeft(8, '0')}'
        '${lHi.toRadixString(16).padLeft(8, '0')}'
        '${lLo.toRadixString(16).padLeft(8, '0')}';
  }

  /// 16-byte raw byte buffer for binary BLOB storage
  Uint8List toBytes() {
    final b = Uint8List(16);
    final bd = ByteData.view(b.buffer);
    bd.setUint64(0, high, Endian.big);
    bd.setUint64(8, low, Endian.big);
    return b;
  }

  /// Deserializes from a 16-byte buffer
  factory XXH128Digest.fromBytes(Uint8List bytes) {
    if (bytes.length != 16) {
      throw ArgumentError.value(
        bytes.length,
        'bytes.length',
        'Must be exactly 16 bytes',
      );
    }
    final bd = ByteData.view(bytes.buffer, bytes.offsetInBytes, 16);
    return XXH128Digest(
      bd.getUint64(8, Endian.big),
      bd.getUint64(0, Endian.big),
    );
  }

  /// Deserializes from a 32-char hex string (optionally prefixed with 'xxh128:' or 'xxh3:')
  factory XXH128Digest.fromHex(String hex) {
    var raw = hex.trim();
    final lower = raw.toLowerCase();
    if (lower.startsWith('xxh128:')) {
      raw = raw.substring(7);
    } else if (lower.startsWith('xxh3:')) {
      raw = raw.substring(5);
    }
    if (raw.length != 32) {
      throw ArgumentError.value(raw, 'hex', 'Hex string must be 32 characters');
    }
    final h1 = int.parse(raw.substring(0, 8), radix: 16);
    final h2 = int.parse(raw.substring(8, 16), radix: 16);
    final l1 = int.parse(raw.substring(16, 24), radix: 16);
    final l2 = int.parse(raw.substring(24, 32), radix: 16);
    final high = (h1 << 32) | h2;
    final low = (l1 << 32) | l2;
    return XXH128Digest(low, high);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is XXH128Digest && low == other.low && high == other.high;

  @override
  int get hashCode => low ^ (high * 31);

  @override
  int compareTo(XXH128Digest other) {
    if (high != other.high) return high.compareTo(other.high);
    return low.compareTo(other.low);
  }

  @override
  String toString() => 'xxh128:${toHex()}';
}

@pragma('vm:prefer-inline')
int _readLE64(ByteData bd, int byteOffset) =>
    bd.getUint64(byteOffset, Endian.little);

@pragma('vm:prefer-inline')
int _readLE32(ByteData bd, int byteOffset) =>
    bd.getUint32(byteOffset, Endian.little);

@pragma('vm:prefer-inline')
int _swap32(int x) =>
    ((x & 0x000000FF) << 24) |
    ((x & 0x0000FF00) << 8) |
    ((x >>> 8) & 0x0000FF00) |
    ((x >>> 24) & 0x000000FF);

@pragma('vm:prefer-inline')
int _rotl32(int x, int r) {
  final u = x & 0xFFFFFFFF;
  return ((u << r) | (u >>> (32 - r))) & 0xFFFFFFFF;
}

@pragma('vm:prefer-inline')
int _swap64(int x) =>
    (_swap32(x & 0xFFFFFFFF) << 32) | _swap32((x >>> 32) & 0xFFFFFFFF);

@pragma('vm:prefer-inline')
(int low64, int high64) _mult64to128(int lhs, int rhs) {
  final loLo = (lhs & 0xFFFFFFFF) * (rhs & 0xFFFFFFFF);
  final hiLo = (lhs >>> 32) * (rhs & 0xFFFFFFFF);
  final loHi = (lhs & 0xFFFFFFFF) * (rhs >>> 32);
  final hiHi = (lhs >>> 32) * (rhs >>> 32);
  final cross = (loLo >>> 32) + (hiLo & 0xFFFFFFFF) + loHi;
  final upper = (hiLo >>> 32) + (cross >>> 32) + hiHi;
  final lower = (cross << 32) | (loLo & 0xFFFFFFFF);
  return (lower, upper);
}

@pragma('vm:prefer-inline')
int _mul128Fold64(int lhs, int rhs) {
  final (lower, upper) = _mult64to128(lhs, rhs);
  return lower ^ upper;
}

@pragma('vm:prefer-inline')
int _xxh3Avalanche(int h) {
  h ^= h >>> 37;
  h *= 0x165667919E3779F9;
  return h ^ (h >>> 32);
}

@pragma('vm:prefer-inline')
int _xxh64Avalanche(int h) {
  h ^= h >>> 33;
  h *= kXXHPrime64_2;
  h ^= h >>> 29;
  h *= kXXHPrime64_3;
  return h ^ (h >>> 32);
}

@pragma('vm:prefer-inline')
int _mix16B(ByteData input, int inOff, ByteData secret, int secOff, int seed) {
  final inputLo = _readLE64(input, inOff);
  final inputHi = _readLE64(input, inOff + 8);
  return _mul128Fold64(
    inputLo ^ (_readLE64(secret, secOff) + seed),
    inputHi ^ (_readLE64(secret, secOff + 8) - seed),
  );
}

@pragma('vm:prefer-inline')
(int low64, int high64) _mix32B(
  int accLo,
  int accHi,
  ByteData input,
  int in1Off,
  int in2Off,
  ByteData secret,
  int secOff,
  int seed,
) {
  accLo += _mix16B(input, in1Off, secret, secOff, seed);
  accLo ^= _readLE64(input, in2Off) + _readLE64(input, in2Off + 8);
  accHi += _mix16B(input, in2Off, secret, secOff + 16, seed);
  accHi ^= _readLE64(input, in1Off) + _readLE64(input, in1Off + 8);
  return (accLo, accHi);
}

/// Pure Dart XXH3 128-bit hash function.
XXH128Digest xxh3_128(Uint8List input, {int seed = 0, Uint8List? secret}) {
  final inputView = ByteData.view(
    input.buffer,
    input.offsetInBytes,
    input.lengthInBytes,
  );
  final length = input.lengthInBytes;
  final ByteData secretView;
  if (secret != null) {
    if (secret.lengthInBytes < kSecretSizeMin) {
      throw ArgumentError.value(
        secret.lengthInBytes,
        'secret.lengthInBytes',
        'Secret must be at least $kSecretSizeMin bytes',
      );
    }
    secretView = ByteData.view(
      secret.buffer,
      secret.offsetInBytes,
      secret.lengthInBytes,
    );
  } else {
    secretView = kSecretView;
  }
  final secretLength = secretView.lengthInBytes;

  return switch (length) {
    <= 16 => _len0to16_128(inputView, length, secretView, seed),
    <= 128 => _len17to128_128(inputView, length, secretView, seed),
    <= 240 => _len129to240_128(inputView, length, secretView, seed),
    _ => _hashLong_128(inputView, length, secretView, secretLength, seed),
  };
}

XXH128Digest _len0to16_128(
  ByteData input,
  int length,
  ByteData secret,
  int seed,
) {
  if (length > 8) return _len9to16_128(input, length, secret, seed);
  if (length >= 4) return _len4to8_128(input, length, secret, seed);
  if (length > 0) return _len1to3_128(input, length, secret, seed);
  final bitflipl = _readLE64(secret, 64) ^ _readLE64(secret, 72);
  final bitfliph = _readLE64(secret, 80) ^ _readLE64(secret, 88);
  return XXH128Digest(
    _xxh64Avalanche(seed ^ bitflipl),
    _xxh64Avalanche(seed ^ bitfliph),
  );
}

XXH128Digest _len1to3_128(
  ByteData input,
  int length,
  ByteData secret,
  int seed,
) {
  final c1 = input.getUint8(0);
  final c2 = input.getUint8(length >>> 1);
  final c3 = input.getUint8(length - 1);
  final combinedl = ((c1 << 16) | (c2 << 24) | c3 | (length << 8)) & 0xFFFFFFFF;
  final combinedh = _rotl32(_swap32(combinedl), 13);
  final bitflipl = (_readLE32(secret, 0) ^ _readLE32(secret, 4)) + seed;
  final bitfliph = (_readLE32(secret, 8) ^ _readLE32(secret, 12)) - seed;
  final keyedLo = combinedl ^ bitflipl;
  final keyedHi = combinedh ^ bitfliph;
  return XXH128Digest(_xxh64Avalanche(keyedLo), _xxh64Avalanche(keyedHi));
}

XXH128Digest _len4to8_128(
  ByteData input,
  int length,
  ByteData secret,
  int seed,
) {
  final seed64 = seed ^ (_swap32(seed & 0xFFFFFFFF) << 32);
  final inputLo = _readLE32(input, 0);
  final inputHi = _readLE32(input, length - 4);
  final input64 = inputLo + (inputHi << 32);
  final bitflip = (_readLE64(secret, 16) ^ _readLE64(secret, 24)) + seed64;
  final keyed = input64 ^ bitflip;
  var (mLo, mHi) = _mult64to128(keyed, kXXHPrime64_1 + (length << 2));
  mHi += mLo << 1;
  mLo ^= mHi >>> 3;
  mLo ^= mLo >>> 35;
  mLo *= kPrimeMx2;
  mLo ^= mLo >>> 28;
  mHi = _xxh3Avalanche(mHi);
  return XXH128Digest(mLo, mHi);
}

XXH128Digest _len9to16_128(
  ByteData input,
  int length,
  ByteData secret,
  int seed,
) {
  final bitflipl = (_readLE64(secret, 32) ^ _readLE64(secret, 40)) - seed;
  final bitfliph = (_readLE64(secret, 48) ^ _readLE64(secret, 56)) + seed;
  final inputLo = _readLE64(input, 0);
  var inputHi = _readLE64(input, length - 8);
  var (mLo, mHi) = _mult64to128(inputLo ^ inputHi ^ bitflipl, kXXHPrime64_1);
  mLo += (length - 1) << 54;
  inputHi ^= bitfliph;
  mHi += inputHi + ((inputHi & 0xFFFFFFFF) * (kXXHPrime32_2 - 1));
  mLo ^= _swap64(mHi);
  var (hLo, hHi) = _mult64to128(mLo, kXXHPrime64_2);
  hHi += mHi * kXXHPrime64_2;
  return XXH128Digest(_xxh3Avalanche(hLo), _xxh3Avalanche(hHi));
}

XXH128Digest _len17to128_128(
  ByteData input,
  int length,
  ByteData secret,
  int seed,
) {
  int accLo = length * kXXHPrime64_1;
  int accHi = 0;
  if (length > 32) {
    if (length > 64) {
      if (length > 96) {
        (accLo, accHi) = _mix32B(
          accLo,
          accHi,
          input,
          48,
          length - 64,
          secret,
          96,
          seed,
        );
      }
      (accLo, accHi) = _mix32B(
        accLo,
        accHi,
        input,
        32,
        length - 48,
        secret,
        64,
        seed,
      );
    }
    (accLo, accHi) = _mix32B(
      accLo,
      accHi,
      input,
      16,
      length - 32,
      secret,
      32,
      seed,
    );
  }
  (accLo, accHi) = _mix32B(
    accLo,
    accHi,
    input,
    0,
    length - 16,
    secret,
    0,
    seed,
  );
  final hLo = _xxh3Avalanche(accLo + accHi);
  final hHi = -_xxh3Avalanche(
    (accLo * kXXHPrime64_1) +
        (accHi * kXXHPrime64_4) +
        ((length - seed) * kXXHPrime64_2),
  );
  return XXH128Digest(hLo, hHi);
}

XXH128Digest _len129to240_128(
  ByteData input,
  int length,
  ByteData secret,
  int seed,
) {
  int accLo = length * kXXHPrime64_1;
  int accHi = 0;
  for (int i = 32; i < 160; i += 32) {
    (accLo, accHi) = _mix32B(
      accLo,
      accHi,
      input,
      i - 32,
      i - 16,
      secret,
      i - 32,
      seed,
    );
  }
  accLo = _xxh3Avalanche(accLo);
  accHi = _xxh3Avalanche(accHi);
  for (int i = 160; i <= length; i += 32) {
    (accLo, accHi) = _mix32B(
      accLo,
      accHi,
      input,
      i - 32,
      i - 16,
      secret,
      3 + i - 160,
      seed,
    );
  }
  (accLo, accHi) = _mix32B(
    accLo,
    accHi,
    input,
    length - 16,
    length - 32,
    secret,
    kSecretSizeMin - 17 - 16,
    -seed,
  );
  final hLo = _xxh3Avalanche(accLo + accHi);
  final hHi = -_xxh3Avalanche(
    (accLo * kXXHPrime64_1) +
        (accHi * kXXHPrime64_4) +
        ((length - seed) * kXXHPrime64_2),
  );
  return XXH128Digest(hLo, hHi);
}

XXH128Digest _hashLong_128(
  ByteData input,
  int length,
  ByteData secret,
  int secretLength,
  int seed,
) {
  final acc = Uint64List(8);
  acc[0] = kXXHPrime32_3;
  acc[1] = kXXHPrime64_1;
  acc[2] = kXXHPrime64_2;
  acc[3] = kXXHPrime64_3;
  acc[4] = kXXHPrime64_4;
  acc[5] = kXXHPrime32_2;
  acc[6] = kXXHPrime64_5;
  acc[7] = kXXHPrime32_1;

  final nbStripesPerBlock =
      (secretLength - kStripeLength) ~/ kSecretConsumeRate;
  final blockLen = kStripeLength * nbStripesPerBlock;
  final nbBlocks = (length - 1) ~/ blockLen;

  for (int n = 0; n < nbBlocks; n++) {
    final blockOffset = n * blockLen;
    for (int s = 0; s < nbStripesPerBlock; s++) {
      _accumulate512(
        acc,
        input,
        secret,
        blockOffset + (s * kStripeLength),
        s * kSecretConsumeRate,
      );
    }
    // Scramble accumulator
    final scrambleOffset = secretLength - kStripeLength;
    for (int i = 0; i < 8; i++) {
      final accI = acc[i];
      acc[i] =
          ((accI ^ (accI >>> 47)) ^
              _readLE64(secret, scrambleOffset + (8 * i))) *
          kXXHPrime32_1;
    }
  }

  // Last block stripes
  final nbStripes = ((length - 1) - (blockLen * nbBlocks)) ~/ kStripeLength;
  final lastBlockOffset = nbBlocks * blockLen;
  for (int s = 0; s < nbStripes; s++) {
    _accumulate512(
      acc,
      input,
      secret,
      lastBlockOffset + (s * kStripeLength),
      s * kSecretConsumeRate,
    );
  }

  // Last stripe
  _accumulate512(
    acc,
    input,
    secret,
    length - kStripeLength,
    secretLength - kStripeLength - 7,
  );

  // Merge accumulators for Low 64
  int lowResult = length * kXXHPrime64_1;
  for (int i = 0; i < 4; i++) {
    final int accOffset = 2 * i;
    final int secretOffset = 11 + 16 * i;
    lowResult += _mul128Fold64(
      acc[accOffset] ^ _readLE64(secret, secretOffset),
      acc[accOffset + 1] ^ _readLE64(secret, secretOffset + 8),
    );
  }
  final low = _xxh3Avalanche(lowResult);

  // Merge accumulators for High 64
  int highResult = ~(length * kXXHPrime64_2);
  for (int i = 0; i < 4; i++) {
    final int accOffset = 2 * i;
    final int secretOffset = (secretLength - 64 - 11) + 16 * i;
    highResult += _mul128Fold64(
      acc[accOffset] ^ _readLE64(secret, secretOffset),
      acc[accOffset + 1] ^ _readLE64(secret, secretOffset + 8),
    );
  }
  final high = _xxh3Avalanche(highResult);

  return XXH128Digest(low, high);
}

@pragma('vm:prefer-inline')
void _accumulate512(
  Uint64List acc,
  ByteData input,
  ByteData secret,
  int inputOffset,
  int secretOffset,
) {
  for (int i = 0; i < 8; i++) {
    final dataOffset = i * 8;
    final dataVal = _readLE64(input, inputOffset + dataOffset);
    final dataKey = dataVal ^ _readLE64(secret, secretOffset + dataOffset);
    acc[i ^ 1] += dataVal;
    acc[i] += (dataKey & 0xFFFFFFFF) * (dataKey >>> 32);
  }
}
