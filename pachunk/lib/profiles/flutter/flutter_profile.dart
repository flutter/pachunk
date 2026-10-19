import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../../common/project_profile.dart';
import '../../common/tracing.dart';
import '../../common/yaml_profile.dart';
import '../../manifest_model.dart';
import '../../src/ffi/native_library_loader.dart'
    show parseRunfilesManifestEntry;

/// Resolves and loads `flutter_profile.yaml`.
YamlProjectProfile _loadFlutterYamlProfile() {
  final fromPackageUri = _tryResolvePackageProfile();
  if (fromPackageUri != null) return fromPackageUri;

  for (final cand in _candidateProfilePaths()) {
    final file = File(cand);
    if (file.existsSync()) {
      return YamlProjectProfile.fromFile(file);
    }
  }

  final globalFile = PachunkHome.resolveProfileFile('flutter');
  if (globalFile != null) {
    return YamlProjectProfile.fromFile(globalFile);
  }

  throw StateError('Unable to locate flutter_profile.yaml');
}

YamlProjectProfile? _tryResolvePackageProfile() {
  try {
    final resolvedUri = Isolate.resolvePackageUriSync(
      Uri.parse('package:pachunk/profiles/flutter/flutter_profile.yaml'),
    );
    if (resolvedUri != null) {
      final file = File.fromUri(resolvedUri);
      if (file.existsSync()) {
        return YamlProjectProfile.fromFile(file);
      }
    }
  } catch (_) {}
  return null;
}

List<String> _candidateProfilePaths() {
  final env = Platform.environment;
  final runfiles = env['RUNFILES_DIR'];
  final workspace = env['BUILD_WORKSPACE_DIRECTORY'];
  final exePath = Platform.resolvedExecutable;
  final exeDir = File(exePath).parent.path;
  String? scriptDir;
  try {
    if (Platform.script.scheme == 'file') {
      scriptDir = File.fromUri(Platform.script).parent.path;
    }
  } catch (_) {}

  final manifestProfile = _resolveFromRunfilesManifest(
    '_main/pachunk/lib/profiles/flutter/flutter_profile.yaml',
    exePath,
    env,
  );

  return [
    if (runfiles != null) ...[
      p.join(
        runfiles,
        '_main',
        'pachunk',
        'lib',
        'profiles',
        'flutter',
        'flutter_profile.yaml',
      ),
      p.join(
        runfiles,
        'pachunk',
        'lib',
        'profiles',
        'flutter',
        'flutter_profile.yaml',
      ),
    ],
    if (manifestProfile != null) manifestProfile,
    p.join(
      '$exePath.runfiles',
      '_main',
      'pachunk',
      'lib',
      'profiles',
      'flutter',
      'flutter_profile.yaml',
    ),
    p.join(exeDir, '../lib/profiles/flutter/flutter_profile.yaml'),
    p.join(exeDir, 'lib/profiles/flutter/flutter_profile.yaml'),
    if (workspace != null)
      p.join(workspace, 'pachunk/lib/profiles/flutter/flutter_profile.yaml'),
    'lib/profiles/flutter/flutter_profile.yaml',
    'pachunk/lib/profiles/flutter/flutter_profile.yaml',
    '../lib/profiles/flutter/flutter_profile.yaml',
    if (scriptDir != null) ...[
      p.join(scriptDir, '../lib/profiles/flutter/flutter_profile.yaml'),
      p.join(scriptDir, 'lib/profiles/flutter/flutter_profile.yaml'),
    ],
  ];
}

String? _resolveFromRunfilesManifest(
  String logicalKey,
  String exePath,
  Map<String, String> env,
) {
  final manifestPaths = <String>[
    if (env['RUNFILES_MANIFEST_FILE'] case final mf? when mf.isNotEmpty) mf,
    '$exePath.runfiles_manifest',
    '$exePath.runfiles/MANIFEST',
  ];
  for (final mp in manifestPaths) {
    final file = File(mp);
    if (!file.existsSync()) continue;
    try {
      for (final line in file.readAsLinesSync()) {
        final entry = parseRunfilesManifestEntry(line);
        if (entry != null && entry.key == logicalKey) {
          return entry.target;
        }
      }
    } catch (_) {}
  }
  return null;
}

/// Classifier for Flutter SDK artifacts backed by `flutter_profile.yaml`.
class FlutterArtifactClassifier extends YamlArtifactClassifier {
  const FlutterArtifactClassifier() : super.deferred();

  @override
  YamlProfileSpec get spec => FlutterProjectProfile.yamlProfile.spec;

  static StagingPathResolution? resolveStagingDartSdkPath(String relPath) =>
      FlutterProjectProfile.yamlProfile.classifier.resolveStagingPath(relPath);
}

/// Pre-ingest filtering and multi-line `run:` hooks for the Flutter SDK
/// backed by `flutter_profile.yaml`.
class FlutterIngestHooks extends YamlIngestHooks {
  const FlutterIngestHooks() : super.deferred();

  @override
  YamlProfileSpec get spec => FlutterProjectProfile.yamlProfile.spec;

  @override
  YamlArtifactClassifier get classifier => const FlutterArtifactClassifier();

  static PathFilter get kDefaultFilter =>
      FlutterProjectProfile.yamlProfile.spec.filters.ingestDefaultFilter;

  static PathFilter get kDefaultStripCacheFilter =>
      FlutterProjectProfile.yamlProfile.spec.filters.ingestStripCacheFilter;

  static PathFilter get kTrimmedFilter =>
      FlutterProjectProfile.yamlProfile.spec.filters.ingestTrimFilter;

  static PathFilter get kTrimmedStripCacheFilter =>
      FlutterProjectProfile.yamlProfile.spec.filters.ingestTrimStripCacheFilter;

  static bool isTrimmedPathAllowed(
    String relPath, {
    required bool stripCache,
  }) => FlutterProjectProfile.yamlProfile.ingestHooks.isPathAllowed(
    relPath,
    trim: true,
    stripCache: stripCache,
  );

  /// Executes the `generate_flutter_version_json` multi-line `run:` command from
  /// `flutter_profile.yaml`.
  static Future<Map<String, dynamic>> extractOrGenerateVersionMetadata(
    Directory root,
    String version, {
    String? channel,
  }) async {
    final cmd = FlutterProjectProfile
        .yamlProfile
        .spec
        .trimMutations
        .preIngestCommands
        .firstWhere((c) => c.name == 'generate_flutter_version_json');
    final tmpSynth = Directory.systemTemp.createTempSync('flutter_ver_meta_');
    try {
      final absRoot = root.absolute;
      await runYamlCommand(
        runScript: cmd.run,
        runWindowsScript: cmd.runWindows,
        workingDirectory: absRoot.path,
        environment: {
          ...Platform.environment,
          'PACHUNK_SOURCE_DIR': absRoot.path,
          'PACHUNK_SYNTHETIC_DIR': tmpSynth.path,
          'PACHUNK_VERSION': version,
          if (channel != null && channel.isNotEmpty) 'PACHUNK_CHANNEL': channel,
          'PACHUNK_STRATEGY': 'sealed',
          'PACHUNK_TRIM': 'true',
          'PACHUNK_STRIP_CACHE': 'false',
          'PACHUNK_DART_EXECUTABLE': resolveHostDartExecutable(),
        },
      );
      final outFile = File(
        p.join(tmpSynth.path, 'bin', 'cache', 'flutter.version.json'),
      );
      if (outFile.existsSync()) {
        final decoded = jsonDecode(outFile.readAsStringSync());
        if (decoded is Map<String, dynamic>) {
          return decoded;
        }
      }
    } finally {
      if (tmpSynth.existsSync()) {
        try {
          tmpSynth.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
    return {'frameworkVersion': version, 'flutterVersion': version};
  }

  static const List<({String hostOs, String hostArch})> _kDartSdkHosts = [
    (hostOs: 'macos', hostArch: 'x64'),
    (hostOs: 'macos', hostArch: 'arm64'),
    (hostOs: 'linux', hostArch: 'x64'),
    (hostOs: 'linux', hostArch: 'arm64'),
    (hostOs: 'linux', hostArch: 'riscv64'),
    (hostOs: 'windows', hostArch: 'x64'),
    (hostOs: 'windows', hostArch: 'arm64'),
  ];

  static const List<({String hostOs, String hostArch, String dirPrefix})>
  _kEngineHosts = [
    (hostOs: 'macos', hostArch: 'x64', dirPrefix: 'darwin-x64'),
    (hostOs: 'macos', hostArch: 'arm64', dirPrefix: 'darwin-arm64'),
    (hostOs: 'linux', hostArch: 'x64', dirPrefix: 'linux-x64'),
    (hostOs: 'linux', hostArch: 'arm64', dirPrefix: 'linux-arm64'),
    (hostOs: 'windows', hostArch: 'x64', dirPrefix: 'windows-x64'),
    (hostOs: 'windows', hostArch: 'arm64', dirPrefix: 'windows-arm64'),
  ];

  /// Construct deterministic GCS download URLs for all 7 host Dart SDK archives.
  static Map<({String hostOs, String hostArch}), String> synthesizeDartSdkUrls({
    required String dartSdkVersion,
    String gcsBaseUrl =
        'https://storage.googleapis.com/dart-archive/channels/stable/raw',
  }) => {
    for (final h in _kDartSdkHosts)
      h: '$gcsBaseUrl/$dartSdkVersion/sdk/dartsdk-${h.hostOs}-${h.hostArch}-release.zip',
  };

  /// Construct deterministic GCS engine download URLs across host matrices.
  static Map<({String hostOs, String hostArch}), String>
  synthesizeEngineArtifactUrls({
    required String engineRevision,
    String gcsBaseUrl =
        'https://storage.googleapis.com/flutter_infra_release/flutter',
  }) => {
    for (final h in _kEngineHosts)
      (hostOs: h.hostOs, hostArch: h.hostArch):
          '$gcsBaseUrl/$engineRevision/${h.dirPrefix}/artifacts.zip',
  };
}

/// Client hooks and post-sync `run:` warmup commands for the Flutter SDK
/// backed by `flutter_profile.yaml`.
class FlutterClientHooks extends YamlClientHooks {
  const FlutterClientHooks() : super.deferred();

  @override
  YamlProfileSpec get spec => FlutterProjectProfile.yamlProfile.spec;

  @override
  YamlArtifactClassifier get classifier => const FlutterArtifactClassifier();

  static PathFilter get kDefaultClientFilter =>
      FlutterProjectProfile.yamlProfile.spec.filters.clientDefaultFilter;

  /// Executes the `warmup_flutter_tools_snapshot` generated artifact rule from
  /// `flutter_profile.yaml`.
  static Future<bool> warmupFlutterToolsSnapshot({
    required Directory targetDir,
    TraceRecorder? tracer,
    String? dartExeOverride,
  }) {
    final rule = FlutterProjectProfile.yamlProfile.spec.generatedArtifacts
        .firstWhere((r) => r.outputPath == 'bin/cache/flutter_tools.snapshot');
    return YamlClientHooks.executeGeneratedArtifactRule(
      rule: rule,
      targetDir: targetDir,
      tracer: tracer,
      extraEnv: {
        if (dartExeOverride != null)
          'PACHUNK_DART_EXE_OVERRIDE': dartExeOverride,
      },
    );
  }
}

/// Complete [ProjectProfile] for Flutter SDK distribution backed by `flutter_profile.yaml`.
class FlutterProjectProfile extends YamlProjectProfile {
  static final YamlProjectProfile yamlProfile = _loadFlutterYamlProfile();

  const FlutterProjectProfile()
    : super.deferred(
        id: 'flutter',
        classifier: const FlutterArtifactClassifier(),
        ingestHooks: const FlutterIngestHooks(),
        clientHooks: const FlutterClientHooks(),
      );

  @override
  YamlProfileSpec get spec => yamlProfile.spec;

  @override
  String? get sourcePath => yamlProfile.sourcePath;

  /// Evaluates `detection.root_markers` in `flutter_profile.yaml`.
  static bool looksLikeFlutterRoot(Directory dir) =>
      yamlProfile.matchesDirectory(dir);

  /// Evaluates `detection.manifest_markers` in `flutter_profile.yaml`.
  static bool looksLikeFlutterManifest(ReleaseManifest manifest) =>
      yamlProfile.matchesManifest(manifest);
}
