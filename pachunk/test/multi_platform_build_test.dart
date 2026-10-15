// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('Multi-Platform Build Targets Tests', () {
    test('1. zucchini/BUILD.bazel contains all platform targets', () {
      final buildBazel = File(
        p.normalize(p.join(Directory.current.path, '../zucchini/BUILD.bazel')),
      );
      expect(buildBazel.existsSync(), isTrue);
      final content = buildBazel.readAsStringSync();

      expect(content, contains('libzucchini.so'));
      expect(content, contains('libzucchini.dylib'));
      expect(content, contains('zucchini.dll'));
      expect(content, contains('libzucchini_linux_x64'));
      expect(content, contains('libzucchini_linux_arm64'));
      expect(content, contains('libzucchini_macos_x64'));
      expect(content, contains('libzucchini_macos_arm64'));
      expect(content, contains('libzucchini_windows_x64'));
    });

    test(
      '2. third_party/libdeflate/BUILD.bazel contains all platform targets',
      () {
        final buildBazel = File(
          p.normalize(
            p.join(
              Directory.current.path,
              '../third_party/libdeflate/BUILD.bazel',
            ),
          ),
        );
        expect(buildBazel.existsSync(), isTrue);
        final content = buildBazel.readAsStringSync();

        expect(content, contains('libdeflate.so'));
        expect(content, contains('libdeflate.dylib'));
        expect(content, contains('libdeflate.dll'));
        expect(content, contains('libdeflate_linux_x64'));
        expect(content, contains('libdeflate_linux_arm64'));
        expect(content, contains('libdeflate_macos_x64'));
        expect(content, contains('libdeflate_macos_arm64'));
        expect(content, contains('libdeflate_windows_x64'));
      },
    );

    test('3. third_party/zstd/BUILD.bazel contains all platform targets', () {
      final buildBazel = File(
        p.normalize(
          p.join(Directory.current.path, '../third_party/zstd/BUILD.bazel'),
        ),
      );
      expect(buildBazel.existsSync(), isTrue);
      final content = buildBazel.readAsStringSync();

      expect(content, contains('libzstd.so'));
      expect(content, contains('libzstd.dylib'));
      expect(content, contains('zstd.dll'));
      expect(content, contains('libzstd_linux_x64'));
      expect(content, contains('libzstd_linux_arm64'));
      expect(content, contains('libzstd_macos_x64'));
      expect(content, contains('libzstd_macos_arm64'));
      expect(content, contains('libzstd_windows_x64'));
    });

    test('4. hook/build.dart uses Bazel exclusively without CBuilder and zucchini_lib includes Mach-O sources', () {
      final buildBazel = File(
        p.normalize(p.join(Directory.current.path, '../zucchini/BUILD.bazel')),
      ).readAsStringSync();
      final hookBuild = File(
        p.normalize(p.join(Directory.current.path, 'hook/build.dart')),
      ).readAsStringSync();

      expect(hookBuild, isNot(contains('native_toolchain_c')));
      expect(hookBuild, isNot(contains('CBuilder')));
      expect(hookBuild, contains('_resolveBazelAsset'));

      // Extract srcs list from cc_library(name = "zucchini_lib", srcs = [...])
      final zucchiniLibMatch = RegExp(
        r'name\s*=\s*"zucchini_lib"[\s\S]*?srcs\s*=\s*\[([\s\S]*?)\]',
      ).firstMatch(buildBazel);
      expect(zucchiniLibMatch, isNotNull);

      final bazelSources = RegExp(r'"([^"]+\.cc)"')
          .allMatches(zucchiniLibMatch!.group(1)!)
          .map((m) => m.group(1)!)
          .toList();
      expect(bazelSources, contains('reloc_macho.cc'));
      expect(bazelSources, contains('disassembler_macho.cc'));
    });
  });
}
