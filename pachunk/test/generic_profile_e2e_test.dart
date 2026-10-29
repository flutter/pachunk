// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_yaml/checked_yaml.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/manifest_model.dart';

/// Constructs a synthetic valid 64-bit x86_64 ELF binary with `.text` relative
/// calls (`0xE8`) so Zucchini's ELF disassembler extracts reference tables.
Uint8List _buildSyntheticElf64X64({
  required int versionSeed,
  int size = 40960,
}) {
  final bytes = Uint8List(size);
  final bd = ByteData.sublistView(bytes);

  // ELF Magic: 0x7F 'E' 'L' 'F'
  bytes[0] = 0x7F;
  bytes[1] = 0x45;
  bytes[2] = 0x4C;
  bytes[3] = 0x46;
  bytes[4] = 2; // EI_CLASS = ELFCLASS64
  bytes[5] = 1; // EI_DATA = ELFDATA2LSB
  bytes[6] = 1; // EI_VERSION = EV_CURRENT

  bd.setUint16(16, 2, Endian.little); // e_type = ET_EXEC
  bd.setUint16(18, 62, Endian.little); // e_machine = EM_X86_64
  bd.setUint32(20, 1, Endian.little); // e_version = EV_CURRENT
  bd.setUint64(24, 0x401000, Endian.little); // e_entry
  bd.setUint64(32, 64, Endian.little); // e_phoff
  bd.setUint64(40, 256, Endian.little); // e_shoff
  bd.setUint16(52, 64, Endian.little); // e_ehsize
  bd.setUint16(54, 56, Endian.little); // e_phentsize
  bd.setUint16(56, 1, Endian.little); // e_phnum
  bd.setUint16(58, 64, Endian.little); // e_shentsize
  bd.setUint16(60, 3, Endian.little); // e_shnum
  bd.setUint16(62, 2, Endian.little); // e_shstrndx

  // Program header 0: PT_LOAD covering the whole file
  bd.setUint32(64, 1, Endian.little); // p_type = PT_LOAD
  bd.setUint32(68, 5, Endian.little); // p_flags = PF_R | PF_X
  bd.setUint64(72, 0, Endian.little); // p_offset
  bd.setUint64(80, 0x400000, Endian.little); // p_vaddr
  bd.setUint64(88, 0x400000, Endian.little); // p_paddr
  bd.setUint64(96, size, Endian.little); // p_filesz
  bd.setUint64(104, size, Endian.little); // p_memsz
  bd.setUint64(112, 0x1000, Endian.little); // p_align

  // Section header string table at offset 512: "\0.text\0.shstrtab\0"
  const shstrtabOffset = 512;
  final shstrtabBytes = ascii.encode('\x00.text\x00.shstrtab\x00');
  bytes.setRange(
    shstrtabOffset,
    shstrtabOffset + shstrtabBytes.length,
    shstrtabBytes,
  );

  // Section header 0: SHT_NULL at 256 (already zero)
  // Section header 1: .text at 256 + 64 = 320
  const textOffset = 1024;
  final textSize = size - textOffset;
  bd.setUint32(320 + 0, 1, Endian.little); // sh_name -> ".text"
  bd.setUint32(320 + 4, 1, Endian.little); // sh_type = SHT_PROGBITS
  bd.setUint64(
    320 + 8,
    6,
    Endian.little,
  ); // sh_flags = SHF_ALLOC | SHF_EXECINSTR
  bd.setUint64(320 + 16, 0x400000 + textOffset, Endian.little); // sh_addr
  bd.setUint64(320 + 24, textOffset, Endian.little); // sh_offset
  bd.setUint64(320 + 32, textSize, Endian.little); // sh_size
  bd.setUint64(320 + 48, 16, Endian.little); // sh_addralign

  // Section header 2: .shstrtab at 256 + 128 = 384
  bd.setUint32(384 + 0, 7, Endian.little); // sh_name -> ".shstrtab"
  bd.setUint32(384 + 4, 3, Endian.little); // sh_type = SHT_STRTAB
  bd.setUint64(384 + 24, shstrtabOffset, Endian.little); // sh_offset
  bd.setUint64(384 + 32, shstrtabBytes.length, Endian.little); // sh_size
  bd.setUint64(384 + 48, 1, Endian.little); // sh_addralign

  // Fill .text with deterministic instruction-like pattern + E8 rel32 calls
  for (int i = textOffset; i < size - 16; i += 16) {
    bytes[i] = 0x55; // push rbp
    bytes[i + 1] = 0x48;
    bytes[i + 2] = 0x89;
    bytes[i + 3] = 0xE5; // mov rbp, rsp
    bytes[i + 4] = 0xE8; // call rel32
    final targetDisp = ((versionSeed * 16) + 256) - (i - textOffset);
    bd.setInt32(i + 5, targetDisp, Endian.little);
    bytes[i + 9] = 0x90; // nop
    bytes[i + 10] =
        (i & 0xFF) ^ (versionSeed == 2 && i > size - 2048 ? 0x5A : 0);
    bytes[i + 15] = 0xC3; // ret
  }

  return bytes;
}

Uint8List _buildJarArchive(Map<String, List<int>> entries) {
  final archiveEntries = <ArchiveEntry>[
    for (final entry in entries.entries)
      ArchiveEntry(name: entry.key, data: Uint8List.fromList(entry.value)),
  ];
  return ArchiveUtil.createDeterministicZip(archiveEntries);
}

void main() {
  group('GenericProjectProfile & Core Layer Separation', () {
    test('Core engine files contain zero hardcoded Flutter paths or artifact names', () {
      final coreFiles = [
        'lib/common/project_profile.dart',
        'lib/tri_path_dispatcher.dart',
        'lib/common/component_filter.dart',
        'lib/common/off_heap_arena.dart',
        'lib/common/worker_pool.dart',
        'lib/common/ingest_worker_pool.dart',
        'lib/common/assemble_worker_pool.dart',
        'lib/common/index_worker_pool.dart',
      ];
      final forbiddenTokens = [
        'bin/cache',
        'flutter_tools',
        'fluttermacos',
        'flutter_web_sdk',
        'flutter.jar',
        'flutter_patched_sdk',
        'update_engine_version',
      ];

      for (final relPath in coreFiles) {
        final file = File(relPath).existsSync()
            ? File(relPath)
            : File(p.join('pachunk', relPath));
        expect(
          file.existsSync(),
          isTrue,
          reason: 'Expected core file $relPath to exist',
        );
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i].trim();
          // Skip comments and docstrings when checking code tokens
          if (line.startsWith('//')) continue;
          final lower = line.toLowerCase();
          for (final forbidden in forbiddenTokens) {
            expect(
              lower.contains(forbidden),
              isFalse,
              reason:
                  'Core file $relPath:${i + 1} must not contain Flutter-specific token "$forbidden": $line',
            );
          }
        }
      }
    });

    test('ConventionArtifactClassifier classifies generic host/arch/component/ABI conventions and magic headers', () {
      const classifier = ConventionArtifactClassifier();

      // 1. Top-level <host>-<arch> directory convention
      final linuxBin = classifier.classifyArtifact('linux-x64/bin/acme_cli');
      expect(linuxBin.component, equals('universal'));
      expect(linuxBin.hostOs, equals('linux'));
      expect(linuxBin.hostArch, equals('x64'));
      expect(linuxBin.targetAbi, equals('any'));
      expect(linuxBin.isDebugSymbol, isFalse);

      final macLib = classifier.classifyArtifact(
        'macos-arm64/lib/libengine.dylib',
      );
      expect(macLib.component, equals('universal'));
      expect(macLib.hostOs, equals('macos'));
      expect(macLib.hostArch, equals('arm64'));

      // 2. Explicit hosts/<host>-<arch> and components/<comp> conventions
      final winHost = classifier.classifyArtifact(
        'hosts/windows-x64/tools/shader_compiler.exe',
      );
      expect(winHost.hostOs, equals('windows'));
      expect(winHost.hostArch, equals('x64'));
      expect(winHost.component, equals('universal'));

      final webComp = classifier.classifyArtifact(
        'components/web/canvaskit.wasm',
      );
      expect(webComp.component, equals('web'));
      expect(webComp.hostOs, equals('any'));
      expect(webComp.hostArch, equals('any'));

      // 3. Target ABI directory conventions
      final androidAbi = classifier.classifyArtifact(
        'components/android/arm64-v8a/libruntime.so',
      );
      expect(androidAbi.component, equals('android'));
      expect(androidAbi.targetAbi, equals('arm64'));

      // 4. Debug symbols
      final pdbSym = classifier.classifyArtifact('windows-x64/bin/runtime.pdb');
      expect(pdbSym.isDebugSymbol, isTrue);
      expect(
        classifier.classifyRoutingType('windows-x64/bin/runtime.pdb'),
        equals(RoutingType.blob),
      );

      final dsymSym = classifier.classifyArtifact(
        'macos-arm64/App.framework.dSYM/Contents/Resources/DWARF/App',
      );
      expect(dsymSym.isDebugSymbol, isTrue);

      // 5. Magic-byte routing for extensionless ELF binaries
      final elfBytes = _buildSyntheticElf64X64(versionSeed: 1, size: 4096);
      expect(
        classifier.classifyRoutingType(
          'linux-x64/bin/acme_compiler',
          headerBytes: elfBytes,
        ),
        equals(RoutingType.normalizedCdc),
      );

      // Without magic bytes, an unknown extensionless file defaults to cdc
      expect(
        classifier.classifyRoutingType('linux-x64/bin/README_NO_EXT'),
        equals(RoutingType.cdc),
      );
    });

    test('ProjectProfile.detectForDirectory distinguishes Flutter and Pachunk directories', () {
      final tempDir = Directory.systemTemp.createTempSync(
        'profile_detect_test_',
      );
      try {
        final pachunkDir = Directory(p.join(tempDir.path, 'pachunk_project'))
          ..createSync(recursive: true);
        File(p.join(pachunkDir.path, 'linux-x64/bin/tool'))
            .createSync(recursive: true);
        expect(
          ProjectProfile.detectForDirectory(pachunkDir).id,
          equals('pachunk'),
        );
        expect(ProjectProfile.pachunk.id, equals('pachunk'));
        expect(ProjectProfile.byId('pachunk').id, equals('pachunk'));

        final flutterDir = Directory(p.join(tempDir.path, 'flutter_project'))
          ..createSync(recursive: true);
        Directory(p.join(flutterDir.path, 'packages/flutter_tools'))
            .createSync(recursive: true);
        expect(
          ProjectProfile.detectForDirectory(flutterDir).id,
          equals('flutter'),
        );
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('PathFilter supports gitignore-style exclude-by-default globs, regexes, ! re-inclusion, and Flutter .git / dev/ defaults', () async {
      // 1. Glob + ! negation + regex rules
      final filter = PathFilter.fromCliPatterns([
        '.git/**',
        'dev/**',
        '!dev/.dartignore',
        'packages/**/{.gradle,build}/**',
        r're:^secret_.*\.key$',
        r'/^logs\/.*\.log$/',
      ]);

      expect(filter.isAllowed('.git/config'), isFalse);
      expect(filter.isAllowed('.git', isDirectory: true), isFalse);
      expect(filter.isAllowed('dev/benchmarks/test.dart'), isFalse);
      expect(filter.isAllowed('dev/.dartignore'), isTrue);
      expect(filter.isAllowed('packages/flutter_tools/build/out.jar'), isFalse);
      expect(
        filter.isAllowed('packages/flutter_tools/.gradle/cache.bin'),
        isFalse,
      );
      expect(filter.isAllowed('packages/flutter_tools/lib/main.dart'), isTrue);
      expect(filter.isAllowed('secret_prod.key'), isFalse);
      expect(filter.isAllowed('public_prod.key'), isTrue);
      expect(filter.isAllowed('logs/server.log'), isFalse);
      expect(filter.isAllowed('README.md'), isTrue);

      // 2. FlutterIngestHooks default filter ignores .git and dev/ (except dev/.dartignore)
      final flutterHooks = ProjectProfile.flutter.ingestHooks;
      expect(
        flutterHooks.isPathAllowed('.git/HEAD', trim: false, stripCache: false),
        isFalse,
      );
      expect(
        flutterHooks.isPathAllowed(
          'dev/bots/test.dart',
          trim: false,
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        flutterHooks.isPathAllowed(
          'dev/.dartignore',
          trim: false,
          stripCache: false,
        ),
        isTrue,
      );
      expect(
        flutterHooks.isPathAllowed(
          'packages/flutter/lib/material.dart',
          trim: false,
          stripCache: false,
        ),
        isTrue,
      );

      // 3. E2E Ingest + Zero-CAS Upgrade with custom --filter
      final tempDir = Directory.systemTemp.createTempSync('path_filter_e2e_');
      try {
        final srcDir = Directory(p.join(tempDir.path, 'src'))
          ..createSync(recursive: true);
        File(p.join(srcDir.path, 'bin/app'))
          ..createSync(recursive: true)
          ..writeAsStringSync('app-binary-v1');
        File(p.join(srcDir.path, 'dev/internal_tool.sh'))
          ..createSync(recursive: true)
          ..writeAsStringSync('should-be-filtered');
        File(p.join(srcDir.path, 'dev/.dartignore'))
          ..createSync(recursive: true)
          ..writeAsStringSync('');
        File(p.join(srcDir.path, 'docs/notes.bak'))
          ..createSync(recursive: true)
          ..writeAsStringSync('backup-file');

        final customFilter = PathFilter.fromCliPatterns([
          'dev/**',
          '!dev/.dartignore',
          r're:.*\.bak$',
        ]);

        final casPool = CasPool(Directory(p.join(tempDir.path, 'cas')));
        final builder = CiManifestBuilder(
          casPool: casPool,
          profile: ProjectProfile.pachunk,
          pathFilter: customFilter,
        );
        final packFile = File(p.join(tempDir.path, '1.0.0.pack'));
        final buildRes = await builder.buildManifest(
          sourceDir: srcDir,
          version: '1.0.0',
          outputDbPath: p.join(tempDir.path, 'manifest_1.0.0.fb.zst'),
          outputPackPath: packFile.path,
          profile: ProjectProfile.pachunk,
          filter: customFilter,
        );

        final paths = buildRes.manifest.artifacts.map((a) => a.path).toSet();
        expect(paths, contains('bin/app'));
        expect(paths, contains('dev/.dartignore'));
        expect(paths, isNot(contains('dev/internal_tool.sh')));
        expect(paths, isNot(contains('docs/notes.bak')));

        // Also verify Zero-CAS client --filter skips excluded manifest items AND preserves local ignored files on disk
        final installDir = Directory(p.join(tempDir.path, 'install'))
          ..createSync(recursive: true);
        File(p.join(installDir.path, 'local_custom/keep_me.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync('user-local-file');

        final clientFilter = ComponentFilter(
          components: const {'universal'},
          pathFilter: PathFilter.fromCliPatterns(['local_custom/**']),
        );
        final engine = ZeroCasEngine(profile: ProjectProfile.pachunk);
        final upgRes = await engine.upgrade(
          targetDir: installDir,
          targetManifest: buildRes.manifest,
          filter: clientFilter,
          localPackFile: packFile,
          profile: ProjectProfile.pachunk,
        );
        expect(upgRes.isSuccess, isTrue, reason: 'Errors: ${upgRes.errors}');
        expect(File(p.join(installDir.path, 'bin/app')).existsSync(), isTrue);
        expect(
          File(p.join(installDir.path, 'local_custom/keep_me.txt'))
              .existsSync(),
          isTrue,
          reason: 'Local files matching client --filter must be ignored/preserved during Zero-CAS cleanup',
        );
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('End-to-End Pachunk Profile: Ingest v1 & v2, Packfile Build, and In-Place Zero-CAS Upgrade with ComponentFilter', () async {
      final tempDir = Directory.systemTemp.createTempSync('generic_e2e_test_');
      try {
        final v1SrcDir = Directory(p.join(tempDir.path, 'src_v1'))
          ..createSync(recursive: true);
        final v2SrcDir = Directory(p.join(tempDir.path, 'src_v2'))
          ..createSync(recursive: true);

        // Populate v1.0.0 & v2.0.0 of a non-Flutter toolchain ("Acme SDK")
        void populateRelease(Directory root, {required int version}) {
          // 1. Universal files
          File(p.join(root.path, 'README.md'))
            ..createSync(recursive: true)
            ..writeAsStringSync(
              '# Acme SDK v$version.0.0\nShared documentation.\n${'Common documentation line.\n' * 400}',
            );
          File(p.join(root.path, 'config/settings.json'))
            ..createSync(recursive: true)
            ..writeAsStringSync(
              jsonEncode({
                'sdk': 'acme',
                'version': '$version.0.0',
                'features': ['fastcdc', 'zucchini', 'zero-cas'],
              }),
            );

          // 2. Extensionless Linux x64 ELF binary (routes via ELF magic bytes!)
          final elfBytes = _buildSyntheticElf64X64(versionSeed: version);
          File(p.join(root.path, 'linux-x64/bin/acme_compiler'))
            ..createSync(recursive: true)
            ..writeAsBytesSync(elfBytes);

          // 3. macOS arm64 binary (should be excluded when filtering for linux-x64)
          File(p.join(root.path, 'macos-arm64/bin/acme_compiler'))
            ..createSync(recursive: true)
            ..writeAsBytesSync(elfBytes);

          // 4. Web component JAR archive (unrolled into virtual member entries)
          final jarBytes = _buildJarArchive({
            'META-INF/MANIFEST.MF': utf8.encode(
              'Manifest-Version: 1.0\nImplementation-Version: $version.0.0\n',
            ),
            'acme/web/Runtime.class': List<int>.generate(
              16384,
              (i) => (i * 31) & 0xFF,
            ),
            'acme/web/Version.txt': utf8.encode('v$version.0.0'),
          });
          File(p.join(root.path, 'components/web/acme_web_runtime.jar'))
            ..createSync(recursive: true)
            ..writeAsBytesSync(jarBytes);
        }

        populateRelease(v1SrcDir, version: 1);
        populateRelease(v2SrcDir, version: 2);

        // Ingest both releases using ProjectProfile.pachunk
        final casPool = CasPool(Directory(p.join(tempDir.path, 'cas_pool')));
        final builder = CiManifestBuilder(
          casPool: casPool,
          profile: ProjectProfile.pachunk,
        );

        final packV1File = File(p.join(tempDir.path, '1.0.0.pack'));
        final packV2File = File(p.join(tempDir.path, '2.0.0.pack'));

        final buildV1 = await builder.buildManifest(
          sourceDir: v1SrcDir,
          version: '1.0.0',
          outputDbPath: p.join(tempDir.path, 'manifest_1.0.0.fb.zst'),
          outputPackPath: packV1File.path,
          profile: ProjectProfile.pachunk,
        );
        final manifestV1 = buildV1.manifest;

        final buildV2 = await builder.buildManifest(
          sourceDir: v2SrcDir,
          version: '2.0.0',
          outputDbPath: p.join(tempDir.path, 'manifest_2.0.0.fb.zst'),
          outputPackPath: packV2File.path,
          profile: ProjectProfile.pachunk,
        );
        final manifestV2 = buildV2.manifest;

        // Verify generic classification & magic-byte routing in manifest
        final compilerEntryV2 = manifestV2.artifacts.firstWhere(
          (f) => f.path == 'linux-x64/bin/acme_compiler',
        );
        expect(compilerEntryV2.route, equals(RoutingType.normalizedCdc));
        expect(
          compilerEntryV2.normalization?.engine,
          equals('zucchini-elf-x64'),
        );
        expect(compilerEntryV2.normalization?.refsHash, isNotEmpty);
        expect(compilerEntryV2.component, equals('universal'));
        expect(compilerEntryV2.hostOs, equals('linux'));
        expect(compilerEntryV2.hostArch, equals('x64'));

        final jarEntryV2 = manifestV2.artifacts.firstWhere(
          (f) => f.path == 'components/web/acme_web_runtime.jar',
        );
        expect(jarEntryV2.route, equals(RoutingType.archive));
        expect(jarEntryV2.component, equals('web'));
        final jarMembersV2 = manifestV2.artifacts
            .where(
              (f) =>
                  f.path.startsWith('components/web/acme_web_runtime.jar\x1F'),
            )
            .toList();
        expect(jarMembersV2.length, equals(3));

        // Filter: Linux x64 host + universal + linux + web (excludes macos-arm64)
        final filter = ComponentFilter(
          components: const {'universal', 'linux', 'web'},
          targetAbis: const {'any'},
          hostOs: 'linux',
          hostArch: 'x64',
        );

        final installDir = Directory(p.join(tempDir.path, 'installed_acme'));
        final engine = ZeroCasEngine(profile: ProjectProfile.pachunk);

        // Step 1: Initial install of v1.0.0
        final resV1 = await engine.upgrade(
          targetDir: installDir,
          targetManifest: manifestV1,
          filter: filter,
          localPackFile: packV1File,
          profile: ProjectProfile.pachunk,
        );
        expect(resV1.isSuccess, isTrue, reason: 'Errors: ${resV1.errors}');

        // Verify v1 files exist and macos-arm64 was excluded
        expect(
          File(p.join(installDir.path, 'linux-x64/bin/acme_compiler'))
              .existsSync(),
          isTrue,
        );
        expect(
          File(p.join(installDir.path, 'macos-arm64/bin/acme_compiler'))
              .existsSync(),
          isFalse,
        );
        expect(
          File(p.join(installDir.path, 'components/web/acme_web_runtime.jar'))
              .existsSync(),
          isTrue,
        );
        // Ensure no Flutter artifacts were synthesized
        expect(
          File(p.join(installDir.path, 'bin/cache/flutter_tools.snapshot'))
              .existsSync(),
          isFalse,
        );

        // Step 2: In-place upgrade from v1.0.0 -> v2.0.0 (even when sourceManifest is null!)
        final resV2 = await engine.upgrade(
          targetDir: installDir,
          targetManifest: manifestV2,
          sourceManifest: null,
          filter: filter,
          localPackFile: packV2File,
          profile: ProjectProfile.pachunk,
        );
        expect(resV2.isSuccess, isTrue, reason: 'Errors: ${resV2.errors}');
        expect(resV2.localSlicesUsed, greaterThan(0));

        // Verify bit-exact match of upgraded ELF binary and README/config
        final installedElf = File(
          p.join(installDir.path, 'linux-x64/bin/acme_compiler'),
        ).readAsBytesSync();
        final expectedElf = File(
          p.join(v2SrcDir.path, 'linux-x64/bin/acme_compiler'),
        ).readAsBytesSync();
        expect(installedElf, equals(expectedElf));

        final installedSettings = File(
          p.join(installDir.path, 'config/settings.json'),
        ).readAsStringSync();
        expect(installedSettings, contains('"2.0.0"'));
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Review edge cases: ELF e_machine engine labels, Wasm/Fat Mach-O vs Java .class magic, classifyArtifact segment isolation, staging deduplication, and ComponentFilter debug symbols', () async {
      const classifier = ConventionArtifactClassifier();

      // P1-1: ELF e_machine header field selects architecture-specific Zucchini engine on extensionless binaries
      final elfX64 = _buildSyntheticElf64X64(versionSeed: 1, size: 2048);
      expect(
        inferBinaryEngineName('bin/acme_compiler', elfX64),
        equals('zucchini-elf-x64'),
      );
      final elfArm64 = Uint8List.fromList(elfX64);
      ByteData.sublistView(elfArm64).setUint16(18, 183, Endian.little);
      expect(
        inferBinaryEngineName('bin/acme_compiler', elfArm64),
        equals('zucchini-elf-arm64'),
      );
      final elfArm32 = Uint8List.fromList(elfX64);
      ByteData.sublistView(elfArm32).setUint16(18, 40, Endian.little);
      expect(
        inferBinaryEngineName('bin/acme_compiler', elfArm32),
        equals('zucchini-elf-arm'),
      );

      // P2-2: Wasm magic ('\0asm', version 1) and Mach-O Fat (0xCAFEBABE + fat_arch) vs Java .class (0xCAFEBABE, major=55)
      final wasmBytes = Uint8List.fromList([
        0x00,
        0x61,
        0x73,
        0x6D,
        0x01,
        0x00,
        0x00,
        0x00,
      ]);
      // Wasm & WasmGC modules are recognized by both isWasmMagic and
      // hasBinaryExecutableMagic, routing through unified CA-WasmZucchini.
      expect(isWasmMagic(wasmBytes), isTrue);
      expect(hasBinaryExecutableMagic(wasmBytes), isTrue);

      final fatMachOBytes = Uint8List.fromList([
        0xCA, 0xFE, 0xBA, 0xBE, // FAT_MAGIC
        0x00, 0x00, 0x00, 0x02, // nfat_arch = 2
        0x01, 0x00, 0x00, 0x07, // CPU_TYPE_X86_64
        0x00, 0x00, 0x00, 0x03, // cpusubtype
        0x00, 0x00, 0x40, 0x00, // offset = 16384
        0x00, 0x01, 0x00, 0x00, // size = 65536
        0x00, 0x00, 0x00, 0x0E, // align = 14 (2^14)
      ]);
      expect(hasBinaryExecutableMagic(fatMachOBytes), isTrue);

      // Truncated 8-byte 0xCAFEBABE without fat_arch table must be rejected
      final truncatedCafebabe = Uint8List.fromList([
        0xCA,
        0xFE,
        0xBA,
        0xBE,
        0x00,
        0x00,
        0x00,
        0x02,
      ]);
      expect(hasBinaryExecutableMagic(truncatedCafebabe), isFalse);

      final javaClassBytes = Uint8List.fromList([
        0xCA, 0xFE, 0xBA, 0xBE, // Java .class magic
        0x00, 0x00, 0x00, 55, // major_version = 55 (Java 11)
        0x00, 0x10, 0x0A, 0x00,
        0x01, 0x00, 0x02, 0x07,
        0x00, 0x03, 0x07, 0x00,
        0x04, 0x01, 0x00, 0x06,
        0x3C, 0x69, 0x6E, 0x69,
      ]);
      expect(hasBinaryExecutableMagic(javaClassBytes), isFalse);

      // P1-4: Explicit components/<name> is not overwritten by nested web/android directory segments,
      // filename segments do not trigger directory platform heuristics, and 'harmony' does not match 'arm'
      final explicitComp = classifier.classifyArtifact(
        'components/my_engine/web/asset.json',
      );
      expect(explicitComp.component, equals('my_engine'));

      final filenameAndroid = classifier.classifyArtifact(
        'bin/android_helper.sh',
      );
      expect(filenameAndroid.component, equals('universal'));

      final harmonyDir = classifier.classifyArtifact(
        'android-harmony/libfoo.so',
      );
      expect(harmonyDir.component, equals('android'));
      expect(harmonyDir.targetAbi, equals('any'));

      final archiveChild = classifier.classifyArtifact(
        'linux-x64/bundle.jar\x1Fmeta/info.txt',
      );
      expect(archiveChild.hostOs, equals('linux'));
      expect(archiveChild.hostArch, equals('x64'));

      // P1-3: PachunkIngestHooks deduplicates root targetPath when multi-host staging exists
      final tempDir = Directory.systemTemp.createTempSync(
        'staging_dedup_test_',
      );
      try {
        final fRoot = File(p.join(tempDir.path, 'bin/tool'))
          ..createSync(recursive: true)
          ..writeAsStringSync('root');
        final fLinux = File(p.join(tempDir.path, 'hosts/linux-x64/bin/tool'))
          ..createSync(recursive: true)
          ..writeAsStringSync('linux');
        final fMac = File(p.join(tempDir.path, 'hosts/macos-arm64/bin/tool'))
          ..createSync(recursive: true)
          ..writeAsStringSync('mac');

        final items = await const PachunkIngestHooks().prepareIngestItems(
          sourceDir: tempDir,
          scannedEntities: [fRoot, fLinux, fMac],
          version: '1.0.0',
          trim: false,
          stripCache: false,
          strategy: IngestStrategy.sealed,
          ensureSyntheticDir: () => tempDir,
        );
        expect(items.length, equals(2));
        expect(
          items.map((i) => (i.manifestRelPath, i.hostOs, i.hostArch)).toSet(),
          equals({
            ('bin/tool', 'linux', 'x64'),
            ('bin/tool', 'macos', 'arm64'),
          }),
        );
      } finally {
        tempDir.deleteSync(recursive: true);
      }

      // P1-5: ComponentFilter debug symbol filtering respects hostOs for generic PDBs and component boundaries
      final winPdbArtifact = ManifestArtifact(
        path: 'windows-x64/bin/app.pdb',
        routingType: 'blob',
        finalSize: 100,
        finalHash: 'h1',
        component: 'universal',
        hostOs: 'windows',
        hostArch: 'x64',
        isRequired: false,
        isDebugSymbol: true,
      );
      final winFilterWithPdbs = ComponentFilter(
        components: const {'universal'},
        hostOs: 'windows',
        hostArch: 'x64',
        includeDebugSymbols: false,
        includeWindowsPdbs: true,
      );
      final winFilterNoPdbs = winFilterWithPdbs.copyWith(
        includeWindowsPdbs: false,
      );
      expect(
        winFilterWithPdbs.matches(winPdbArtifact, classifier: classifier),
        isTrue,
      );
      expect(
        winFilterNoPdbs.matches(winPdbArtifact, classifier: classifier),
        isFalse,
      );

      final androidSymArtifact = ManifestArtifact(
        path: 'components/android/arm64-v8a/libapp.sym',
        routingType: 'blob',
        finalSize: 100,
        finalHash: 'h2',
        component: 'android',
        targetAbi: 'arm64',
        isRequired: false,
        isDebugSymbol: true,
      );
      final webOnlyFilterWithDebug = ComponentFilter(
        components: const {'universal', 'web'},
        hostOs: 'linux',
        hostArch: 'x64',
        includeDebugSymbols: true,
      );
      expect(
        webOnlyFilterWithDebug.matches(
          androidSymArtifact,
          classifier: classifier,
        ),
        isFalse,
      );
    });

    test('Declarative YamlProjectProfile E2E: custom .yaml profile with taxonomy_rules, text_patches, and multi-line run: | pre-ingest & post-sync commands', () async {
      final tempDir = Directory.systemTemp.createTempSync('yaml_profile_e2e_');
      try {
        final yamlFile = File(p.join(tempDir.path, 'nova_profile.yaml'));
        yamlFile.writeAsStringSync(r'''
id: nova
name: Nova Toolchain Declarative Profile

detection:
  root_markers: [packages/nova_cli, bin/nova]

paths:
  cache_roots: [bin/cache]
  internal_metadata_files: [.nova_cas]

routing:
  archive_extensions: [.zip, .jar]
  normalized_cdc_extensions: [.so, .dylib, .dll, .exe]
  normalized_cdc_ends_with: [/nova_vm]
  blob_extensions: [.pdb, .sym]
  detect_executable_magic: true

taxonomy_rules:
  - name: nova_web_bundle
    regex: '^bin/cache/web/'
    component: web
    sub_component: web_sdk

  - name: nova_universal
    match_all: true
    component: universal
    sub_component: core
    is_required: true

filters:
  ingest_default: ['.git/**']
  ingest_strip_cache: ['bin/cache/**']

trim_mutations:
  synthetic_empty_files: ['bin/cache/.nova_trimmed_stamp']
  text_patches:
    - path: 'bin/nova'
      replacements:
        - literal: 'NOVA_DEV_MODE=1'
          with: 'NOVA_DEV_MODE=0'
  pre_ingest_commands:
    - name: synthesize_nova_build_json
      when: {trim: true}
      outputs: ['bin/cache/nova_build.json']
      run: |
        cat <<EOF > "$SYNTHETIC_DIR/nova_build.json"
        {"sdk":"nova","version":"$VERSION","trimmed":true}
        EOF

generated_artifacts:
  - output_path: 'bin/cache/nova_cli.snapshot'
    preserve_across_cleanup: true
    invalidate_on_update_globs: ['packages/nova_cli/**', 'bin/cache/nova_build.json']
    required_input_path: 'bin/cache/nova_build.json'
    run: |
      cp "$TARGET_DIR/bin/cache/nova_build.json" "$OUTPUT_FILE.tmp"
      echo "// warmed-snapshot" >> "$OUTPUT_FILE.tmp"
      mv "$OUTPUT_FILE.tmp" "$OUTPUT_FILE"
''');

        final customProfile = ProjectProfile.byId(yamlFile.path);
        expect(customProfile.id, equals('nova'));
        expect(customProfile.sourcePath, equals(yamlFile.absolute.path));

        final srcDir = Directory(p.join(tempDir.path, 'nova_src'))
          ..createSync(recursive: true);
        File(p.join(srcDir.path, 'bin/nova'))
          ..createSync(recursive: true)
          ..writeAsStringSync('#!/usr/bin/env bash\nNOVA_DEV_MODE=1\n');
        File(p.join(srcDir.path, 'packages/nova_cli/main.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('void main() => print("nova v1");\n');
        File(p.join(srcDir.path, 'bin/cache/web/nova_web.js'))
          ..createSync(recursive: true)
          ..writeAsStringSync('console.log("nova web");\n');

        final casPool = CasPool(Directory(p.join(tempDir.path, 'cas')));
        final builder = CiManifestBuilder(
          casPool: casPool,
          profile: customProfile,
          trim: true,
        );
        final packFile = File(p.join(tempDir.path, '1.0.0.pack'));
        final buildRes = await builder.buildManifest(
          sourceDir: srcDir,
          version: '1.0.0',
          outputDbPath: p.join(tempDir.path, 'manifest_1.0.0.fb.zst'),
          outputPackPath: packFile.path,
          profile: customProfile,
          trim: true,
        );

        final artifactMap = {
          for (final a in buildRes.manifest.artifacts) a.path: a,
        };
        // Verify pre_ingest_commands synthesized bin/cache/nova_build.json
        expect(artifactMap.containsKey('bin/cache/nova_build.json'), isTrue);
        // Verify synthetic_empty_files synthesized bin/cache/.nova_trimmed_stamp
        expect(
          artifactMap.containsKey('bin/cache/.nova_trimmed_stamp'),
          isTrue,
        );
        // Verify taxonomy rule classified bin/cache/web/nova_web.js as 'web'
        expect(
          artifactMap['bin/cache/web/nova_web.js']?.component,
          equals('web'),
        );

        // Now run ZeroCasEngine.upgrade with customProfile
        final installDir = Directory(p.join(tempDir.path, 'nova_install'));
        final engine = ZeroCasEngine(profile: customProfile);
        final upgRes = await engine.upgrade(
          targetDir: installDir,
          targetManifest: buildRes.manifest,
          filter: const ComponentFilter(components: {'universal', 'web'}),
          localPackFile: packFile,
          profile: customProfile,
        );
        expect(upgRes.isSuccess, isTrue, reason: 'Errors: ${upgRes.errors}');

        // Verify text_patches mutated bin/nova in the reconstructed output
        final patchedNova = File(p.join(installDir.path, 'bin/nova'))
            .readAsStringSync();
        expect(patchedNova, contains('NOVA_DEV_MODE=0'));

        // Verify pre-ingest command output was reconstructed
        final buildJson = File(
          p.join(installDir.path, 'bin/cache/nova_build.json'),
        ).readAsStringSync();
        expect(buildJson, contains('"version":"1.0.0"'));

        // Verify post-sync generated_artifacts run: | command created bin/cache/nova_cli.snapshot
        final snapshotFile = File(
          p.join(installDir.path, 'bin/cache/nova_cli.snapshot'),
        );
        expect(snapshotFile.existsSync(), isTrue);
        expect(snapshotFile.readAsStringSync(), contains('warmed-snapshot'));
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('checked_yaml + json_serializable(createJsonSchema: true) validation & profile.schema.json parity', () {
      // 1. Unrecognized key in YAML throws ParsedYamlException with line/column span
      expect(
        () => YamlProfileSpec.fromYamlString('''
id: bad_profile
name: Bad Profile
unknown_top_level_key: true
''', sourceUrl: Uri.parse('file:///tmp/bad_profile.yaml')),
        throwsA(
          isA<ParsedYamlException>().having(
            (e) => e.formattedMessage,
            'formattedMessage',
            allOf(
              contains('Unrecognized keys: [unknown_top_level_key]'),
              contains('line 3'),
            ),
          ),
        ),
      );

      // 2. Invalid field type in YAML throws ParsedYamlException pointing to the offending value
      expect(
        () => YamlProfileSpec.fromYamlString('''
id: bad_type_profile
name: Bad Type Profile
routing:
  detect_executable_magic: "not_a_boolean"
''', sourceUrl: Uri.parse('file:///tmp/bad_type_profile.yaml')),
        throwsA(
          isA<ParsedYamlException>().having(
            (e) => e.formattedMessage,
            'formattedMessage',
            allOf(contains('detect_executable_magic'), contains('line 4')),
          ),
        ),
      );

      // 3. Verify YamlProfileSpec.jsonSchema is generated by @JsonSerializable(createJsonSchema: true)
      //    and matches profile.schema.json on disk byte-for-byte.
      final generatedSchema = YamlProfileSpec.jsonSchema;
      expect(
        generatedSchema[r'$schema'],
        equals('https://json-schema.org/draft/2020-12/schema'),
      );

      final schemaFile = File('lib/profiles/profile.schema.json').existsSync()
          ? File('lib/profiles/profile.schema.json')
          : File('pachunk/lib/profiles/profile.schema.json');
      expect(schemaFile.existsSync(), isTrue);
      final schemaJson =
          jsonDecode(schemaFile.readAsStringSync()) as Map<String, dynamic>;
      expect(schemaJson, equals(generatedSchema));

      final schemaProps = (schemaJson['properties'] as Map<String, dynamic>)
          .keys
          .toSet();
      final flutterYamlFile =
          File('lib/profiles/flutter/flutter_profile.yaml').existsSync()
          ? File('lib/profiles/flutter/flutter_profile.yaml')
          : File('pachunk/lib/profiles/flutter/flutter_profile.yaml');
      final flutterYamlContent = flutterYamlFile.readAsStringSync();
      expect(
        flutterYamlContent.startsWith(
          '# yaml-language-server: \$schema=../profile.schema.json',
        ),
        isTrue,
      );
      final flutterDoc = loadYaml(flutterYamlContent) as YamlMap;
      for (final key in flutterDoc.keys) {
        expect(
          schemaProps,
          contains(key.toString()),
          reason:
              'profile.schema.json must define top-level key "$key" used in flutter_profile.yaml',
        );
      }

      // Verify PACHUNK_* environment variables are documented in $defs from Dart /// doc comments
      final defs = schemaJson[r'$defs'] as Map<String, dynamic>;
      final trimMutationsProps =
          (defs['YamlTrimMutationsSection'] as Map)['properties'] as Map;
      final preIngestDesc =
          (trimMutationsProps['pre_ingest_commands'] as Map)['description']
              as String;
      expect(preIngestDesc, contains('PACHUNK_SOURCE_DIR'));
      expect(preIngestDesc, contains('PACHUNK_SYNTHETIC_DIR'));
      expect(preIngestDesc, contains('PACHUNK_VERSION'));
      expect(preIngestDesc, contains('PACHUNK_DART_EXECUTABLE'));

      final genArtifactsDesc =
          ((schemaJson['properties'] as Map)['generated_artifacts']
                  as Map)['description']
              as String;
      expect(genArtifactsDesc, contains('PACHUNK_TARGET_DIR'));
      expect(genArtifactsDesc, contains('PACHUNK_OUTPUT_PATH'));
    });

    test('YamlProfileSpec and YamlProjectProfile parse, resolve, and validate cdc_profile', () {
      // 1. Valid cdc_profile resolves correctly to FastCdcConfig
      for (final profileName in [
        't0',
        'c32k',
        'c24k',
        'c16k',
        'c12k',
        'c8k',
        'c4k',
        'c2k',
      ]) {
        final profile = YamlProjectProfile.fromYamlString('''
id: test_$profileName
name: Test $profileName
cdc_profile: $profileName
''');
        final expected = FastCdcConfig.namedProfiles[profileName]!;
        expect(profile.spec.cdcProfile, equals(profileName));
        expect(profile.spec.fastCdcConfig, equals(expected));
        expect(profile.defaultFastCdcConfig, equals(expected));
      }

      // 2. Omitted cdc_profile yields null
      final defaultProfile = YamlProjectProfile.fromYamlString('''
id: test_default
name: Test Default
''');
      expect(defaultProfile.spec.cdcProfile, isNull);
      expect(defaultProfile.spec.fastCdcConfig, isNull);
      expect(defaultProfile.defaultFastCdcConfig, isNull);

      // 3. ProjectProfile.flutter has cdc_profile: c8k in flutter_profile.yaml
      expect(
        ProjectProfile.flutter.defaultFastCdcConfig,
        equals(FastCdcConfig.c8k),
      );

      // 4. Invalid, empty, or non-string cdc_profile throws ParsedYamlException in fromYamlString
      for (final bad in [
        (
          'invalid_profile_name',
          'Unknown FastCDC profile "invalid_profile_name"',
        ),
        ('""', 'Unknown FastCDC profile ""'),
        ('123', 'Unsupported value for "cdc_profile"'),
      ]) {
        expect(
          () => YamlProjectProfile.fromYamlString('''
id: bad_cdc
name: Bad CDC Profile
cdc_profile: ${bad.$1}
''', sourcePath: '/tmp/bad_cdc.yaml'),
          throwsA(
            isA<ParsedYamlException>().having(
              (e) => e.formattedMessage,
              'formattedMessage',
              allOf(contains(bad.$2), contains('line 3')),
            ),
          ),
        );
      }

      // 5. Direct YamlProfileSpec throws ArgumentError on invalid profile
      expect(
        () => YamlProfileSpec(id: 'bad', cdcProfile: 'invalid_direct'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.name,
            'name',
            equals('cdcProfile'),
          ),
        ),
      );
    });

    test('PachunkHome installs global schema, configures VS Code settings.json, and resolves ~/.pachunk/profiles/<name>.yaml', () {
      final tempHome = Directory.systemTemp.createTempSync(
        'pachunk_home_test_',
      );
      try {
        // 1. Install schema into <tempHome>/schemas/profile.schema.json
        final installedSchema = PachunkHome.ensureSchemaInstalled(
          homeOverride: tempHome.path,
        );
        expect(installedSchema.existsSync(), isTrue);
        expect(
          installedSchema.path,
          equals(p.join(tempHome.path, 'schemas', 'profile.schema.json')),
        );
        final installedJson = jsonDecode(
          installedSchema.readAsStringSync(),
        ) as Map<String, dynamic>;
        expect(installedJson, equals(YamlProfileSpec.jsonSchema));

        // 2. Configure VS Code settings.json with JSONC comments and trailing commas
        final settingsFile = File(
          p.join(tempHome.path, 'Code', 'User', 'settings.json'),
        )..parent.createSync(recursive: true);
        settingsFile.writeAsStringSync('''
{
  // Existing user comment with "//" inside a URL string below
  "editor.tabSize": 2,
  /* Block comment */
  "yaml.schemas": {
    "https://example.com/other.schema.json": "other.yaml",
  },
}
''');

        final updatedSettings = PachunkHome.configureVsCodeSettings(
          settingsFile: settingsFile,
          homeOverride: tempHome.path,
        );
        expect(updatedSettings.path, equals(settingsFile.path));
        final settingsJson = jsonDecode(
          updatedSettings.readAsStringSync(),
        ) as Map<String, dynamic>;
        expect(settingsJson['editor.tabSize'], equals(2));
        final yamlSchemas =
            settingsJson['yaml.schemas'] as Map<String, dynamic>;
        expect(
          yamlSchemas['https://example.com/other.schema.json'],
          equals('other.yaml'),
        );
        expect(
          yamlSchemas[installedSchema.absolute.uri.toString()],
          equals(['*_profile.yaml', '*.pachunk.yaml', 'pachunk.yaml']),
        );

        // Verify malformed settings.json throws FormatException instead of wiping the file
        final malformedSettingsFile = File(
          p.join(tempHome.path, 'Code', 'User', 'malformed_settings.json'),
        )..writeAsStringSync('{"editor.tabSize": 2, broken_json');
        expect(
          () => PachunkHome.configureVsCodeSettings(
            settingsFile: malformedSettingsFile,
            homeOverride: tempHome.path,
          ),
          throwsFormatException,
        );
        expect(
          malformedSettingsFile.readAsStringSync(),
          equals('{"editor.tabSize": 2, broken_json'),
        );

        // 3. Resolve a profile stored in <tempHome>/profiles/custom_sdk_profile.yaml by short name
        //    and verify ProjectProfile.detectForDirectory discovers it automatically.
        final profDir = PachunkHome.profilesDir(homeOverride: tempHome.path)
          ..createSync(recursive: true);
        final customProfileFile = File(
          p.join(profDir.path, 'custom_sdk_profile.yaml'),
        );
        customProfileFile.writeAsStringSync('''
id: custom_sdk
name: Custom Standalone SDK Profile
detection:
  root_markers:
    - .custom_sdk_marker
paths:
  cache_roots:
    - sdk_cache
taxonomy_rules:
  - name: mixed_case_rule
    contains: [MixedCaseDir/Engine.Framework]
    ends_with: [.DSYM]
    component: macos
    sub_component_when:
      - contains: [MixedCaseDir]
        ends_with: [.DSYM]
        value: macos_symbols
generated_artifacts:
  - name: ephemeral_cache_index
    output_path: sdk_cache/index.bin
    preserve_across_cleanup: false
    record_in_fast_cache: false
    run: "true"
''');

        final resolvedFile = PachunkHome.resolveProfileFile(
          'custom_sdk',
          homeOverride: tempHome.path,
        );
        expect(resolvedFile, isNotNull);
        expect(
          resolvedFile!.absolute.path,
          equals(customProfileFile.absolute.path),
        );

        final loadedProfile = YamlProjectProfile.fromFile(resolvedFile);
        expect(loadedProfile.id, equals('custom_sdk'));
        expect(
          loadedProfile.classifier.isCachePath('sdk_cache/lib/core.so'),
          isTrue,
        );

        // Verify mixed-case pattern normalization in YamlTaxonomyRule & YamlSubComponentCondition
        final macClass = loadedProfile.classifier.classifyArtifact(
          'sdk_cache/mixedcasedir/engine.framework/foo.dsym',
        );
        expect(macClass.component, equals('macos'));
        expect(macClass.subComponent, equals('macos_symbols'));

        // Verify preserve_across_cleanup: false is respected by shouldPreserveGeneratedFile
        final dummyManifest = ReleaseManifest(
          manifestVersion: '1.0',
          releaseId: '1.0.0',
          totalUncompressedSize: 0,
          artifacts: const [],
        );
        expect(
          loadedProfile.clientHooks.shouldPreserveGeneratedFile(
            relativePath: 'sdk_cache/index.bin',
            sourceManifest: dummyManifest,
            targetManifest: dummyManifest,
            artifactsToUpdate: const [],
          ),
          isFalse,
        );

        // Verify ProjectProfile.detectForDirectory discovers custom_sdk via root_markers
        final sdkRootDir = Directory(p.join(tempHome.path, 'my_custom_sdk'))
          ..createSync(recursive: true);
        File(p.join(sdkRootDir.path, '.custom_sdk_marker'))
            .writeAsStringSync('1.0');
        final detected = ProjectProfile.detectForDirectory(
          sdkRootDir,
          pachunkHomeOverride: tempHome.path,
        );
        expect(detected.id, equals('custom_sdk'));

        // Verify P0-1: FlutterIngestHooks.isPathAllowed('packages', trim: true, isDirectory: true) is true
        expect(
          ProjectProfile.flutter.ingestHooks.isPathAllowed(
            'packages',
            trim: true,
            stripCache: false,
            isDirectory: true,
          ),
          isTrue,
        );
        expect(
          ProjectProfile.flutter.ingestHooks.isPathAllowed(
            'packages/flutter_tools',
            trim: true,
            stripCache: false,
            isDirectory: true,
          ),
          isTrue,
        );
        expect(
          ProjectProfile.flutter.ingestHooks.isPathAllowed(
            'packages/fuchsia_remote_debug_protocol',
            trim: true,
            stripCache: false,
            isDirectory: true,
          ),
          isFalse,
        );
      } finally {
        tempHome.deleteSync(recursive: true);
      }
    });
  });
}
