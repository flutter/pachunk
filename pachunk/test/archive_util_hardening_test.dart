// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';
import 'dart:typed_data';

import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/src/ffi/libdeflate_ffi.dart';
import 'package:test/test.dart';

/// Builds a deterministic ZIP holding [files].
Uint8List _zipOf(Map<String, List<int>> files) =>
    ArchiveUtil.createDeterministicZip([
      for (final f in files.entries)
        ArchiveEntry(name: f.key, data: Uint8List.fromList(f.value)),
    ]);

/// Offset of the End of Central Directory record (no archive comment).
int _eocd(Uint8List zip) => zip.length - 22;

/// Offset of the Central Directory.
int _centralDir(Uint8List zip) =>
    ByteData.sublistView(zip).getUint32(_eocd(zip) + 16, Endian.little);

/// Strips the Central Directory and EOCD so readers fall back to the
/// sequential local-file-header scanner.
Uint8List _stripCentralDir(Uint8List zip) =>
    Uint8List.fromList(zip.sublist(0, _centralDir(zip)));

/// Runs [body] against an off-heap copy of [bytes].
T _withOffHeap<T>(Uint8List bytes, T Function(OffHeapBuffer buf) body) {
  final buf = OffHeapBuffer.fromBytes(bytes);
  try {
    return body(buf);
  } finally {
    buf.free();
  }
}

final Matcher _throwsFormat = throwsA(isA<FormatException>());

void main() {
  group('[HIGH-1] bounded inflate', () {
    final bomb = Uint8List(1024 * 1024); // 1 MiB of zeros deflates to ~1 KiB

    test('sequential path with unknown size stops at maxEntryBytes', () {
      final zip = _stripCentralDir(_zipOf({'bomb.bin': bomb}));
      // Zero the declared sizes so the scanner has no size to trust.
      ByteData.sublistView(zip).setUint32(22, 0, Endian.little);
      expect(
        () => ArchiveUtil.unrollArchive(zip, maxEntryBytes: 64 * 1024),
        _throwsFormat,
      );
      _withOffHeap(zip, (buf) {
        expect(
          () => ArchiveUtil.unrollArchiveFromPointer(
            buf.pointer,
            buf.length,
            maxEntryBytes: 64 * 1024,
          ),
          _throwsFormat,
        );
      });
      // The default cap still lets a legitimate 1 MiB entry through.
      final entries = ArchiveUtil.unrollArchive(zip);
      expect(entries.single.data, equals(bomb));
    });

    test('central directory entry that inflates short of its declared size '
        'is rejected', () {
      final zip = _zipOf({'a.bin': bomb});
      final cd = _centralDir(zip);
      final data = ByteData.sublistView(zip);
      data.setUint32(22, bomb.length + 4096, Endian.little);
      data.setUint32(cd + 24, bomb.length + 4096, Endian.little);
      expect(() => ArchiveUtil.unrollArchive(zip), _throwsFormat);
    });

    test('central directory entry that inflates past its declared size is '
        'rejected', () {
      final zip = _zipOf({'a.bin': bomb});
      final cd = _centralDir(zip);
      final data = ByteData.sublistView(zip);
      data.setUint32(22, 1024, Endian.little);
      data.setUint32(cd + 24, 1024, Endian.little);
      expect(
        () => ArchiveUtil.unrollArchive(zip),
        throwsA(anyOf(isA<FormatException>(), isA<LibdeflateException>())),
      );
    });

    test('declared size above maxEntryBytes is rejected', () {
      final zip = _zipOf({'a.bin': bomb});
      expect(
        () => ArchiveUtil.unrollArchive(zip, maxEntryBytes: 1024),
        throwsA(anyOf(isA<FormatException>(), isA<RangeError>())),
      );
    });

    test('cumulative output is capped by maxTotalBytes', () {
      final zip = _zipOf({
        'a.txt': List.filled(80, 1),
        'b.txt': List.filled(80, 2),
      });
      expect(
        () => ArchiveUtil.unrollArchive(zip, maxTotalBytes: 100),
        _throwsFormat,
      );
      _withOffHeap(zip, (buf) {
        expect(
          () => ArchiveUtil.unrollArchiveFromPointer(
            buf.pointer,
            buf.length,
            maxTotalBytes: 100,
          ),
          _throwsFormat,
        );
      });
      expect(ArchiveUtil.unrollArchive(zip, maxTotalBytes: 160), hasLength(2));
    });
  });

  group('[HIGH-2] fail-closed ZIP reading and ZIP32 writer limits', () {
    Uint8List zipWithMethod(int method) {
      final zip = _zipOf({'a.txt': 'hello world hello world'.codeUnits});
      final data = ByteData.sublistView(zip);
      data.setUint16(8, method, Endian.little);
      data.setUint16(_centralDir(zip) + 10, method, Endian.little);
      return zip;
    }

    test('unsupported compression method is rejected on every reader', () {
      final zip = zipWithMethod(12); // BZIP2
      expect(() => ArchiveUtil.unrollArchive(zip), _throwsFormat);
      expect(
        () => ArchiveUtil.unrollArchive(_stripCentralDir(zip)),
        _throwsFormat,
      );
      _withOffHeap(zip, (buf) {
        expect(
          () => ArchiveUtil.unrollArchiveFromPointer(buf.pointer, buf.length),
          _throwsFormat,
        );
        expect(
          () => ArchiveUtil.forEachEntryOffHeap(
            buf.pointer,
            buf.length,
            onEntry: (_) {},
          ),
          _throwsFormat,
        );
      });
    });

    test('non-empty entry with an empty payload is rejected', () {
      final zip = _zipOf({'a.txt': 'abc'.codeUnits, 'b.txt': <int>[]});
      // Point a.txt's central directory entry at a zero-byte payload.
      ByteData.sublistView(zip)
          .setUint32(_centralDir(zip) + 20, 0, Endian.little);
      expect(() => ArchiveUtil.unrollArchive(zip), _throwsFormat);
    });

    test('totalEntries 0xFFFF walks the central directory by byte range', () {
      final zip = _zipOf({
        'a': [1],
        'b': [2],
        'c': [3],
      });
      final data = ByteData.sublistView(zip);
      data.setUint16(_eocd(zip) + 8, 0xFFFF, Endian.little);
      data.setUint16(_eocd(zip) + 10, 0xFFFF, Endian.little);
      expect(
        ArchiveUtil.unrollArchive(zip).map((e) => e.name),
        equals(['a', 'b', 'c']),
      );
    });

    test('central directory shorter than totalEntries is rejected', () {
      final zip = _zipOf({
        'a': [1],
        'b': [2],
      });
      ByteData.sublistView(zip).setUint16(_eocd(zip) + 10, 5, Endian.little);
      expect(() => ArchiveUtil.unrollArchive(zip), _throwsFormat);
    });

    test('writers reject more than 65535 entries', () {
      final entries = List.generate(
        0x10000,
        (i) => ArchiveEntry(name: 'f$i', data: Uint8List(0)),
      );
      expect(() => ArchiveUtil.createDeterministicZip(entries), _throwsFormat);
      expect(
        () => ArchiveUtil.computeDeterministicZipSummary(entries),
        _throwsFormat,
      );
      expect(
        () => ArchiveUtil.createDeterministicZipToOffHeap(entries),
        _throwsFormat,
      );
    });

    test('writers reject entry names longer than 65535 bytes', () {
      final entry = ArchiveEntry(name: 'a' * 0x10000, data: Uint8List(1));
      expect(() => ArchiveUtil.createDeterministicZip([entry]), _throwsFormat);
    });

    test('writers reject uncompressed sizes above 0xFFFFFFFF', () {
      final entry = ArchiveEntry.precompressed(
        name: 'huge.bin',
        data: Uint8List(0),
        precompressedData: Uint8List(1),
        precomputedCrc32: 0,
        compressionMethod: 8,
        precomputedUncompressedSize: 0x100000000,
      );
      expect(() => ArchiveUtil.createDeterministicZip([entry]), _throwsFormat);
    });
  });

  group('[MEDIUM-2] off-heap lifetimes', () {
    test('freed off-heap entry no longer exposes a dangling view', () {
      final entry = ArchiveEntry.offHeap(
        name: 'a.bin',
        offHeapBuffer: OffHeapBuffer.fromBytes(Uint8List.fromList([1, 2, 3])),
      );
      expect(entry.data, equals([1, 2, 3]));
      entry.free();
      expect(() => entry.data, throwsStateError);
      expect(() => entry.bytes, throwsStateError);
    });

    test('effectivePrecompressedData throws after the buffer is freed', () {
      final raw = OffHeapBuffer.fromBytes(Uint8List.fromList([9, 9]));
      final entry = ArchiveEntry.precompressed(
        name: 'a.bin',
        data: Uint8List(0),
        precompressedData: Uint8List(0),
        precomputedCrc32: 0,
        compressionMethod: 0,
        precompressedOffHeapAddress: raw.address,
        precompressedOffHeapLength: raw.length,
      );
      expect(entry.effectivePrecompressedData, equals([9, 9]));
      entry.free();
      expect(() => entry.effectivePrecompressedData, throwsStateError);
    });

    test('createDeterministicZipToOffHeap copies entries that share a '
        'buffer before freeing it', () {
      final payload = Uint8List.fromList(List.generate(4096, (i) => i * 31));
      final shared = OffHeapBuffer.fromBytes(payload);
      final first = ArchiveEntry.offHeap(name: 'a.bin', offHeapBuffer: shared);
      final second = ArchiveEntry.offHeap(name: 'b.bin', offHeapBuffer: shared);
      final out = ArchiveUtil.createDeterministicZipToOffHeap([first, second]);
      try {
        final entries = ArchiveUtil.unrollArchive(
          Uint8List.fromList(out.asTypedList()),
        );
        expect(entries.map((e) => e.data), everyElement(equals(payload)));
        expect(first.isFreed && second.isFreed, isTrue);
      } finally {
        out.free();
      }
    });

    test('OffHeapBuffer.fromRandomAccessFile rejects short reads', () {
      final dir = Directory.systemTemp.createTempSync('s4_short_read_');
      try {
        final file = File('${dir.path}/f.bin')..writeAsBytesSync([1, 2, 3]);
        final raf = file.openSync();
        try {
          expect(
            () => OffHeapBuffer.fromRandomAccessFile(raf, 0, 10),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          raf.closeSync();
        }
        expect(OffHeapBuffer.fromFile(file).asTypedList(), equals([1, 2, 3]));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('[LOW-2] symlink modes and rename platform defaults', () {
    test('determineEffectiveMode preserves S_IFLNK modes', () {
      const symlinkMode = 0xA1FF;
      expect(
        ArchiveUtil.determineEffectiveMode(
          'bin/tool',
          Uint8List(0),
          symlinkMode,
        ),
        equals(symlinkMode),
      );
      expect(
        ArchiveEntry(
          name: 'l',
          data: Uint8List(0),
          mode: symlinkMode,
        ).isSymlink,
        isTrue,
      );
      expect(ArchiveEntry(name: 'f', data: Uint8List(0)).isSymlink, isFalse);
    });

    test('injecting renameFn does not enable Windows retries', () {
      final sleeps = <Duration>[];
      expect(
        () => ArchiveUtil.atomicRenameWithTombstone(
          File('/nonexistent/tmp'),
          File('/nonexistent/dest'),
          renameFn: (f, t) => throw FileSystemException('locked', f.path),
          sleepFn: sleeps.add,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(sleeps, isEmpty);
    }, skip: Platform.isWindows ? 'host is Windows' : false);
  });
}
