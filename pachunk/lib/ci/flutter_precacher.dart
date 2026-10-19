// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../common/archive_util.dart';
import '../common/progress_view_model.dart';
import '../common/schema.dart';
import '../common/upstream_artifact_sizer.dart';
import '../src/ffi/posix_ffi.dart';

/// Signature for executing external subprocesses.
typedef ProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment,
  bool runInShell,
});

/// Result summary of Flutter precache and multi-host matrix expansion.
class FlutterPrecacheResult {
  final String? engineRevision;
  final List<String> precachedPlatforms;
  final List<String> downloadedPlatforms;
  final List<String> skippedPlatforms;
  final Map<String, String> failedPlatforms;
  final int totalFilesExtracted;
  final int totalBytesDownloaded;
  final Duration duration;

  const FlutterPrecacheResult({
    this.engineRevision,
    this.precachedPlatforms = const [],
    this.downloadedPlatforms = const [],
    this.skippedPlatforms = const [],
    this.failedPlatforms = const {},
    this.totalFilesExtracted = 0,
    this.totalBytesDownloaded = 0,
    this.duration = Duration.zero,
  });

  @override
  String toString() {
    return 'FlutterPrecacheResult('
        'engine: $engineRevision, '
        'precached: [${precachedPlatforms.join(', ')}], '
        'downloaded: [${downloadedPlatforms.join(', ')}], '
        'skipped: [${skippedPlatforms.join(', ')}], '
        'failed: ${failedPlatforms.length}, '
        'files: $totalFilesExtracted, '
        'bytes: ${(totalBytesDownloaded / (1024 * 1024)).toStringAsFixed(2)} MB, '
        'time: ${duration.inMilliseconds} ms)';
  }
}

/// Automates Flutter SDK preparation, standard tooling precache, and Multi-Host
/// Matrix Expansion for desktop engine artifacts across Windows, Linux, and macOS.
class FlutterPrecacher {
  /// Default storage base URL for Flutter release artifacts.
  static const String kDefaultStorageBaseUrl = 'https://storage.googleapis.com';

  /// Filename used to record the engine revision inside precached artifact directories.
  static const String kEngineStampFilename = '.engine_stamp';

  /// Maximum allowed download size (2 GiB) for a single engine or Dart SDK archive.
  static const int kMaxArtifactDownloadBytes = 2 * 1024 * 1024 * 1024;

  static final RegExp _kValidPlatformIdentifierRegex = RegExp(
    r'^[a-zA-Z0-9._-]+$',
  );
  static final RegExp _kValidCommitShaRegex = RegExp(r'^[0-9a-fA-F]{7,64}$');
  static final RegExp _kValidCheckoutRefRegex = RegExp(
    r'^(?![-.])[a-zA-Z0-9._/-]{1,128}$',
  );
  static final RegExp _kValidEngineRevisionRegex = RegExp(
    r'^[a-zA-Z0-9._-]{1,64}$',
  );

  /// Standard multi-host desktop engine matrix:
  /// `(windows, linux, macos/darwin) x (arm64, x64)`.
  static const List<String> kDefaultHostMatrix = [
    'darwin-x64',
    'darwin-arm64',
    'linux-x64',
    'linux-arm64',
    'windows-x64',
    'windows-arm64',
  ];

  /// Standard multi-host Dart SDK matrix:
  /// `(darwin, linux, windows) x (arm64, x64)`.
  static const List<String> kDefaultDartSdkMatrix = [
    'darwin-x64',
    'darwin-arm64',
    'linux-x64',
    'linux-arm64',
    'windows-x64',
    'windows-arm64',
  ];

  /// Returns the canonical platform identifier for the current host environment.
  static String currentHostPlatform() {
    final os = Platform.isWindows
        ? 'windows'
        : (Platform.isMacOS ? 'darwin' : 'linux');
    final lowerVersion = Platform.version.toLowerCase();
    final arch =
        (lowerVersion.contains('arm64') || lowerVersion.contains('aarch64'))
        ? 'arm64'
        : 'x64';
    return '$os-$arch';
  }

  /// Canonicalizes and validates platform names (e.g. `macos-x64` -> `darwin-x64`).
  ///
  /// Throws [ArgumentError] if [platform] contains path separators, traversal
  /// tokens (`.`, `..`), colons, or invalid characters (`[HIGH-1]`).
  static String canonicalPlatformName(String platform) {
    final clean = platform.toLowerCase().trim().replaceAll('_', '-');
    if (clean.isEmpty ||
        clean == '.' ||
        clean == '..' ||
        clean.contains('..') ||
        !_kValidPlatformIdentifierRegex.hasMatch(clean)) {
      throw ArgumentError.value(
        platform,
        'platform',
        'Invalid platform identifier (must match ^[a-zA-Z0-9._-]+\$ without "..")',
      );
    }
    return switch (clean) {
      'macos-x64' || 'mac-x64' || 'macos' || 'mac' || 'darwin' => 'darwin-x64',
      'macos-arm64' || 'mac-arm64' => 'darwin-arm64',
      _ => clean,
    };
  }

  static Directory _resolvePlatformCacheDir(
    Directory sdkDir,
    String category,
    String platform,
  ) {
    final canonical = canonicalPlatformName(platform);
    final cacheRoot = p.join(
      sdkDir.path,
      'bin',
      'cache',
      'artifacts',
      category,
    );
    final safePath = sanitizeRelativePath(cacheRoot, canonical);
    return Directory(safePath);
  }

  static String _validateEngineRevision(String engineRevision) {
    final trimmed = engineRevision.trim();
    if (trimmed.isEmpty ||
        trimmed == '.' ||
        trimmed == '..' ||
        trimmed.contains('..') ||
        !_kValidEngineRevisionRegex.hasMatch(trimmed)) {
      throw ArgumentError.value(
        engineRevision,
        'engineRevision',
        'Invalid engine revision identifier',
      );
    }
    return trimmed;
  }

  static String _validateCommitSha(String commitSha) {
    final trimmed = commitSha.trim();
    if (!_kValidCommitShaRegex.hasMatch(trimmed)) {
      throw ArgumentError.value(
        commitSha,
        'commitSha',
        'Invalid git commit SHA (expected 7..64 hex characters)',
      );
    }
    return trimmed;
  }

  static String _validateCheckoutRef(String checkoutRef) {
    final trimmed = checkoutRef.trim();
    if (trimmed.contains('..') ||
        trimmed.contains('@{') ||
        !_kValidCheckoutRefRegex.hasMatch(trimmed)) {
      throw ArgumentError.value(
        checkoutRef,
        'checkoutRef',
        'Invalid git checkout ref',
      );
    }
    return trimmed;
  }

  /// Locates the `flutter` CLI executable within an SDK directory.
  static String findFlutterExecutable(Directory sdkDir) {
    if (Platform.isWindows) {
      final bat = p.join(sdkDir.path, 'bin', 'flutter.bat');
      if (File(bat).existsSync()) return bat;
      final exe = p.join(sdkDir.path, 'bin', 'flutter.exe');
      if (File(exe).existsSync()) return exe;
    }
    return p.join(sdkDir.path, 'bin', 'flutter');
  }

  /// Regular expression for Pattern B Engine Change Detection:
  /// Matches changes to DEPS, any files under engine/, or the release-candidate-branch.version file.
  static final RegExp kPatternBEngineChangeRegex = RegExp(
    r'^(DEPS|engine/.*|bin/internal/release-candidate-branch\.version)$',
  );

  /// Checks whether a git commit modified any files affecting the Flutter Engine
  /// using Pattern B change detection regex (`^(DEPS|engine/.*|bin/internal/release-candidate-branch\.version)$`).
  static Future<bool> didEngineChangeInCommit({
    required Directory gitDir,
    required String commitSha,
    ProcessRunner? processRunner,
  }) async {
    final validSha = _validateCommitSha(commitSha);
    final runner = processRunner ?? Process.run;
    if (!gitDir.existsSync()) {
      throw FileSystemException('Git directory does not exist', gitDir.path);
    }
    final args = [
      'diff-tree',
      '--no-commit-id',
      '--name-only',
      '-r',
      '--root',
      validSha,
    ];
    final result = await runner('git', args, workingDirectory: gitDir.path);
    if (result.exitCode != 0) {
      throw ProcessException(
        'git',
        args,
        'Failed to inspect commit $validSha: ${result.stderr}\n${result.stdout}',
        result.exitCode,
      );
    }
    final stdoutStr = result.stdout is String
        ? result.stdout as String
        : utf8.decode(result.stdout as List<int>);
    for (final line in stdoutStr.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isNotEmpty && kPatternBEngineChangeRegex.hasMatch(trimmed)) {
        return true;
      }
    }
    return false;
  }

  /// Declaratively probes a sequence of stamp providers and returns the first
  /// non-empty trimmed revision string.
  static String? _probeStampSources(Iterable<String? Function()> probes) {
    for (final probe in probes) {
      try {
        final value = probe()?.trim();
        if (value != null && value.isNotEmpty) return value;
      } catch (_) {}
    }
    return null;
  }

  static String? _readTrimmedFile(String filePath) {
    final file = File(filePath);
    if (!file.existsSync()) return null;
    final content = file.readAsStringSync().trim();
    return content.isNotEmpty ? content : null;
  }

  static String? _readStampJsonFile(
    String filePath, {
    required List<String> keyPriority,
  }) {
    final file = File(filePath);
    if (!file.existsSync()) return null;
    final parsed = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    for (final key in keyPriority) {
      final val = (parsed[key] as String?)?.trim();
      if (val != null && val.isNotEmpty) return val;
    }
    return null;
  }

  static String? _runContentAwareHashScript(Directory sdkDir) {
    final scriptRel = Platform.isWindows
        ? 'bin/internal/content_aware_hash.ps1'
        : 'bin/internal/content_aware_hash.sh';
    final scriptPath = sanitizeRelativePath(sdkDir.path, scriptRel);
    final scriptFile = File(scriptPath);
    if (!scriptFile.existsSync()) return null;

    final resolvedRoot = p.canonicalize(sdkDir.resolveSymbolicLinksSync());
    final resolvedScript = p.canonicalize(
      scriptFile.resolveSymbolicLinksSync(),
    );
    if (!p.isWithin(resolvedRoot, resolvedScript)) return null;

    final res = Process.runSync(
      Platform.isWindows ? 'powershell' : 'bash',
      Platform.isWindows
          ? [
              '-NoProfile',
              '-NonInteractive',
              '-ExecutionPolicy',
              'Bypass',
              '-File',
              resolvedScript,
            ]
          : [resolvedScript],
      workingDirectory: sdkDir.path,
      environment: {
        ...Platform.environment,
        'LUCI_CONTEXT': Platform.environment['LUCI_CONTEXT'] ?? '1',
      },
      runInShell: false,
    );
    if (res.exitCode != 0) return null;
    final out = (res.stdout as String).trim();
    return out.isNotEmpty ? out : null;
  }

  static String? _computePatternBContentSha(Directory sdkDir) {
    final depsFile = File(p.join(sdkDir.path, 'DEPS'));
    final rcFile = File(
      p.join(
        sdkDir.path,
        'bin',
        'internal',
        'release-candidate-branch.version',
      ),
    );
    final engineDir = Directory(p.join(sdkDir.path, 'engine'));
    if (!depsFile.existsSync() &&
        !rcFile.existsSync() &&
        !engineDir.existsSync()) {
      return null;
    }
    final bytes = BytesBuilder();
    if (depsFile.existsSync()) bytes.add(depsFile.readAsBytesSync());
    if (rcFile.existsSync()) bytes.add(rcFile.readAsBytesSync());
    if (engineDir.existsSync()) {
      final files =
          engineDir.listSync(recursive: true).whereType<File>().toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      for (final f in files) {
        bytes.add(utf8.encode(p.relative(f.path, from: sdkDir.path)));
        bytes.add(f.readAsBytesSync());
      }
    }
    return sha256.convert(bytes.takeBytes()).toString();
  }

  static String? _readFirstEngineArtifactStamp(Directory cacheDir) {
    final engineArtifactsDir = Directory(
      p.join(cacheDir.path, 'artifacts', 'engine'),
    );
    if (!engineArtifactsDir.existsSync()) return null;
    for (final entity in engineArtifactsDir.listSync()) {
      if (entity is Directory) {
        final content = _readTrimmedFile(
          p.join(entity.path, kEngineStampFilename),
        );
        if (content != null) return content;
      }
    }
    return null;
  }

  /// Extracts the Flutter Engine Content SHA or version hash from [sdkDir].
  /// Checks in priority order:
  /// 1. `bin/internal/content_aware_hash.sh` (or `.ps1`) when [allowScriptExecution] is true
  /// 2. `bin/cache/engine_stamp.json` (`content_hash` or `git_revision`)
  /// 3. `bin/internal/engine.version` (canonical pinned revision on release branches)
  /// 4. `bin/cache/engine.stamp`
  /// 5. `bin/cache/engine.version`
  /// 6. Native Dart fallback: compute SHA-256 over Pattern B files
  static String? readEngineContentSha(
    Directory sdkDir, {
    bool allowScriptExecution = true,
  }) {
    return _probeStampSources([
      if (allowScriptExecution) () => _runContentAwareHashScript(sdkDir),
      () => _readStampJsonFile(
        p.join(sdkDir.path, 'bin', 'cache', 'engine_stamp.json'),
        keyPriority: const ['content_hash', 'git_revision'],
      ),
      () => _readTrimmedFile(
        p.join(sdkDir.path, 'bin', 'internal', 'engine.version'),
      ),
      () =>
          _readTrimmedFile(p.join(sdkDir.path, 'bin', 'cache', 'engine.stamp')),
      () => _readTrimmedFile(
        p.join(sdkDir.path, 'bin', 'cache', 'engine.version'),
      ),
      () => _computePatternBContentSha(sdkDir),
    ]);
  }

  /// Reads the Flutter Engine revision from `bin/internal/engine.version`,
  /// `bin/cache/engine.stamp`, `bin/cache/engine_stamp.json`, `bin/cache/engine.version`,
  /// or (only when [allowScriptExecution] is `true`) `bin/internal/content_aware_hash.{sh,ps1}`.
  static String? readEngineRevision(
    Directory sdkDir, {
    bool allowScriptExecution = false,
  }) {
    return _probeStampSources([
      () => _readTrimmedFile(
        p.join(sdkDir.path, 'bin', 'internal', 'engine.version'),
      ),
      () =>
          _readTrimmedFile(p.join(sdkDir.path, 'bin', 'cache', 'engine.stamp')),
      () => _readStampJsonFile(
        p.join(sdkDir.path, 'bin', 'cache', 'engine_stamp.json'),
        keyPriority: const ['git_revision', 'content_hash'],
      ),
      () => _readTrimmedFile(
        p.join(sdkDir.path, 'bin', 'cache', 'engine.version'),
      ),
      if (allowScriptExecution) () => _runContentAwareHashScript(sdkDir),
    ]);
  }

  /// Reads the checked-in engine revision directly from SDK source files
  /// (`bin/internal/engine.version` or `bin/internal/content_aware_hash.*`),
  /// ignoring any potentially stale stamps inside `bin/cache/`.
  static String? _readSourceEngineRevision(
    Directory sdkDir, {
    bool allowScriptExecution = true,
  }) {
    return _probeStampSources([
      () => _readTrimmedFile(
        p.join(sdkDir.path, 'bin', 'internal', 'engine.version'),
      ),
      if (allowScriptExecution) () => _runContentAwareHashScript(sdkDir),
    ]);
  }

  /// Reads the engine revision recorded inside `bin/cache/` stamps, if any.
  static String? _readCachedEngineRevision(Directory sdkDir) {
    final cacheDir = Directory(p.join(sdkDir.path, 'bin', 'cache'));
    if (!cacheDir.existsSync()) return null;
    const stampFiles = [
      'engine-dart-sdk.stamp',
      'flutter_sdk.stamp',
      'engine.stamp',
      'engine.version',
      'linux-sdk.stamp',
      'macos-sdk.stamp',
      'windows-sdk.stamp',
    ];
    return _probeStampSources([
      for (final stampName in stampFiles)
        () => _readTrimmedFile(p.join(cacheDir.path, stampName)),
      () => _readStampJsonFile(
        p.join(cacheDir.path, 'engine_stamp.json'),
        keyPriority: const ['git_revision', 'content_hash'],
      ),
      () => _readFirstEngineArtifactStamp(cacheDir),
    ]);
  }

  static String _normalizeBaseUrl(String? storageBaseUrl) {
    var baseUrl =
        storageBaseUrl ??
        Platform.environment['FLUTTER_STORAGE_BASE_URL'] ??
        kDefaultStorageBaseUrl;
    while (baseUrl.endsWith('/')) {
      baseUrl = baseUrl.substring(0, baseUrl.length - 1);
    }
    return baseUrl;
  }

  /// Constructs the Google Cloud Storage download URL for a given engine revision and platform.
  static String constructArtifactUrl({
    required String engineRevision,
    required String platform,
    String? storageBaseUrl,
    String artifactName = 'artifacts.zip',
  }) {
    final validRev = _validateEngineRevision(engineRevision);
    final canonicalPlatform = canonicalPlatformName(platform);
    final baseUrl = _normalizeBaseUrl(storageBaseUrl);
    return '$baseUrl/flutter_infra_release/flutter/$validRev/$canonicalPlatform/$artifactName';
  }

  /// Constructs the Google Cloud Storage download URL for a given engine revision and Dart SDK platform.
  static String constructDartSdkUrl({
    required String engineRevision,
    required String platform,
    String? storageBaseUrl,
  }) {
    final validRev = _validateEngineRevision(engineRevision);
    final canonicalPlatform = canonicalPlatformName(platform);
    final baseUrl = _normalizeBaseUrl(storageBaseUrl);
    return '$baseUrl/flutter_infra_release/flutter/$validRev/dart-sdk-$canonicalPlatform.zip';
  }

  /// Returns true if Flutter's native precache stamp files in `bin/cache/`
  /// confirm that [canonicalPlatform] (when it is the current host platform)
  /// has already been precached at [expectedRev].
  static bool _hasMatchingHostPrecacheStamp(
    Directory sdkDir,
    String canonicalPlatform,
    String expectedRev,
  ) {
    final desktopStampName = switch (canonicalPlatform) {
      String s when s.startsWith('linux-') => 'linux-sdk.stamp',
      String s when s.startsWith('darwin-') => 'macos-sdk.stamp',
      String s when s.startsWith('windows-') => 'windows-sdk.stamp',
      _ => null,
    };
    final candidateStamps = <String>[
      ?desktopStampName,
      'flutter_sdk.stamp',
      'engine-dart-sdk.stamp',
    ];
    for (final stampName in candidateStamps) {
      if (_readTrimmedFile(p.join(sdkDir.path, 'bin', 'cache', stampName)) ==
          expectedRev) {
        return true;
      }
    }
    return false;
  }

  static bool _hasNonEmptyPayloadFile(Directory targetDir) {
    if (!targetDir.existsSync()) return false;
    return targetDir
        .listSync(recursive: true)
        .any(
          (e) =>
              e is File &&
              p.basename(e.path) != kEngineStampFilename &&
              e.lengthSync() > 0,
        );
  }

  /// Checks if engine artifacts for a given platform already exist locally
  /// and match the expected [engineRevision] (if known).
  static bool isPlatformPrecached(
    Directory sdkDir,
    String platform, {
    String? engineRevision,
  }) => _isArtifactCategoryPrecached(
    sdkDir: sdkDir,
    category: 'engine',
    platform: platform,
    engineRevision: engineRevision,
    checkHostPrecacheStamps: true,
  );

  /// Checks if Dart SDK artifacts for a given platform already exist locally
  /// and match the expected [engineRevision] (if known).
  static bool isDartSdkPlatformPrecached(
    Directory sdkDir,
    String platform, {
    String? engineRevision,
  }) => _isArtifactCategoryPrecached(
    sdkDir: sdkDir,
    category: 'dart-sdk',
    platform: platform,
    engineRevision: engineRevision,
    checkHostPrecacheStamps: false,
  );

  static bool _isArtifactCategoryPrecached({
    required Directory sdkDir,
    required String category,
    required String platform,
    required String? engineRevision,
    required bool checkHostPrecacheStamps,
  }) {
    try {
      final canonicalPlatform = canonicalPlatformName(platform);
      final targetDir = _resolvePlatformCacheDir(
        sdkDir,
        category,
        canonicalPlatform,
      );
      if (!_hasNonEmptyPayloadFile(targetDir)) return false;

      final expectedRev = (engineRevision ?? readEngineRevision(sdkDir))
          ?.trim();
      if (expectedRev == null || expectedRev.isEmpty) return true;

      if (checkHostPrecacheStamps &&
          canonicalPlatform == currentHostPlatform() &&
          _hasMatchingHostPrecacheStamp(
            sdkDir,
            canonicalPlatform,
            expectedRev,
          )) {
        return true;
      }
      final actualRev = _readTrimmedFile(
        p.join(targetDir.path, kEngineStampFilename),
      );
      return actualRev == expectedRev;
    } catch (_) {
      return false;
    }
  }

  /// Downloads binary artifact bytes from [url] over HTTP, enforcing [maxBytes] cap (`[MEDIUM-4]`).
  static Future<Uint8List> downloadArtifact(
    Uri url, {
    HttpClient? httpClient,
    ProgressViewModel? progress,
    int maxBytes = kMaxArtifactDownloadBytes,
  }) async {
    final client = httpClient ?? HttpClient();
    final shouldClose = httpClient == null;
    try {
      final request = await client.getUrl(url);
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw HttpException(
          'HTTP status ${response.statusCode} (${response.reasonPhrase})',
          uri: url,
        );
      }
      if (response.contentLength > maxBytes) {
        await response.drain<void>();
        throw HttpException(
          'Artifact download exceeded maximum allowed size ($maxBytes bytes)',
          uri: url,
        );
      }
      final bytesBuilder = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (bytesBuilder.length + chunk.length > maxBytes) {
          throw HttpException(
            'Artifact download exceeded maximum allowed size ($maxBytes bytes)',
            uri: url,
          );
        }
        bytesBuilder.add(chunk);
      }
      return bytesBuilder.takeBytes();
    } finally {
      if (shouldClose) {
        client.close(force: true);
      }
    }
  }

  /// Unrolls engine `artifacts.zip` bytes into [targetDir] and applies POSIX permissions.
  /// If [engineRevision] is provided, writes `.engine_stamp` inside [targetDir].
  static Future<int> extractEngineArtifacts({
    required Uint8List archiveBytes,
    required Directory targetDir,
    String? engineRevision,
    ProgressViewModel? progress,
  }) async {
    if (archiveBytes.isEmpty) return 0;
    if (!targetDir.existsSync()) {
      targetDir.createSync(recursive: true);
    }

    final entries = ArchiveUtil.unrollArchive(archiveBytes);
    var extracted = 0;
    for (final entry in entries) {
      if (entry.name.isEmpty) continue;
      _extractSingleArchiveEntry(entry, targetDir);
      extracted++;
    }
    if (extracted > 0 &&
        engineRevision != null &&
        engineRevision.trim().isNotEmpty) {
      File(p.join(targetDir.path, kEngineStampFilename))
          .writeAsStringSync(engineRevision.trim());
    }
    return extracted;
  }

  static void _extractSingleArchiveEntry(
    ArchiveEntry entry,
    Directory targetDir,
  ) {
    final linkTarget = entry.isSymlink
        ? utf8.decode(entry.data, allowMalformed: true)
        : null;
    final String destPath;
    try {
      destPath = sanitizeRelativePath(
        targetDir.path,
        entry.name,
        symlinkTarget: linkTarget,
      );
    } on ArgumentError catch (e) {
      throw FormatException(
        'Unsafe archive entry "${entry.name}": ${e.message}',
      );
    }

    if (entry.isSymlink) {
      _deleteExistingEntitySync(destPath);
      Link(destPath).createSync(linkTarget!, recursive: true);
      return;
    }

    final destFile = File(destPath);
    if (!destFile.parent.existsSync()) {
      destFile.parent.createSync(recursive: true);
    }
    destFile.writeAsBytesSync(entry.data);

    final maskedMode = entry.mode & 0x1FF;
    final effectiveMode = ArchiveUtil.determineEffectiveMode(
      entry.name,
      entry.data,
      maskedMode,
    );
    if (!Platform.isWindows) {
      PosixFfi.chmod(destFile.path, effectiveMode);
    }
    _applyEntryLastModified(destFile, entry.lastModTime);
  }

  static void _deleteExistingEntitySync(String destPath) {
    final type = FileSystemEntity.typeSync(destPath, followLinks: false);
    if (type == FileSystemEntityType.link) {
      Link(destPath).deleteSync();
    } else if (type == FileSystemEntityType.file) {
      File(destPath).deleteSync();
    } else if (type == FileSystemEntityType.directory) {
      Directory(destPath).deleteSync(recursive: true);
    }
  }

  static void _applyEntryLastModified(File destFile, int lastModTime) {
    if (lastModTime <= 0) return;
    try {
      destFile.setLastModifiedSync(
        DateTime.fromMillisecondsSinceEpoch(lastModTime * 1000, isUtc: true),
      );
    } catch (_) {}
  }

  /// Prepares the Flutter SDK and runs complete multi-host matrix precaching.
  static Future<FlutterPrecacheResult> prepareAndPrecache({
    required Directory sdkDir,
    String? checkoutRef,
    bool allPlatforms = true,
    bool allTargets = true,
    bool force = false,
    bool noFuchsia = true,
    ProgressViewModel? progress,
    HttpClient? httpClient,
    String? storageBaseUrl,
    List<String>? hostMatrix,
    List<String>? dartSdkMatrix,
    ProcessRunner? processRunner,
    bool skipToolingBootstrap = false,
    bool skipStandardPrecache = false,
    bool skipMatrixExpansion = false,
    bool skipDartSdkPrecache = false,
  }) async {
    final sw = clock.stopwatch()..start();
    final runner = processRunner ?? Process.run;

    if (!sdkDir.existsSync()) {
      throw FileSystemException('SDK directory does not exist', sdkDir.path);
    }

    if (checkoutRef != null && checkoutRef.trim().isNotEmpty) {
      await _checkoutAndCleanSdkCache(
        sdkDir: sdkDir,
        checkoutRef: checkoutRef,
        force: force,
        runner: runner,
        progress: progress,
      );
    }

    final standardPrecacheSucceeded = await _bootstrapAndRunStandardPrecache(
      sdkDir: sdkDir,
      allPlatforms: allPlatforms,
      allTargets: allTargets,
      force: force,
      noFuchsia: noFuchsia,
      skipToolingBootstrap: skipToolingBootstrap,
      skipStandardPrecache: skipStandardPrecache,
      runner: runner,
      progress: progress,
    );

    final engineRevision = readEngineRevision(
      sdkDir,
      allowScriptExecution: true,
    );
    final state = _MatrixExpansionState();

    if (!skipMatrixExpansion) {
      await _expandMatricesIfPossible(
        sdkDir: sdkDir,
        engineRevision: engineRevision,
        allPlatforms: allPlatforms,
        allTargets: allTargets,
        force: force,
        standardPrecacheSucceeded: standardPrecacheSucceeded,
        skipDartSdkPrecache: skipDartSdkPrecache,
        hostMatrix: hostMatrix,
        dartSdkMatrix: dartSdkMatrix,
        storageBaseUrl: storageBaseUrl,
        httpClient: httpClient,
        progress: progress,
        state: state,
      );
    }

    if (state.recordedPackageSizes.isNotEmpty) {
      SourcePackageResolver.saveIngestionSourcePackages(
        sdkDir,
        state.recordedPackageSizes,
      );
    }

    sw.stop();
    return FlutterPrecacheResult(
      engineRevision: engineRevision,
      precachedPlatforms: state.precached,
      downloadedPlatforms: state.downloaded,
      skippedPlatforms: state.skipped,
      failedPlatforms: state.failed,
      totalFilesExtracted: state.totalFiles,
      totalBytesDownloaded: state.totalBytes,
      duration: sw.elapsed,
    );
  }

  static Future<void> _checkoutAndCleanSdkCache({
    required Directory sdkDir,
    required String checkoutRef,
    required bool force,
    required ProcessRunner runner,
    required ProgressViewModel? progress,
  }) async {
    final validRef = _validateCheckoutRef(checkoutRef);
    final previousEngineRev =
        _readCachedEngineRevision(sdkDir) ?? _readSourceEngineRevision(sdkDir);
    await _tryFetchTagsIfRemoteConfigured(
      sdkDir: sdkDir,
      runner: runner,
      progress: progress,
    );
    progress?.log('🌿 [FlutterPrecacher] Checking out git ref: $validRef');

    final gitResult = await runner('git', [
      'checkout',
      validRef,
    ], workingDirectory: sdkDir.path);
    if (gitResult.exitCode != 0) {
      throw ProcessException(
        'git',
        ['checkout', validRef],
        'Git checkout failed (exit ${gitResult.exitCode}): ${gitResult.stderr}\n${gitResult.stdout}',
        gitResult.exitCode,
      );
    }

    final cacheDir = Directory(p.join(sdkDir.path, 'bin', 'cache'));
    if (!cacheDir.existsSync()) return;

    final nextEngineRev = _readSourceEngineRevision(sdkDir);
    if (force ||
        (previousEngineRev != null &&
            nextEngineRev != null &&
            previousEngineRev != nextEngineRev)) {
      progress?.log(
        '🧹 [FlutterPrecacher] Engine revision changed ($previousEngineRev -> $nextEngineRev); cleaning bin/cache...',
      );
      try {
        cacheDir.deleteSync(recursive: true);
      } catch (_) {}
      return;
    }

    for (final staleFile in const [
      'flutter.version.json',
      'flutter_tools.dill',
      'flutter_tools.snapshot',
      'flutter_tools.stamp',
    ]) {
      final f = File(p.join(cacheDir.path, staleFile));
      if (f.existsSync()) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
  }

  /// Fetches upstream git tags when [sdkDir] has a configured git remote so
  /// detached-HEAD checkouts compute accurate `GitTagVersion` strings instead
  /// of `0.0.0-unknown` or stale release tags.
  static Future<void> _tryFetchTagsIfRemoteConfigured({
    required Directory sdkDir,
    required ProcessRunner runner,
    required ProgressViewModel? progress,
  }) async {
    if (FileSystemEntity.typeSync(p.join(sdkDir.path, '.git')) ==
        FileSystemEntityType.notFound) {
      return;
    }

    String? targetRemote;
    try {
      final remoteRes = await runner('git', [
        'remote',
      ], workingDirectory: sdkDir.path);
      if (remoteRes.exitCode != 0) return;
      final remotes = const LineSplitter()
          .convert(remoteRes.stdout.toString())
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (remotes.isEmpty) return;
      if (remotes.contains('origin')) {
        targetRemote = 'origin';
      } else if (remotes.contains('upstream')) {
        targetRemote = 'upstream';
      } else {
        targetRemote = remotes.first;
      }
    } catch (_) {
      return;
    }

    progress?.log(
      '🏷️  [FlutterPrecacher] Fetching upstream git tags from $targetRemote...',
    );
    try {
      await runner('git', [
        'fetch',
        '--tags',
        '--force',
        '--quiet',
        targetRemote,
      ], workingDirectory: sdkDir.path);
    } catch (_) {}
  }

  static Future<bool> _bootstrapAndRunStandardPrecache({
    required Directory sdkDir,
    required bool allPlatforms,
    required bool allTargets,
    required bool force,
    required bool noFuchsia,
    required bool skipToolingBootstrap,
    required bool skipStandardPrecache,
    required ProcessRunner runner,
    required ProgressViewModel? progress,
  }) async {
    final flutterExe = findFlutterExecutable(sdkDir);
    if (!File(flutterExe).existsSync()) return false;

    if (!Platform.isWindows) {
      PosixFfi.chmod(flutterExe, 0x1ED);
    }

    if (!skipToolingBootstrap) {
      progress?.log(
        '🔨 [FlutterPrecacher] Bootstrapping Flutter tooling (--version)...',
      );
      final versionResult = await runner(flutterExe, [
        '--version',
      ], workingDirectory: sdkDir.path);
      if (versionResult.exitCode != 0) {
        progress?.log('⚠️ Flutter bootstrap warning: ${versionResult.stderr}');
      }
    }

    if (skipStandardPrecache) return false;

    final precacheArgs = <String>[
      'precache',
      if (allPlatforms || allTargets) '--all-platforms',
      if (force) '--force',
      if (noFuchsia) '--no-fuchsia',
    ];
    progress?.log(
      '📦 [FlutterPrecacher] Running standard precache: flutter ${precacheArgs.join(" ")}',
    );
    final precacheResult = await runner(
      flutterExe,
      precacheArgs,
      workingDirectory: sdkDir.path,
    );
    if (precacheResult.exitCode != 0) {
      progress?.log('⚠️ Flutter precache warning: ${precacheResult.stderr}');
      return false;
    }

    _stampHostEngineAfterStandardPrecache(sdkDir);
    return true;
  }

  static void _stampHostEngineAfterStandardPrecache(Directory sdkDir) {
    final hostRev = readEngineRevision(sdkDir, allowScriptExecution: true);
    if (hostRev == null || hostRev.isEmpty) return;
    final hostDir = _resolvePlatformCacheDir(
      sdkDir,
      'engine',
      currentHostPlatform(),
    );
    if (hostDir.existsSync()) {
      File(p.join(hostDir.path, kEngineStampFilename))
          .writeAsStringSync(hostRev);
    }
  }

  static Future<void> _expandMatricesIfPossible({
    required Directory sdkDir,
    required String? engineRevision,
    required bool allPlatforms,
    required bool allTargets,
    required bool force,
    required bool standardPrecacheSucceeded,
    required bool skipDartSdkPrecache,
    required List<String>? hostMatrix,
    required List<String>? dartSdkMatrix,
    required String? storageBaseUrl,
    required HttpClient? httpClient,
    required ProgressViewModel? progress,
    required _MatrixExpansionState state,
  }) async {
    if (engineRevision == null || engineRevision.isEmpty) {
      progress?.log(
        '⚠️ [FlutterPrecacher] Engine revision could not be determined. '
        'Skipping Multi-Host Matrix Expansion.',
      );
      return;
    }

    final enginePlatforms =
        hostMatrix ??
        ((allPlatforms || allTargets)
            ? kDefaultHostMatrix
            : [currentHostPlatform()]);
    final dartPlatforms =
        dartSdkMatrix ??
        (hostMatrix ??
            ((allPlatforms || allTargets)
                ? kDefaultDartSdkMatrix
                : [currentHostPlatform()]));

    // Validate all platform identifiers upfront (`[HIGH-1]`) before any HTTP or disk actions.
    for (final pName in [
      ...enginePlatforms,
      if (!skipDartSdkPrecache) ...dartPlatforms,
    ]) {
      _resolvePlatformCacheDir(sdkDir, 'engine', pName);
    }

    progress?.log(
      '🌐 [FlutterPrecacher] Expanding Multi-Host Matrix for engine revision: $engineRevision',
    );

    final client = httpClient ?? HttpClient();
    final shouldCloseClient = httpClient == null;
    try {
      for (final platform in enginePlatforms) {
        await _expandSingleEnginePlatform(
          sdkDir: sdkDir,
          platform: platform,
          engineRevision: engineRevision,
          force: force,
          standardPrecacheSucceeded: standardPrecacheSucceeded,
          storageBaseUrl: storageBaseUrl,
          client: client,
          progress: progress,
          state: state,
        );
      }

      if (!skipDartSdkPrecache) {
        for (final platform in dartPlatforms) {
          await _expandSingleDartSdkPlatform(
            sdkDir: sdkDir,
            platform: platform,
            engineRevision: engineRevision,
            force: force,
            storageBaseUrl: storageBaseUrl,
            client: client,
            progress: progress,
            state: state,
          );
        }
      }
    } finally {
      if (shouldCloseClient) {
        client.close(force: true);
      }
    }
  }

  static Future<void> _expandSingleEnginePlatform({
    required Directory sdkDir,
    required String platform,
    required String engineRevision,
    required bool force,
    required bool standardPrecacheSucceeded,
    required String? storageBaseUrl,
    required HttpClient client,
    required ProgressViewModel? progress,
    required _MatrixExpansionState state,
  }) async {
    final canonical = canonicalPlatformName(platform);
    final targetDir = _resolvePlatformCacheDir(sdkDir, 'engine', canonical);

    final alreadyCached = isPlatformPrecached(
      sdkDir,
      canonical,
      engineRevision: engineRevision,
    );
    if (alreadyCached &&
        (!force ||
            (standardPrecacheSucceeded &&
                canonical == currentHostPlatform()))) {
      try {
        File(p.join(targetDir.path, kEngineStampFilename))
            .writeAsStringSync(engineRevision);
      } catch (_) {}
      progress?.log('   ⏭️ Platform $canonical already precached.');
      state.precached.add(canonical);
      state.skipped.add(canonical);
      return;
    }

    final urlStr = constructArtifactUrl(
      engineRevision: engineRevision,
      platform: canonical,
      storageBaseUrl: storageBaseUrl,
    );
    try {
      final extractedCount = await _downloadAndExtractPlatformArchive(
        urlStr: urlStr,
        packageSizeKey: '$canonical/artifacts.zip',
        downloadLabel: 'engine artifacts for $canonical',
        extractLabel: canonical,
        targetDir: targetDir,
        engineRevision: engineRevision,
        client: client,
        progress: progress,
        state: state,
      );

      if (canonical == 'linux-x64' || canonical == 'linux-arm64') {
        await _tryOverlayLinuxGtkArtifacts(
          canonical: canonical,
          engineRevision: engineRevision,
          storageBaseUrl: storageBaseUrl,
          targetDir: targetDir,
          client: client,
          progress: progress,
          state: state,
        );
      }

      state.precached.add(canonical);
      state.downloaded.add(canonical);
      progress?.log(
        '   ✅ $canonical extracted cleanly ($extractedCount files).',
      );
    } catch (e) {
      progress?.log('   ⚠️ Failed to precache engine for $canonical: $e');
      state.failed[canonical] = e.toString();
    }
  }

  static Future<int> _downloadAndExtractPlatformArchive({
    required String urlStr,
    required String packageSizeKey,
    required String downloadLabel,
    required String extractLabel,
    required Directory targetDir,
    required String engineRevision,
    required HttpClient client,
    required ProgressViewModel? progress,
    required _MatrixExpansionState state,
  }) async {
    progress?.log('   ⬇️ Downloading $downloadLabel ($urlStr)...');
    final bytes = await downloadArtifact(
      Uri.parse(urlStr),
      httpClient: client,
      progress: progress,
    );
    state.totalBytes += bytes.length;
    state.recordedPackageSizes[packageSizeKey] = bytes.length;

    _recreateDirectoryCleanly(targetDir);
    progress?.log(
      '   📦 Extracting $extractLabel (${(bytes.length / (1024 * 1024)).toStringAsFixed(2)} MB)...',
    );
    final extractedCount = await extractEngineArtifacts(
      archiveBytes: bytes,
      targetDir: targetDir,
      engineRevision: engineRevision,
      progress: progress,
    );
    state.totalFiles += extractedCount;
    return extractedCount;
  }

  static Future<void> _tryOverlayLinuxGtkArtifacts({
    required String canonical,
    required String engineRevision,
    required String? storageBaseUrl,
    required Directory targetDir,
    required HttpClient client,
    required ProgressViewModel? progress,
    required _MatrixExpansionState state,
  }) async {
    final gtkArchiveRel = '$canonical-debug/$canonical-flutter-gtk.zip';
    final gtkUrlStr = constructArtifactUrl(
      engineRevision: engineRevision,
      platform: '$canonical-debug',
      artifactName: '$canonical-flutter-gtk.zip',
      storageBaseUrl: storageBaseUrl,
    );
    try {
      final gtkBytes = await downloadArtifact(
        Uri.parse(gtkUrlStr),
        httpClient: client,
        progress: progress,
      );
      state.totalBytes += gtkBytes.length;
      state.recordedPackageSizes[gtkArchiveRel] = gtkBytes.length;
      await extractEngineArtifacts(
        archiveBytes: gtkBytes,
        targetDir: targetDir,
        engineRevision: engineRevision,
        progress: progress,
      );
    } catch (_) {}
  }

  static Future<void> _expandSingleDartSdkPlatform({
    required Directory sdkDir,
    required String platform,
    required String engineRevision,
    required bool force,
    required String? storageBaseUrl,
    required HttpClient client,
    required ProgressViewModel? progress,
    required _MatrixExpansionState state,
  }) async {
    final canonical = canonicalPlatformName(platform);
    final targetDir = _resolvePlatformCacheDir(sdkDir, 'dart-sdk', canonical);

    final alreadyCached = isDartSdkPlatformPrecached(
      sdkDir,
      canonical,
      engineRevision: engineRevision,
    );
    if (alreadyCached && !force) {
      progress?.log('   ⏭️ Dart SDK $canonical already precached.');
      state.precached.add('dart-sdk-$canonical');
      state.skipped.add('dart-sdk-$canonical');
      return;
    }

    final urlStr = constructDartSdkUrl(
      engineRevision: engineRevision,
      platform: canonical,
      storageBaseUrl: storageBaseUrl,
    );
    try {
      final extractedCount = await _downloadAndExtractPlatformArchive(
        urlStr: urlStr,
        packageSizeKey: 'dart-sdk-$canonical.zip',
        downloadLabel: 'Dart SDK for $canonical',
        extractLabel: 'Dart SDK $canonical',
        targetDir: targetDir,
        engineRevision: engineRevision,
        client: client,
        progress: progress,
        state: state,
      );

      state.precached.add('dart-sdk-$canonical');
      state.downloaded.add('dart-sdk-$canonical');
      progress?.log(
        '   ✅ Dart SDK $canonical extracted cleanly ($extractedCount files).',
      );
    } catch (e) {
      progress?.log('   ⚠️ Failed to precache Dart SDK for $canonical: $e');
      state.failed['dart-sdk-$canonical'] = e.toString();
    }
  }

  static void _recreateDirectoryCleanly(Directory targetDir) {
    if (targetDir.existsSync()) {
      try {
        targetDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

class _MatrixExpansionState {
  final List<String> precached = [];
  final List<String> downloaded = [];
  final List<String> skipped = [];
  final Map<String, String> failed = {};
  final Map<String, int> recordedPackageSizes = {};
  int totalFiles = 0;
  int totalBytes = 0;
}
