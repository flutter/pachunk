import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/ci/manifest_differ.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/zucchini_process.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Deterministic W3C WebAssembly binary builders for both:
// 1. Non-GC linear-memory Wasm (Emscripten / CanvasKit style: shifted call
//    indices, globals, passive/active data segments, shifted i32.const >= 1024
//    & memarg offsets >= 4096, SIMD 0xFD, Bulk Memory 0xFC)
// 2. WasmGC (`dart2wasm` style: Section 1 `rec` 0x4E + `sub` 0x50 + `struct`
//    0x5F + `array` 0x5E, Section 6 `const` struct/string DAG, Section 9
//    dispatch tables, shifted `i32.const <ClassID>` headers & selector offsets,
//    `struct.new`, `struct.get`, `array.new_data`, `ref.cast`, `call_ref`)
// ---------------------------------------------------------------------------

void _writeUleb(BytesBuilder b, int v) {
  var x = v;
  do {
    var byte = x & 0x7f;
    x >>>= 7;
    if (x != 0) byte |= 0x80;
    b.addByte(byte);
  } while (x != 0);
}

void _writeSleb(BytesBuilder b, int v) {
  var x = v;
  var more = true;
  while (more) {
    var byte = x & 0x7f;
    x >>= 7;
    final signBit = (byte & 0x40) != 0;
    if ((x == 0 && !signBit) || (x == -1 && signBit)) {
      more = false;
    } else {
      byte |= 0x80;
    }
    b.addByte(byte);
  }
}

void _writeSection(BytesBuilder mod, int id, Uint8List payload) {
  mod.addByte(id);
  _writeUleb(mod, payload.length);
  mod.add(payload);
}

void _writeUtf8Vec(BytesBuilder b, String s) {
  final bytes = Uint8List.fromList(s.codeUnits);
  _writeUleb(b, bytes.length);
  b.add(bytes);
}

/// Builds a realistic multi-function Non-GC C++/Emscripten linear-memory Wasm
/// module (~140 KB) whose `.rodata` base address shifts by [rodataShift] and
/// whose prepended helper count shifts all downstream function indices by
/// [insertedFuncs].
Uint8List buildSyntheticNonGcWasm({
  required int insertedFuncs,
  required int rodataShift,
  int coreFuncCount = 420,
}) {
  final mod = BytesBuilder(copy: false);
  mod.add(const [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]);

  // Section 1: Type section — 2 core func types: (i32, i32) -> (i32), (i32) -> ()
  final sec1 = BytesBuilder(copy: false);
  _writeUleb(sec1, 2);
  sec1.add(const [0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F]);
  sec1.add(const [0x60, 0x01, 0x7F, 0x00]);
  _writeSection(mod, 1, sec1.takeBytes());

  // Section 2: Import section — 1 imported host function + 1 linear memory
  final sec2 = BytesBuilder(copy: false);
  _writeUleb(sec2, 2);
  _writeUtf8Vec(sec2, 'env');
  _writeUtf8Vec(sec2, 'host_log');
  sec2.add(const [0x00, 0x01]); // func type 1
  _writeUtf8Vec(sec2, 'env');
  _writeUtf8Vec(sec2, 'memory');
  sec2.add(const [0x02, 0x00, 0x10]); // min 16 pages
  _writeSection(mod, 2, sec2.takeBytes());

  final totalFuncs = insertedFuncs + coreFuncCount;

  // Section 3: Function section
  final sec3 = BytesBuilder(copy: false);
  _writeUleb(sec3, totalFuncs);
  for (var i = 0; i < totalFuncs; i++) {
    _writeUleb(sec3, 0);
  }
  _writeSection(mod, 3, sec3.takeBytes());

  // Section 4: Table section (funcref table for indirect Skia vtable dispatch)
  final sec4 = BytesBuilder(copy: false);
  _writeUleb(sec4, 1);
  sec4.add(const [0x70, 0x00]);
  _writeUleb(sec4, totalFuncs + 4);
  _writeSection(mod, 4, sec4.takeBytes());

  // Section 6: Global section (stack pointer global)
  final sec6 = BytesBuilder(copy: false);
  _writeUleb(sec6, 1);
  sec6.add(const [0x7F, 0x01, 0x41]);
  _writeSleb(sec6, 65536 + rodataShift);
  sec6.addByte(0x0B);
  _writeSection(mod, 6, sec6.takeBytes());

  // Section 9: Element section (active vtable entries shifting by +insertedFuncs)
  final sec9 = BytesBuilder(copy: false);
  _writeUleb(sec9, 1);
  sec9.add(const [0x00, 0x41, 0x01, 0x0B]);
  _writeUleb(sec9, coreFuncCount);
  for (var i = 0; i < coreFuncCount; i++) {
    _writeUleb(sec9, 1 + insertedFuncs + i);
  }
  _writeSection(mod, 9, sec9.takeBytes());

  // Section 10: Code section
  final sec10 = BytesBuilder(copy: false);
  _writeUleb(sec10, totalFuncs);
  for (var i = 0; i < totalFuncs; i++) {
    final body = BytesBuilder(copy: false);
    // 1 local block: 2 x i32, 1 x v128
    _writeUleb(body, 2);
    body.add(const [0x02, 0x7F, 0x01, 0x7B]);
    final logicalId = i < insertedFuncs ? (9000 + i) : (i - insertedFuncs);
    var rng = (logicalId * 2654435761 + 0x9e3779b9) & 0x7fffffff;

    for (var step = 0; step < 36; step++) {
      rng = (rng * 1103515245 + 12345) & 0x7fffffff;
      // Load from shifted .rodata linear memory (`i32.load align=2 offset>=8192`)
      body.add(const [0x20, 0x00]); // local.get 0
      body.add(const [0x28, 0x02]); // i32.load align=4
      _writeUleb(body, 8192 + rodataShift + ((rng & 0x7ff) << 2));
      // Add shifted .rodata string address (`i32.const >= 4096`)
      body.addByte(0x41);
      _writeSleb(body, 16384 + rodataShift + (rng & 0xfff));
      body.addByte(0x6A); // i32.add
      // Call shifted neighbor function (`call <1 + insertedFuncs + callee>`)
      final callee = 1 + insertedFuncs + (rng % coreFuncCount);
      body.addByte(0x20);
      body.addByte(0x01); // local.get 1
      body.addByte(0x10); // call
      _writeUleb(body, callee);
      body.addByte(0x21);
      body.addByte(0x02); // local.set 2
    }
    // Exercise 128-bit SIMD v128.const + i32x4.extract_lane
    body.add(const [0xFD, 0x0C]);
    for (var lane = 0; lane < 16; lane++) {
      body.addByte((logicalId + lane) & 0xff);
    }
    body.add(const [0xFD, 0x15, 0x00]); // i32x4.extract_lane 0
    body.add(const [0x20, 0x02, 0x6A, 0x0B]); // local.get 2, i32.add, end

    final rawBody = body.takeBytes();
    _writeUleb(sec10, rawBody.length);
    sec10.add(rawBody);
  }
  _writeSection(mod, 10, sec10.takeBytes());

  // Section 11: Data section (.rodata segment)
  final sec11 = BytesBuilder(copy: false);
  _writeUleb(sec11, 1);
  sec11.addByte(0x00);
  sec11.addByte(0x41);
  _writeSleb(sec11, 8192 + rodataShift);
  sec11.addByte(0x0B);
  final rodata = Uint8List.fromList(
    List<int>.generate(1024, (i) => (i * 37 + 11) & 0xff),
  );
  _writeUleb(sec11, rodata.length);
  sec11.add(rodata);
  _writeSection(mod, 11, sec11.takeBytes());

  return mod.takeBytes();
}

/// Builds a realistic multi-function WasmGC (`dart2wasm` style, ~130 KB) module
/// where inserting [insertedClasses] new subclasses shifts:
/// - GC `struct` / `func` type indices in Section 1 (`rec` 0x4E + `sub` 0x50 + `struct` 0x5F),
/// - `Section 6` `const` object & UTF string globals,
/// - `i32.const <ClassID>` object headers & selector offsets in EVERY function!
Uint8List buildSyntheticDartWasmGc({
  required int insertedClasses,
  int coreFuncCount = 420,
}) {
  final mod = BytesBuilder(copy: false);
  mod.add(const [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]);

  final baseTypes = insertedClasses + 4;
  // Section 1: WasmGC `rec` group containing:
  // - [0]: array (mut i16) string backing store (`0x5E 0x77 0x01`)
  // - [1..baseTypes]: `sub` struct types (`Object` + subclasses)
  // - [funcTypeIdx]: `(ref null 1, i32) -> (i32)`
  final funcTypeIdx = 1 + baseTypes;
  final sec1 = BytesBuilder(copy: false);
  _writeUleb(sec1, 1); // 1 top-level `rec` group
  sec1.addByte(0x4E);
  _writeUleb(sec1, baseTypes + 2);
  // Type 0: mutable i16 array (`OneByte/TwoByteString` backing array)
  sec1.add(const [0x5E, 0x77, 0x01]);
  // Type 1: root Object struct { field0: i32 ClassID, field1: i32 hash }
  sec1.add(const [0x50, 0x00, 0x5F, 0x02, 0x7F, 0x00, 0x7F, 0x01]);
  // Types 2..baseTypes: subclasses inheriting Type 1 `{ i32 ClassID, i32 hash, ref null 0 str }`
  for (var c = 0; c < baseTypes - 1; c++) {
    sec1.add(const [0x50, 0x01, 0x01, 0x5F, 0x03, 0x7F, 0x00, 0x7F, 0x01]);
    sec1.add(const [0x63, 0x00, 0x00]); // field2: immutable (ref null 0)
  }
  // Type funcTypeIdx: (ref null 1, i32) -> (i32)
  sec1.add(const [0x60, 0x02, 0x63, 0x01, 0x7F, 0x01, 0x7F]);
  _writeSection(mod, 1, sec1.takeBytes());

  final targetStructType = baseTypes; // shifts by +insertedClasses!
  final classIdBase = 100 + insertedClasses * 7; // shifts every ClassID header!
  final totalFuncs = insertedClasses + coreFuncCount;

  // Section 3: Function section
  final sec3 = BytesBuilder(copy: false);
  _writeUleb(sec3, totalFuncs);
  for (var i = 0; i < totalFuncs; i++) {
    _writeUleb(sec3, funcTypeIdx);
  }
  _writeSection(mod, 3, sec3.takeBytes());

  // Section 6: Global section — `dart2wasm` const String + const Object pool!
  final sec6 = BytesBuilder(copy: false);
  const constCount = 16;
  _writeUleb(sec6, constCount);
  for (var g = 0; g < constCount; g++) {
    sec6.add(const [0x64]); // non-null (ref targetStructType)
    _writeSleb(sec6, targetStructType);
    sec6.addByte(0x00); // immutable const global
    sec6.addByte(0x41);
    _writeSleb(sec6, classIdBase + g); // shifted ClassID!
    sec6.addByte(0x41);
    _writeSleb(sec6, 1000 + g);
    // array.new_data 0 g (offset=0, len=8)
    sec6.add(const [0x41, 0x00, 0x41, 0x04, 0xFB, 0x09, 0x00]);
    _writeUleb(sec6, g);
    // struct.new targetStructType
    sec6.add(const [0xFB, 0x00]);
    _writeUleb(sec6, targetStructType);
    sec6.addByte(0x0B);
  }
  _writeSection(mod, 6, sec6.takeBytes());

  // Section 10: Code section — allocates WasmGC structs, reads fields, casts, calls!
  final sec10 = BytesBuilder(copy: false);
  _writeUleb(sec10, totalFuncs);
  for (var i = 0; i < totalFuncs; i++) {
    final body = BytesBuilder(copy: false);
    _writeUleb(body, 2);
    body.add(const [0x02, 0x7F]); // 2 x i32 locals
    body.add(const [0x01, 0x63]); // 1 x (ref null targetStructType) local
    _writeSleb(body, targetStructType);

    final logicalId = i < insertedClasses ? (8000 + i) : (i - insertedClasses);
    var rng = (logicalId * 2246822519 + 0x85ebca77) & 0x7fffffff;

    for (var step = 0; step < 30; step++) {
      rng = (rng * 1103515245 + 12345) & 0x7fffffff;
      // Allocate WasmGC object header with shifted `i32.const <ClassID>`!
      body.addByte(0x41);
      _writeSleb(body, classIdBase + (rng & 0x3f));
      body.addByte(0x20);
      body.addByte(0x01); // param i32
      // Reference const Global string array via `global.get` + `struct.get`
      body.addByte(0x23);
      _writeUleb(body, rng % constCount);
      body.add(const [0xFB, 0x02]); // struct.get targetStructType 2
      _writeUleb(body, targetStructType);
      _writeUleb(body, 2);
      // `struct.new targetStructType` -> `struct.get targetStructType 1`
      body.add(const [0xFB, 0x00]);
      _writeUleb(body, targetStructType);
      body.add(const [0xFB, 0x02]);
      _writeUleb(body, targetStructType);
      _writeUleb(body, 1);
      // Shifted call + virtual selector offset `i32.const`
      body.addByte(0x41);
      _writeSleb(body, 300 + insertedClasses * 3 + (rng & 0x1f));
      body.addByte(0x10);
      _writeUleb(body, insertedClasses + (rng % coreFuncCount));
      body.add(const [0x6A, 0x21, 0x02]); // i32.add, local.set 2
    }
    body.add(const [0x20, 0x02, 0x0B]); // local.get 2, end
    final rawBody = body.takeBytes();
    _writeUleb(sec10, rawBody.length);
    sec10.add(rawBody);
  }
  _writeSection(mod, 10, sec10.takeBytes());

  // Section 12: DataCount section (required by W3C spec whenever `array.new_data` is used!)
  final sec12 = BytesBuilder(copy: false);
  _writeUleb(sec12, constCount);
  _writeSection(mod, 12, sec12.takeBytes());

  // Section 11: Passive UTF-16 string segments
  final sec11 = BytesBuilder(copy: false);
  _writeUleb(sec11, constCount);
  for (var g = 0; g < constCount; g++) {
    sec11.addByte(0x01); // passive segment
    final strBytes = Uint8List.fromList('const_str_$g'.codeUnits);
    _writeUleb(sec11, strBytes.length);
    sec11.add(strBytes);
  }
  _writeSection(mod, 11, sec11.takeBytes());

  return mod.takeBytes();
}

String _sha256Hex(Uint8List bytes) => sha256.convert(bytes).toString();

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('wasm_zucchini_e2e_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('Wasm & WasmGC Detection and Bit-Exact Native FFI Round-Trip', () {
    test('recognizes both WasmGC and non-GC Wasm magic & distinguishes engine names', () {
      final nonGc = buildSyntheticNonGcWasm(
        insertedFuncs: 0,
        rodataShift: 0,
        coreFuncCount: 16,
      );
      final wasmGc = buildSyntheticDartWasmGc(
        insertedClasses: 0,
        coreFuncCount: 16,
      );

      expect(isWasmMagic(nonGc), isTrue);
      expect(isWasmMagic(wasmGc), isTrue);
      expect(hasBinaryExecutableMagic(nonGc), isTrue);
      expect(hasBinaryExecutableMagic(wasmGc), isTrue);

      expect(
        inferBinaryEngineName('web/canvaskit.wasm', nonGc),
        equals('zucchini-wasm'),
      );
      expect(
        inferBinaryEngineName('web/main.dart.wasm', wasmGc),
        equals('zucchini-wasmgc'),
      );
      expect(
        TriPathDispatcher.classifyRoutingTypeEnum(
          'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
          headerBytes: nonGc,
        ),
        equals(RoutingType.normalizedCdc),
      );
      // Path-only classification (without headerBytes) must also classify .wasm
      // as normalizedCdc across both Flutter and generic profiles.
      expect(
        TriPathDispatcher.classifyRoutingTypeEnum(
          'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
        ),
        equals(RoutingType.normalizedCdc),
      );
      expect(
        ProjectProfile.flutter.classifier.classifyRoutingType(
          'bin/cache/flutter_web_sdk/canvaskit/canvaskit.wasm',
        ),
        equals(RoutingType.normalizedCdc),
      );
      expect(
        ProjectProfile.pachunk.classifier.classifyRoutingType(
          'web/main.dart.wasm',
        ),
        equals(RoutingType.normalizedCdc),
      );
    });

    test('round-trips extreme i64.const literal swings and safely rejects overlong 10-byte LEB128 so CI falls back to raw CDC', () async {
      // 1. Valid extreme i64.const swings (INT64_MAX -> INT64_MIN -> INT64_MAX)
      final extremeMod = BytesBuilder(copy: false)
        ..add(const [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]);
      _writeSection(
        extremeMod,
        1,
        Uint8List.fromList(const [0x01, 0x60, 0x00, 0x01, 0x7E]),
      );
      _writeSection(extremeMod, 3, Uint8List.fromList(const [0x01, 0x00]));
      final extremeBody = BytesBuilder(copy: false)
        ..addByte(0x00) // 0 locals
        ..addByte(0x42) // i64.const INT64_MAX (10-byte SLEB128 ending in 0x00)
        ..add(const [
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0x00,
        ])
        ..addByte(0x42) // i64.const INT64_MIN (10-byte SLEB128 ending in 0x7F)
        ..add(const [
          0x80,
          0x80,
          0x80,
          0x80,
          0x80,
          0x80,
          0x80,
          0x80,
          0x80,
          0x7F,
        ])
        ..addByte(0x7C) // i64.add
        ..addByte(0x42) // i64.const INT64_MAX
        ..add(const [
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0xFF,
          0x00,
        ])
        ..addByte(0x7C) // i64.add
        ..addByte(0x0B); // end
      final extremeBodyBytes = extremeBody.takeBytes();
      final extremeSec10 = BytesBuilder(copy: false)..addByte(0x01);
      _writeUleb(extremeSec10, extremeBodyBytes.length);
      extremeSec10.add(extremeBodyBytes);
      _writeSection(extremeMod, 10, extremeSec10.takeBytes());
      final extremeWasm = extremeMod.takeBytes();

      final extremeSplit = ZucchiniRunner.splitBytes(extremeWasm);
      expect(extremeSplit.success, isTrue);
      final extremeMerged = ZucchiniRunner.mergeBytes(
        extremeSplit.skeletonBytes!,
        extremeSplit.refsBytes!,
      );
      expect(extremeMerged.success, isTrue);
      expect(extremeMerged.outputBytes, equals(extremeWasm));

      // 2. Spec-invalid 10-byte overlong i64.const SLEB128 (10th byte = 0x7E)
      final overlongMod = BytesBuilder(copy: false)
        ..add(const [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]);
      _writeSection(
        overlongMod,
        1,
        Uint8List.fromList(const [0x01, 0x60, 0x00, 0x01, 0x7E]),
      );
      _writeSection(overlongMod, 3, Uint8List.fromList(const [0x01, 0x00]));
      final overlongBody = Uint8List.fromList(const [
        0x00, // 0 locals
        0x42, // i64.const with non-sign-extended 10th byte 0x7E
        0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7E,
        0x0B,
      ]);
      final overlongSec10 = BytesBuilder(copy: false)
        ..addByte(0x01)
        ..addByte(overlongBody.length)
        ..add(overlongBody);
      _writeSection(overlongMod, 10, overlongSec10.takeBytes());
      // Pad with 16 KiB custom section so it exceeds the small-file threshold
      _writeSection(
        overlongMod,
        0,
        Uint8List.fromList([
          0x04,
          0x6E,
          0x61,
          0x6D,
          0x65,
          ...List.filled(16384, 0x41),
        ]),
      );
      final overlongWasm = overlongMod.takeBytes();

      final overlongSplit = ZucchiniRunner.splitBytes(overlongWasm);
      expect(
        overlongSplit.success,
        isFalse,
        reason: 'Overlong 10-byte SLEB128 must be rejected so CI falls back to raw CDC',
      );

      // Verify CiManifestBuilder + ZeroCasEngine safely fall back to raw CDC
      // and reconstruct the exact bytes without hash mismatch!
      final subDir = Directory(p.join(tempDir.path, 'overlong_fallback'))
        ..createSync();
      final sdkV1 = Directory(p.join(subDir.path, 'v1'))..createSync();
      final sdkV2 = Directory(p.join(subDir.path, 'v2'))..createSync();
      File(p.join(sdkV1.path, 'bad.wasm')).writeAsBytesSync(extremeWasm);
      File(p.join(sdkV2.path, 'bad.wasm')).writeAsBytesSync(overlongWasm);

      final casDir = Directory(p.join(subDir.path, 'cas'))..createSync();
      final servedDir = Directory(p.join(subDir.path, 'served'))..createSync();
      final server = PackServer(rootDir: servedDir, requestedPort: 0);
      await server.start();
      try {
        final builder = CiManifestBuilder(
          casPool: CasPool(casDir),
          cdnBaseUrl: server.url.toString(),
          profile: ProjectProfile.flutter,
        );
        final b1 = await builder.buildManifest(
          sourceDir: sdkV1,
          version: '1.0.0',
          outputDbPath: p.join(servedDir.path, 'manifest_1.0.0.fb.zst'),
          outputPackPath: p.join(servedDir.path, '1.0.0.pack'),
        );
        final b2 = await builder.buildManifest(
          sourceDir: sdkV2,
          version: '1.0.1',
          outputDbPath: p.join(servedDir.path, 'manifest_1.0.1.fb.zst'),
          outputPackPath: p.join(servedDir.path, '1.0.1.pack'),
        );
        final badArt = b2.manifest.artifacts.singleWhere(
          (a) => a.path == 'bad.wasm',
        );
        expect(badArt.routingType, equals('cdc'));

        final installDir = Directory(p.join(subDir.path, 'install'))
          ..createSync();
        File(p.join(installDir.path, 'bad.wasm')).writeAsBytesSync(extremeWasm);
        final res = await ZeroCasEngine().upgrade(
          targetDir: installDir,
          sourceManifest: b1.manifest,
          targetManifest: b2.manifest,
          serverUrl: server.url,
          profile: ProjectProfile.flutter,
        );
        expect(res.isSuccess, isTrue, reason: '${res.errors}');
        expect(
          File(p.join(installDir.path, 'bad.wasm')).readAsBytesSync(),
          equals(overlongWasm),
        );
      } finally {
        await server.stop();
      }
    });

    test('splits & merges BOTH WasmGC and non-GC Wasm bit-identically with high skeleton reuse', () {
      final nonGcV1 = buildSyntheticNonGcWasm(insertedFuncs: 0, rodataShift: 0);
      final nonGcV2 = buildSyntheticNonGcWasm(
        insertedFuncs: 5,
        rodataShift: 512,
      );

      final gcV1 = buildSyntheticDartWasmGc(insertedClasses: 0);
      final gcV2 = buildSyntheticDartWasmGc(insertedClasses: 4);

      for (final (label, bin) in [
        ('Non-GC v1', nonGcV1),
        ('Non-GC v2', nonGcV2),
        ('WasmGC v1', gcV1),
        ('WasmGC v2', gcV2),
      ]) {
        final split = ZucchiniRunner.splitBytes(bin);
        expect(
          split.success,
          isTrue,
          reason: '$label split failed: ${split.errorMessage}',
        );
        expect(split.skeletonBytes, isNotEmpty);
        expect(split.refsBytes, isNotEmpty);

        final merged = ZucchiniRunner.mergeBytes(
          split.skeletonBytes!,
          split.refsBytes!,
        );
        expect(
          merged.success,
          isTrue,
          reason: '$label merge failed: ${merged.errorMessage}',
        );
        expect(_sha256Hex(merged.outputBytes!), equals(_sha256Hex(bin)));
      }

      // Verify skeleton chunk reuse under FastCDC C8K leaps from ~0% raw to > 75%!
      const c8k = FastCdcConfig.c8k;
      for (final (label, v1, v2) in [
        ('Non-GC Wasm', nonGcV1, nonGcV2),
        ('Dart WasmGC', gcV1, gcV2),
      ]) {
        final s1 = ZucchiniRunner.splitBytes(v1).skeletonBytes!;
        final s2 = ZucchiniRunner.splitBytes(v2).skeletonBytes!;
        final chunks1 = {
          for (final (a, b) in FastCDC.computeBoundaries(
            s1,
            minSize: c8k.minSize,
            avgSize: c8k.avgSize,
            maxSize: c8k.maxSize,
            maskS: c8k.maskS,
            maskL: c8k.maskL,
          ))
            _sha256Hex(Uint8List.sublistView(s1, a, b + 1)),
        };
        var sharedBytes = 0;
        for (final (a, b) in FastCDC.computeBoundaries(
          s2,
          minSize: c8k.minSize,
          avgSize: c8k.avgSize,
          maxSize: c8k.maxSize,
          maskS: c8k.maskS,
          maskL: c8k.maskL,
        )) {
          final slice = Uint8List.sublistView(s2, a, b + 1);
          if (chunks1.contains(_sha256Hex(slice))) {
            sharedBytes += slice.length;
          }
        }
        expect(
          sharedBytes / s2.length,
          greaterThan(0.75),
          reason: '$label skeleton reuse should exceed 75%',
        );
      }
    });
  });

  group('End-to-End CI Build -> PackServer HTTP/2 -> Zero-CAS Upgrade', () {
    test('upgrades top-level AND .zip-archived WasmGC + non-GC Wasm bit-identically with normalized_cdc', () async {
      final v1NonGc = buildSyntheticNonGcWasm(insertedFuncs: 0, rodataShift: 0);
      final v2NonGc = buildSyntheticNonGcWasm(
        insertedFuncs: 3,
        rodataShift: 256,
      );
      final v1Gc = buildSyntheticDartWasmGc(insertedClasses: 0);
      final v2Gc = buildSyntheticDartWasmGc(insertedClasses: 2);

      final sdkV1 = Directory(p.join(tempDir.path, 'sdk_v1'))..createSync();
      final sdkV2 = Directory(p.join(tempDir.path, 'sdk_v2'))..createSync();

      for (final (dir, nonGc, gc) in [
        (sdkV1, v1NonGc, v1Gc),
        (sdkV2, v2NonGc, v2Gc),
      ]) {
        File(p.join(dir.path, 'web', 'canvaskit.wasm'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(nonGc);
        File(p.join(dir.path, 'devtools', 'main.dart.wasm'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(gc);
        final bundleZip = ArchiveUtil.createDeterministicZip([
          ArchiveEntry(name: 'skwasm.wasm', data: nonGc),
          ArchiveEntry(name: 'app.dart.wasm', data: gc),
        ]);
        File(p.join(dir.path, 'cache', 'web_bundle.zip'))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(bundleZip);
      }

      final casDir = Directory(p.join(tempDir.path, 'cas'))..createSync();
      final servedDir = Directory(p.join(tempDir.path, 'served'))..createSync();
      final server = PackServer(rootDir: servedDir, requestedPort: 0);
      await server.start();
      try {
        final builder = CiManifestBuilder(
          casPool: CasPool(casDir),
          cdnBaseUrl: server.url.toString(),
          profile: ProjectProfile.pachunk,
          compression: CompressionLevel.balanced,
          fastCdcConfig: FastCdcConfig.c8k,
        );

        final buildV1 = await builder.buildManifest(
          sourceDir: sdkV1,
          version: '1.0.0',
          outputDbPath: p.join(servedDir.path, 'manifest_1.0.0.fb.zst'),
          outputPackPath: p.join(servedDir.path, '1.0.0.pack'),
        );
        final buildV2 = await builder.buildManifest(
          sourceDir: sdkV2,
          version: '1.1.0',
          outputDbPath: p.join(servedDir.path, 'manifest_1.1.0.fb.zst'),
          outputPackPath: p.join(servedDir.path, '1.1.0.pack'),
        );

        // Both top-level .wasm artifacts MUST route through normalized_cdc!
        final ckArt = buildV2.manifest.artifacts.firstWhere(
          (a) => a.path == 'web/canvaskit.wasm',
        );
        final dtArt = buildV2.manifest.artifacts.firstWhere(
          (a) => a.path == 'devtools/main.dart.wasm',
        );
        expect(ckArt.routingType, equals('normalized_cdc'));
        expect(ckArt.normalization?.engine, equals('zucchini-wasm'));
        expect(dtArt.routingType, equals('normalized_cdc'));
        expect(dtArt.normalization?.engine, equals('zucchini-wasmgc'));

        // ManifestDiffer handles normalized Wasm & WasmGC cleanly
        await ManifestDiffer.diffDirectories(
          sdkV1,
          sdkV2,
          fastCdcConfig: FastCdcConfig.c8k,
        );

        final installDir = Directory(p.join(tempDir.path, 'client_install'))
          ..createSync();
        await for (final entity in sdkV1.list(recursive: true)) {
          final rel = p.relative(entity.path, from: sdkV1.path);
          final dst = p.join(installDir.path, rel);
          if (entity is Directory) {
            Directory(dst).createSync(recursive: true);
          } else if (entity is File) {
            File(dst)
              ..parent.createSync(recursive: true)
              ..writeAsBytesSync(entity.readAsBytesSync());
          }
        }

        final result = await ZeroCasEngine().upgrade(
          targetDir: installDir,
          sourceManifest: buildV1.manifest,
          targetManifest: buildV2.manifest,
          serverUrl: server.url,
          profile: ProjectProfile.pachunk,
        );
        expect(result.isSuccess, isTrue, reason: '${result.errors}');

        // Verify 100% bit-for-bit SHA-256 identity across ALL reconstructed .wasm files!
        expect(
          _sha256Hex(
            File(p.join(installDir.path, 'web', 'canvaskit.wasm'))
                .readAsBytesSync(),
          ),
          equals(_sha256Hex(v2NonGc)),
        );
        expect(
          _sha256Hex(
            File(p.join(installDir.path, 'devtools', 'main.dart.wasm'))
                .readAsBytesSync(),
          ),
          equals(_sha256Hex(v2Gc)),
        );
        expect(
          _sha256Hex(
            File(p.join(installDir.path, 'cache', 'web_bundle.zip'))
                .readAsBytesSync(),
          ),
          equals(
            _sha256Hex(
              File(p.join(sdkV2.path, 'cache', 'web_bundle.zip'))
                  .readAsBytesSync(),
            ),
          ),
        );
      } finally {
        await server.stop();
      }
    });

    test('compiles REAL dart2wasm (-O2 WasmGC) v1 -> v2 apps and upgrades bit-identically with lower wire delta than raw CDC', () async {
      String buildDartAppSource({required bool v2}) {
        final buf = StringBuffer('''
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

abstract class WidgetNode {
  const WidgetNode();
  int tagHash();
  Uint8List render(int depth, Map<String, Object?> ctx);
}

class HeaderTitleNode extends WidgetNode {
  final String heading;
  const HeaderTitleNode(this.heading);
  @override
  int tagHash() => heading.length * 97 + 13;
  @override
  Uint8List render(int depth, Map<String, Object?> ctx) =>
      Uint8List.fromList(utf8.encode('h1(\$heading,\$depth)'));
}
''');
        if (v2) {
          buf.writeln('''
class InsertedBanner extends WidgetNode {
  final String title;
  final int revision;
  const InsertedBanner(this.title, this.revision);
  @override
  int tagHash() => title.length * 31 + revision;
  @override
  Uint8List render(int depth, Map<String, Object?> ctx) =>
      Uint8List.fromList(utf8.encode('banner(\$title,\$revision,\$depth,\${ctx.length})'));
}
''');
        }
        for (var c = 0; c < 220; c++) {
          buf.writeln('''
class PanelWidget$c extends WidgetNode {
  final String label;
  final int seed;
  final WidgetNode? child;
  const PanelWidget$c(this.label, this.seed, [this.child]);
  @override
  int tagHash() => (seed ^ ${c * 131 + 17}) + (child?.tagHash() ?? $c);
  @override
  Uint8List render(int depth, Map<String, Object?> ctx) {
    final inner = child?.render(depth + 1, ctx) ?? Uint8List.fromList(const <int>[1, 2, 3, 4]);
    var acc = tagHash() ^ depth;
    final out = Uint8List(inner.length + 16);
    for (var i = 0; i < inner.length; i++) {
      acc = ((acc * 1103515245) + 12345 + inner[i]) & 0x7fffffff;
      out[i] = (acc >> 16) ^ inner[i];
    }
    final meta = utf8.encode('\$label:\${math.max(seed, depth)}:\$acc:\${ctx['mode']}');
    for (var j = 0; j < 16; j++) {
      out[inner.length + j] = meta[j % meta.length];
    }
    return out;
  }
}
''');
        }
        buf.writeln('const List<WidgetNode> kTree = <WidgetNode>[');
        if (v2) {
          buf.writeln("  InsertedBanner('hotfix_v2_header_banner', 2026),");
        }
        buf.writeln("  HeaderTitleNode('app_shell_root'),");
        for (var c = 0; c < 220; c++) {
          final prev = c == 0
              ? "HeaderTitleNode('leaf_header')"
              : "PanelWidget${c - 1}('sub_component_${c - 1}', ${c * 7 + 3})";
          buf.writeln(
            "  PanelWidget$c('panel_surface_widget_$c', ${c * 17 + 5}, $prev),",
          );
        }
        buf.writeln('];');
        buf.writeln('''
void main(List<String> args) {
  final ctx = <String, Object?>{'argc': args.length, 'mode': 'release'};
  final digest = <String, int>{};
  for (var i = 0; i < kTree.length; i++) {
    final bytes = kTree[i].render(i & 7, ctx);
    digest['node_\$i'] = bytes.fold<int>(0, (a, b) => (a * 33 + b) & 0xffffff);
  }
  print(jsonEncode(digest));
}
''');
        return buf.toString();
      }

      final srcDir = Directory(p.join(tempDir.path, 'dart2wasm_src'))
        ..createSync();
      final v1Src = File(p.join(srcDir.path, 'app_v1.dart'))
        ..writeAsStringSync(buildDartAppSource(v2: false));
      final v2Src = File(p.join(srcDir.path, 'app_v2.dart'))
        ..writeAsStringSync(buildDartAppSource(v2: true));
      final v1WasmFile = File(p.join(srcDir.path, 'app_v1.wasm'));
      final v2WasmFile = File(p.join(srcDir.path, 'app_v2.wasm'));

      for (final (src, out) in [(v1Src, v1WasmFile), (v2Src, v2WasmFile)]) {
        final proc = await Process.run(Platform.resolvedExecutable, [
          'compile',
          'wasm',
          '-O2',
          src.path,
          '-o',
          out.path,
        ]);
        expect(
          proc.exitCode,
          equals(0),
          reason: 'dart compile wasm failed:\n${proc.stdout}\n${proc.stderr}',
        );
      }

      final v1Bytes = v1WasmFile.readAsBytesSync();
      final v2Bytes = v2WasmFile.readAsBytesSync();
      expect(hasWasmGcTypes(v1Bytes), isTrue);
      expect(hasWasmGcTypes(v2Bytes), isTrue);

      Future<(int wireBytes, int packBytes, int dlChunks, int totalChunks)>
      runUpgradePipeline({
        required String fileName,
        required Uint8List srcBytes,
        required Uint8List dstBytes,
      }) async {
        final subDir = Directory(p.join(tempDir.path, 'pipe_$fileName'))
          ..createSync();
        final sdkV1 = Directory(p.join(subDir.path, 'v1'))..createSync();
        final sdkV2 = Directory(p.join(subDir.path, 'v2'))..createSync();
        File(p.join(sdkV1.path, fileName)).writeAsBytesSync(srcBytes);
        File(p.join(sdkV2.path, fileName)).writeAsBytesSync(dstBytes);

        final casDir = Directory(p.join(subDir.path, 'cas'))..createSync();
        final servedDir = Directory(p.join(subDir.path, 'served'))
          ..createSync();
        final server = PackServer(rootDir: servedDir, requestedPort: 0);
        await server.start();
        try {
          final builder = CiManifestBuilder(
            casPool: CasPool(casDir),
            cdnBaseUrl: server.url.toString(),
            profile: ProjectProfile.pachunk,
            compression: CompressionLevel.balanced,
            fastCdcConfig: FastCdcConfig.c8k,
          );
          final b1 = await builder.buildManifest(
            sourceDir: sdkV1,
            version: '1.0.0',
            outputDbPath: p.join(servedDir.path, 'manifest_1.0.0.fb.zst'),
            outputPackPath: p.join(servedDir.path, '1.0.0.pack'),
          );
          final b2 = await builder.buildManifest(
            sourceDir: sdkV2,
            version: '1.0.1',
            outputDbPath: p.join(servedDir.path, 'manifest_1.0.1.fb.zst'),
            outputPackPath: p.join(servedDir.path, '1.0.1.pack'),
          );
          final art = b2.manifest.artifacts.singleWhere(
            (a) => a.path == fileName,
          );
          if (fileName.endsWith('.wasm')) {
            expect(art.routingType, equals('normalized_cdc'));
            expect(art.normalization?.engine, equals('zucchini-wasmgc'));
          } else {
            expect(art.routingType, equals('cdc'));
          }

          final installDir = Directory(p.join(subDir.path, 'install'))
            ..createSync();
          File(p.join(installDir.path, fileName)).writeAsBytesSync(srcBytes);

          final downloader = PackDownloader();
          try {
            final res = await ZeroCasEngine().upgrade(
              targetDir: installDir,
              sourceManifest: b1.manifest,
              targetManifest: b2.manifest,
              serverUrl: server.url,
              packDownloader: downloader,
              profile: ProjectProfile.pachunk,
            );
            expect(res.isSuccess, isTrue, reason: '${res.errors}');
            expect(
              _sha256Hex(
                File(p.join(installDir.path, fileName)).readAsBytesSync(),
              ),
              equals(_sha256Hex(dstBytes)),
            );
            final packSize = File(p.join(servedDir.path, '1.0.1.pack'))
                .lengthSync();
            return (
              server.bytesServed,
              packSize,
              res.downloadedChunks,
              art.chunks!.length,
            );
          } finally {
            downloader.close();
          }
        } finally {
          await server.stop();
        }
      }

      final (
        normWire,
        normPack,
        normDlChunks,
        normTotalChunks,
      ) = await runUpgradePipeline(
        fileName: 'app.wasm',
        srcBytes: v1Bytes,
        dstBytes: v2Bytes,
      );
      // Prepend a constant 1-byte non-Wasm header (`0xFF`) so the control arm
      // bypasses Wasm magic sniffing and routes through raw `cdc` over the
      // exact same FastCDC + Zstd + PackServer + ZeroCasEngine stack.
      final (
        rawWire,
        rawPack,
        rawDlChunks,
        rawTotalChunks,
      ) = await runUpgradePipeline(
        fileName: 'app.raw_bin',
        srcBytes: Uint8List.fromList([0xFF, ...v1Bytes]),
        dstBytes: Uint8List.fromList([0xFF, ...v2Bytes]),
      );
      // ignore: avoid_print
      print(
        'REAL dart2wasm -O2 WasmGC (${v1Bytes.length} -> ${v2Bytes.length} B): '
        'CA-WasmZucchini wire=$normWire B ($normDlChunks/$normTotalChunks chunks, pack=$normPack B) '
        'vs Raw FastCDC wire=$rawWire B ($rawDlChunks/$rawTotalChunks chunks, pack=$rawPack B)',
      );

      expect(
        normDlChunks,
        lessThan(normTotalChunks ~/ 2),
        reason:
            'CA-WasmZucchini should reuse >50% of skeleton chunks on real dart2wasm -O2 '
            '(got $normDlChunks / $normTotalChunks downloaded; raw=$rawDlChunks / $rawTotalChunks)',
      );
      expect(
        normWire,
        lessThan(rawWire),
        reason:
            'CA-WasmZucchini wire ($normWire B, pack=$normPack B) must beat '
            'raw FastCDC wire ($rawWire B, pack=$rawPack B) on real dart2wasm -O2!',
      );
    });

    test('hasWasmGcTypes detects shorthand abstract WasmGC refs (structref/arrayref/i31ref/anyref) and rejects 5-byte ULEB overflow', () {
      for (final vt in const [0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x71]) {
        final mod = Uint8List.fromList([
          0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
          0x01, 0x05, // Section 1 (Type), len 5
          0x01, 0x60, 0x01, vt, 0x00, // 1 func type (vt) -> ()
        ]);
        expect(
          hasWasmGcTypes(mod),
          isTrue,
          reason:
              'abstract WasmGC ref 0x${vt.toRadixString(16)} must be detected',
        );
      }

      // 5-byte ULEB with high bits set in 5th byte ((b & 0xF0) != 0) must return false cleanly
      final badUleb = Uint8List.fromList([
        0x00,
        0x61,
        0x73,
        0x6D,
        0x01,
        0x00,
        0x00,
        0x00,
        0x01,
        0x80,
        0x80,
        0x80,
        0x80,
        0x10,
      ]);
      expect(hasWasmGcTypes(badUleb), isFalse);
    });
  });
}
