// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:path/path.dart' as p;

typedef _NativeAssetSpec = ({
  String assetName,
  String linuxTarget,
  String macosTarget,
  String windowsTarget,
  List<(String baseDir, String relPath)> linuxCandidates,
  List<(String baseDir, String relPath)> macosCandidates,
  List<(String baseDir, String relPath)> windowsCandidates,
});

File _resolveBazelAsset({
  required Directory workspaceRoot,
  required List<File> candidates,
  required String bazelTarget,
}) {
  for (final f in candidates) {
    if (f.existsSync()) {
      return f;
    }
  }

  // If precompiled binary is not present yet, build it with Bazel.
  final result = Process.runSync(
    'bazel',
    ['build', bazelTarget],
    workingDirectory: workspaceRoot.path,
    runInShell: Platform.isWindows,
  );
  if (result.exitCode != 0) {
    throw StateError(
      'Failed to build $bazelTarget with Bazel (exit code ${result.exitCode}):\n'
      '${result.stderr}',
    );
  }

  for (final f in candidates) {
    if (f.existsSync()) {
      return f;
    }
  }

  throw StateError(
    'Precompiled native asset not found for $bazelTarget. '
    'Checked paths:\n${candidates.map((f) => '  - ${f.path}').join('\n')}',
  );
}

List<File> _selectCandidateFiles(OS targetOS, _NativeAssetSpec spec) {
  final pairs = targetOS == OS.linux
      ? spec.linuxCandidates
      : targetOS == OS.macOS
      ? spec.macosCandidates
      : targetOS == OS.windows
      ? spec.windowsCandidates
      : const <(String, String)>[];
  return [for (final (base, rel) in pairs) File(p.join(base, rel))];
}

String _selectBazelTarget(OS targetOS, _NativeAssetSpec spec) {
  if (targetOS == OS.windows) return spec.windowsTarget;
  if (targetOS == OS.macOS) return spec.macosTarget;
  return spec.linuxTarget;
}

List<_NativeAssetSpec> _buildNativeAssetSpecs(
  String pkgPath,
  String zucchiniPath,
) => [
  (
    assetName: 'src/ffi/zstd_ffi.dart',
    linuxTarget: '//third_party/zstd:libzstd.so',
    macosTarget: '//third_party/zstd:libzstd.dylib',
    windowsTarget: '//third_party/zstd:zstd.dll',
    linuxCandidates: [
      (pkgPath, '../bazel-bin/third_party/zstd/libzstd.so'),
      (pkgPath, '../third_party/zstd/libzstd.so'),
      (pkgPath, '../build/native/linux-x64/libzstd.so'),
      (pkgPath, '../build/native/linux-arm64/libzstd.so'),
    ],
    macosCandidates: [
      (pkgPath, '../bazel-bin/third_party/zstd/libzstd.dylib'),
      (pkgPath, '../bazel-bin/third_party/zstd/libzstd.so'),
      (pkgPath, '../build/native/macos-arm64/libzstd.dylib'),
      (pkgPath, '../build/native/macos-x64/libzstd.dylib'),
    ],
    windowsCandidates: [
      (pkgPath, '../bazel-bin/third_party/zstd/zstd.dll'),
      (pkgPath, '../build/native/windows-x64/zstd.dll'),
    ],
  ),
  (
    assetName: 'src/ffi/zucchini_ffi.dart',
    linuxTarget: '//zucchini:libzucchini.so',
    macosTarget: '//zucchini:libzucchini.dylib',
    windowsTarget: '//zucchini:zucchini.dll',
    linuxCandidates: [
      (pkgPath, '../bazel-bin/zucchini/libzucchini.so'),
      (pkgPath, '../bazel-bin/libzucchini.so'),
      (pkgPath, '../build/native/linux-x64/libzucchini.so'),
      (pkgPath, '../build/native/linux-arm64/libzucchini.so'),
      (zucchiniPath, 'bazel-bin/libzucchini.so'),
      (zucchiniPath, 'bazel-bin/libzucchini_lib.so'),
    ],
    macosCandidates: [
      (pkgPath, '../bazel-bin/zucchini/libzucchini.dylib'),
      (pkgPath, '../bazel-bin/zucchini/libzucchini.so'),
      (pkgPath, '../bazel-bin/libzucchini.dylib'),
      (pkgPath, '../build/native/macos-arm64/libzucchini.dylib'),
      (pkgPath, '../build/native/macos-x64/libzucchini.dylib'),
      (zucchiniPath, 'bazel-bin/libzucchini.dylib'),
    ],
    windowsCandidates: [
      (pkgPath, '../bazel-bin/zucchini/zucchini.dll'),
      (pkgPath, '../bazel-bin/zucchini.dll'),
      (pkgPath, '../build/native/windows-x64/zucchini.dll'),
      (zucchiniPath, 'bazel-bin/zucchini.dll'),
    ],
  ),
  (
    assetName: 'src/ffi/libdeflate_ffi.dart',
    linuxTarget: '//third_party/libdeflate:libdeflate.so',
    macosTarget: '//third_party/libdeflate:libdeflate.dylib',
    windowsTarget: '//third_party/libdeflate:libdeflate.dll',
    linuxCandidates: [
      (pkgPath, '../bazel-bin/third_party/libdeflate/libdeflate.so'),
      (pkgPath, '../third_party/libdeflate/libdeflate.so'),
      (pkgPath, '../build/standalone_cli/libdeflate.so'),
      (pkgPath, '../dist/libdeflate.so'),
      (pkgPath, '../build/native/linux-x64/libdeflate.so'),
      (pkgPath, '../build/native/linux-arm64/libdeflate.so'),
    ],
    macosCandidates: [
      (pkgPath, '../bazel-bin/third_party/libdeflate/libdeflate.dylib'),
      (pkgPath, '../bazel-bin/third_party/libdeflate/libdeflate.so'),
      (pkgPath, '../build/native/macos-arm64/libdeflate.dylib'),
      (pkgPath, '../build/native/macos-x64/libdeflate.dylib'),
    ],
    windowsCandidates: [
      (pkgPath, '../bazel-bin/third_party/libdeflate/libdeflate.dll'),
      (pkgPath, '../build/native/windows-x64/libdeflate.dll'),
    ],
  ),
];

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) {
      return;
    }

    final pkgDir = Directory.fromUri(input.packageRoot);
    final workspaceRoot = Directory(p.normalize(p.join(pkgDir.path, '..')));
    final parentZucchini = Directory(p.join(pkgDir.path, '../zucchini'));
    final zucchiniDir = parentZucchini.existsSync()
        ? parentZucchini
        : Directory(p.join(pkgDir.path, 'zucchini'));
    final targetOS = input.config.code.targetOS;

    for (final spec in _buildNativeAssetSpecs(pkgDir.path, zucchiniDir.path)) {
      final found = _resolveBazelAsset(
        workspaceRoot: workspaceRoot,
        candidates: _selectCandidateFiles(targetOS, spec),
        bazelTarget: _selectBazelTarget(targetOS, spec),
      );
      output.dependencies.add(found.absolute.uri);
      File assetFile = found;
      if (Platform.isWindows) {
        // Bazel marks all build outputs in bazel-bin/ as read-only (+R).
        // Dart's native asset runner (hooks_runner) copies each CodeAsset file
        // into .dart_tool/lib/<name>.dll using CopyFileW, which preserves the
        // source file's read-only attribute on the destination file. On the
        // next build/test invocation, hooks_runner attempts to overwrite
        // .dart_tool/lib/<name>.dll via CopyFileW, which fails on Windows with
        // ERROR_ACCESS_DENIED (PathAccessException, errno = 5) if the target
        // file is read-only. Writing a fresh writable copy in
        // outputDirectoryShared ensures .dart_tool/lib/<name>.dll stays
        // writable across runs.
        final baseName = p.basename(found.path);
        final dotDartLibCopy = File(
          p.join(pkgDir.path, '.dart_tool', 'lib', baseName),
        );
        if (dotDartLibCopy.existsSync()) {
          Process.runSync('attrib', ['-R', dotDartLibCopy.path]);
        }
        final staged = File.fromUri(
          input.outputDirectoryShared.resolve(baseName),
        );
        if (staged.existsSync()) {
          Process.runSync('attrib', ['-R', staged.path]);
        }
        staged.writeAsBytesSync(found.readAsBytesSync());
        assetFile = staged;
      }
      output.assets.code.add(
        CodeAsset(
          package: input.packageName,
          name: spec.assetName,
          linkMode: DynamicLoadingBundled(),
          file: assetFile.absolute.uri,
        ),
      );
    }
  });
}
