import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

/// A successfully bound native library and whether it came from a bundled
/// (trusted, version-pinned) location rather than the host system.
typedef NativeLibraryHandle = ({DynamicLibrary lib, bool isBundled});

/// Loads a native dynamic library strictly from trusted anchors.
///
/// Candidates are probed in the following order, and the first library for
/// which [tryBind] returns `true` wins:
///
/// 1. The explicit path in `Platform.environment[envVar]`.
/// 2. Bazel `RUNFILES_DIR`, `RUNFILES_MANIFEST_FILE`, and
///    `BUILD_WORKSPACE_DIRECTORY` outputs.
/// 3. Paths anchored to the `package:pachunk` root (`.dart_tool/lib`,
///    `<repoRoot>/bazel-bin/<bazelSubdir>`, and `build/native/<os>-<arch>`).
/// 4. Paths anchored to the running executable (`exeDir`, `exeDir/lib`,
///    `exeDir/../lib`).
/// 5. [systemPaths], passed verbatim to `DynamicLibrary.open`.
/// 6. `DynamicLibrary.process()`.
///
/// Candidates from steps 1-4 report `isBundled: true`; steps 5-6 report
/// `isBundled: false`.
///
/// Paths relative to the current working directory are never probed, so a
/// planted library in an untrusted checkout cannot be loaded (CWE-427).
///
/// Returns `null` if no candidate could be opened and bound.
NativeLibraryHandle? loadNativeLibrary({
  required String envVar,
  required String bazelSubdir,
  required List<String> libraryNames,
  List<String> systemPaths = const [],
  required bool Function(DynamicLibrary lib) tryBind,
}) {
  final bundled = bundledLibraryCandidates(
    envVar: envVar,
    bazelSubdir: bazelSubdir,
    libraryNames: libraryNames,
  );
  for (final path in bundled) {
    if (!File(path).existsSync()) continue;
    final lib = _openAndBind(path, tryBind);
    if (lib != null) return (lib: lib, isBundled: true);
  }
  for (final path in systemPaths) {
    final lib = _openAndBind(path, tryBind);
    if (lib != null) return (lib: lib, isBundled: false);
  }
  final process = _bindOrNull(DynamicLibrary.process, tryBind);
  return process == null ? null : (lib: process, isBundled: false);
}

/// Returns the ordered list of absolute, trusted candidate paths that
/// [loadNativeLibrary] probes before falling back to system locations.
List<String> bundledLibraryCandidates({
  required String envVar,
  required String bazelSubdir,
  required List<String> libraryNames,
}) {
  final envPath = Platform.environment[envVar];
  final dirs = _candidateDirectories(bazelSubdir);
  final candidates = <String>[
    if (envPath != null && envPath.isNotEmpty) p.absolute(envPath),
  ];
  for (final dir in dirs) {
    if (!p.isAbsolute(dir)) continue;
    for (final name in libraryNames) {
      candidates.add(p.normalize(p.join(dir, name)));
    }
  }
  return candidates;
}

List<String> _candidateDirectories(String bazelSubdir) {
  final env = Platform.environment;
  final runfiles = env['RUNFILES_DIR'];
  final workspace = env['BUILD_WORKSPACE_DIRECTORY'];
  final pkgRoot = _packageRoot();
  final repoRoot = pkgRoot == null ? null : p.dirname(pkgRoot);
  final exePath = Platform.resolvedExecutable;
  final exeDir = p.dirname(exePath);
  final platformDir = _platformDirName();
  final manifestDirs = _dirsFromRunfilesManifest(bazelSubdir, exePath, env);

  return <String>[
    if (runfiles != null) p.join(runfiles, '_main', bazelSubdir),
    ...manifestDirs,
    if (workspace != null) p.join(workspace, 'bazel-bin', bazelSubdir),
    if (pkgRoot != null) p.join(pkgRoot, '.dart_tool', 'lib'),
    if (repoRoot != null) p.join(repoRoot, 'bazel-bin', bazelSubdir),
    if (repoRoot != null) p.join(repoRoot, 'build', 'native', platformDir),
    if (pkgRoot != null) p.join(pkgRoot, 'build', 'native', platformDir),
    p.join('$exePath.runfiles', '_main', bazelSubdir),
    p.join(exeDir, '..', bazelSubdir),
    exeDir,
    p.join(exeDir, 'lib'),
    p.join(exeDir, '..', 'lib'),
  ];
}

/// Parses a single Bazel runfiles manifest line, handling both plain
/// `<key> <target>` lines and Bazel >=7.4 space-prefixed escaped entries
/// (`" <escaped_key> <escaped_target>"`, where `\s` = space, `\n` = newline,
/// and `\b` = backslash).
({String key, String target})? parseRunfilesManifestEntry(String rawLine) {
  final line = rawLine.endsWith('\r')
      ? rawLine.substring(0, rawLine.length - 1)
      : rawLine;
  if (line.isEmpty) return null;
  if (line.startsWith(' ')) {
    final rest = line.substring(1);
    final sep = rest.indexOf(' ');
    if (sep <= 0) return null;
    final key = _unescapeRunfilesToken(rest.substring(0, sep));
    final target = _unescapeRunfilesToken(rest.substring(sep + 1));
    return target.isEmpty ? null : (key: key, target: target);
  }
  final sep = line.indexOf(' ');
  if (sep <= 0) return null;
  final target = line.substring(sep + 1).trim();
  return target.isEmpty ? null : (key: line.substring(0, sep), target: target);
}

String _unescapeRunfilesToken(String input) {
  final out = StringBuffer();
  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    if (ch == r'\' && i + 1 < input.length) {
      final next = input[i + 1];
      if (next == 's') {
        out.write(' ');
        i++;
        continue;
      }
      if (next == 'n') {
        out.write('\n');
        i++;
        continue;
      }
      if (next == 'b') {
        out.write(r'\');
        i++;
        continue;
      }
    }
    out.write(ch);
  }
  return out.toString();
}

List<String> _dirsFromRunfilesManifest(
  String bazelSubdir,
  String exePath,
  Map<String, String> env,
) {
  final prefix = '_main/${bazelSubdir.replaceAll('\\', '/')}/';
  final manifestPaths = <String>[
    if (env['RUNFILES_MANIFEST_FILE'] case final mf? when mf.isNotEmpty) mf,
    '$exePath.runfiles_manifest',
    '$exePath.runfiles/MANIFEST',
  ];
  final dirs = <String>{};
  for (final mp in manifestPaths) {
    final file = File(mp);
    if (!file.existsSync()) continue;
    try {
      for (final line in file.readAsLinesSync()) {
        final entry = parseRunfilesManifestEntry(line);
        if (entry != null && entry.key.startsWith(prefix)) {
          dirs.add(p.dirname(entry.target));
        }
      }
      if (dirs.isNotEmpty) break;
    } catch (_) {}
  }
  return dirs.toList();
}

/// Resolves the `pachunk` package root directory, or `null` when package
/// resolution is unavailable (e.g. in AOT-compiled executables).
String? _packageRoot() {
  try {
    final uri = Isolate.resolvePackageUriSync(
      Uri.parse('package:pachunk/pachunk.dart'),
    );
    if (uri == null || uri.scheme != 'file') return null;
    return p.dirname(p.dirname(uri.toFilePath()));
  } catch (_) {
    return null;
  }
}

/// Returns the `<os>-<arch>` directory name used by `build/native`, e.g.
/// `macos-arm64` or `linux-x64`.
String _platformDirName() {
  final abi = Abi.current().toString();
  final sep = abi.indexOf('_');
  if (sep < 0) return abi;
  return '${abi.substring(0, sep)}-${abi.substring(sep + 1)}';
}

DynamicLibrary? _openAndBind(
  String path,
  bool Function(DynamicLibrary lib) tryBind,
) => _bindOrNull(() => DynamicLibrary.open(path), tryBind);

DynamicLibrary? _bindOrNull(
  DynamicLibrary Function() open,
  bool Function(DynamicLibrary lib) tryBind,
) {
  try {
    final lib = open();
    return tryBind(lib) ? lib : null;
  } catch (_) {
    return null;
  }
}
