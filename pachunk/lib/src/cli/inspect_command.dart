// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import 'package:pachunk/client/component_state.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/common/artifact_inspector.dart';
import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/sharded_manifest_codec.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/cli/patch_cli_runner.dart'
    show
        addCoalesceGapOption,
        addComponentFilterOptions,
        parseCoalesceGap,
        parseComponentFilter;

/// Command for inspecting packfile and manifest internals, verifying chunk
/// contiguity and routing streams, or estimating client download and local
/// chunk reuse costs.
final class InspectCommand extends Command<void> {
  @override
  final String name = 'inspect';

  @override
  final String description =
      'Inspect packfile/manifest internals, verify contiguity and streams, or estimate client cost.';

  @override
  String get invocation =>
      '${runner?.executableName ?? 'pachunk'} $name <target> [sdk_dir] [arguments]';

  final void Function(String) _writeln;

  InspectCommand([void Function(String)? writeln])
    : _writeln = writeln ?? stdout.writeln {
    argParser
      ..addFlag(
        'json',
        negatable: false,
        help: 'Emit machine-readable JSON output.',
      )
      ..addOption(
        'manifest',
        abbr: 'm',
        help: 'Path to companion manifest (.fb.zst, .fb, or .json) when target is a packfile, or explicit target manifest override.',
      )
      ..addOption(
        'from',
        help: 'Source manifest file, version, or local SDK directory to estimate delta from (Mode 2).',
      )
      ..addOption(
        'sdk-dir',
        help: 'Local SDK directory to scan or auto-detect current installed version from.',
      )
      ..addOption(
        'server',
        abbr: 's',
        help: 'Base URL or local directory of the pack server for fetching version manifests (Mode 2).',
      )
      ..addFlag(
        'cold',
        negatable: false,
        help: 'Estimate cold-install cost from zero local chunks (Mode 2).',
      )
      ..addFlag(
        'client',
        negatable: false,
        help: 'Force Mode 2 client cost estimation even if no --from/--cold is specified.',
      );
    addCoalesceGapOption(argParser);
    addComponentFilterOptions(argParser);
  }

  static const _kFilterOptionNames = [
    'preset',
    'cache-only',
    'host',
    'android-abi',
    'filter',
    'android',
    'ios',
    'web',
    'linux',
    'windows',
    'macos',
    'android-arm64',
    'android-arm',
    'android-x64',
    'android-x86',
    'android-all-abis',
    'include-debug-symbols',
    'include-windows-pdbs',
    'include-macos-dsym',
    'include-ios-dsym',
  ];

  static bool _hasAnyFilterParsed(ArgResults? results) {
    if (results == null) return false;
    for (final opt in _kFilterOptionNames) {
      if (results.options.contains(opt) && results.wasParsed(opt)) {
        return true;
      }
    }
    return false;
  }

  Directory? _resolveEffectiveSdkDir(String? sdkDirOpt, String? fromOpt) {
    if (sdkDirOpt != null) return Directory(sdkDirOpt);
    if (fromOpt != null && Directory(fromOpt).existsSync()) {
      return Directory(fromOpt);
    }
    if (_hasSdkIndicators(Directory.current)) {
      return Directory.current;
    }
    return null;
  }

  String? _validateAndResolveSdkDirOpt(List<String> rest, String? fromOpt) {
    final positionalSdkDir = rest.length > 1 ? rest[1] : null;
    final explicitSdkDirOpt = argResults?['sdk-dir'] as String?;
    if (positionalSdkDir != null && explicitSdkDirOpt != null) {
      usageException('Cannot specify both positional <sdk_dir> and --sdk-dir.');
    }
    final sdkDirOpt = explicitSdkDirOpt ?? positionalSdkDir;
    if (sdkDirOpt != null) {
      if (fromOpt != null) {
        usageException('Cannot specify both <sdk_dir>/--sdk-dir and --from.');
      }
      if (!Directory(sdkDirOpt).existsSync()) {
        usageException('SDK directory not found: $sdkDirOpt');
      }
    }
    return sdkDirOpt;
  }

  @override
  Future<void> run() async {
    final rest = argResults?.rest ?? const <String>[];
    if (rest.isEmpty) {
      usageException('Missing target packfile, manifest, or version.');
    }
    if (rest.length > 2) {
      usageException(
        'Unexpected extra positional arguments: ${rest.skip(2).join(' ')}',
      );
    }

    final target = rest.first;
    final isJson = argResults?['json'] as bool? ?? false;
    final isCold = argResults?['cold'] as bool? ?? false;
    final isClient = argResults?['client'] as bool? ?? false;
    final fromOpt = argResults?['from'] as String?;
    final sdkDirOpt = _validateAndResolveSdkDirOpt(rest, fromOpt);
    final serverOpt = argResults?['server'] as String?;
    final manifestOpt = argResults?['manifest'] as String?;
    final coalesceGap = parseCoalesceGap(argResults);

    final hasFilter = _hasAnyFilterParsed(argResults);
    final wantMode2 =
        isClient || isCold || fromOpt != null || sdkDirOpt != null || hasFilter;
    final effectiveSdkDir = _resolveEffectiveSdkDir(sdkDirOpt, fromOpt);

    if (_isPackTarget(target)) {
      await _handlePackfileTarget(
        target: target,
        manifestOpt: manifestOpt,
        fromOpt: fromOpt,
        sdkDirOpt: sdkDirOpt,
        serverOpt: serverOpt,
        wantMode2: wantMode2,
        isCold: isCold,
        isJson: isJson,
        coalesceGap: coalesceGap,
        effectiveSdkDir: effectiveSdkDir,
      );
      return;
    }

    if (File(target).existsSync()) {
      await _handleManifestFileTarget(
        targetFile: File(target),
        fromOpt: fromOpt,
        sdkDirOpt: sdkDirOpt,
        serverOpt: serverOpt,
        wantMode2: wantMode2,
        isCold: isCold,
        isJson: isJson,
        coalesceGap: coalesceGap,
        effectiveSdkDir: effectiveSdkDir,
      );
      return;
    }

    await _handleVersionTarget(
      version: target,
      manifestOpt: manifestOpt,
      fromOpt: fromOpt,
      sdkDirOpt: sdkDirOpt,
      serverOpt: serverOpt,
      isCold: isCold,
      isJson: isJson,
      coalesceGap: coalesceGap,
      effectiveSdkDir: effectiveSdkDir,
    );
  }

  bool _isPackTarget(String target) =>
      target.endsWith('.pack') ||
      (File(target).existsSync() && target.endsWith('.pack'));

  Future<void> _handlePackfileTarget({
    required String target,
    required String? manifestOpt,
    required String? fromOpt,
    required String? sdkDirOpt,
    required String? serverOpt,
    required bool wantMode2,
    required bool isCold,
    required bool isJson,
    required int coalesceGap,
    required Directory? effectiveSdkDir,
  }) async {
    final packFile = File(target);
    if (!packFile.existsSync()) {
      throw FileSystemException('Packfile not found: $target', target);
    }

    final File? companionFile;
    if (manifestOpt != null) {
      companionFile = File(manifestOpt);
      if (!companionFile.existsSync()) {
        throw UsageException('Manifest file not found: $manifestOpt', usage);
      }
    } else {
      companionFile = ArtifactInspector.findCompanionManifest(packFile);
    }

    final diagReport = ArtifactInspector.inspectDiagnostic(
      packFile,
      companionManifestFile: companionFile,
    );

    ClientCostEstimateReport? costReport;
    if (wantMode2) {
      if (companionFile == null || !companionFile.existsSync()) {
        throw UsageException(
          'Client cost estimation on a packfile requires a companion manifest (-m).',
          usage,
        );
      }
      final targetManifest = ManifestConverter.load(companionFile.path);
      final sourceManifest = await _resolveSourceManifest(
        fromOpt: fromOpt,
        sdkDirOpt: sdkDirOpt,
        isCold: isCold,
        serverUrlStr: serverOpt,
      );
      final filter = parseComponentFilter(
        argResults,
        targetDir: effectiveSdkDir,
      );
      final stats = _resolveShardedManifestStats(companionFile, filter);
      costReport = ArtifactInspector.estimateClientCost(
        targetManifest: targetManifest,
        fromManifest: sourceManifest,
        filter: filter,
        manifestWireBytes: stats.wireBytes,
        manifestShardCount: stats.shardCount,
        coalesceGapThreshold: coalesceGap,
      );
    }

    _outputReports(
      isJson: isJson,
      diagReport: diagReport,
      costReport: costReport,
    );
  }

  Future<void> _handleManifestFileTarget({
    required File targetFile,
    required String? fromOpt,
    required String? sdkDirOpt,
    required String? serverOpt,
    required bool wantMode2,
    required bool isCold,
    required bool isJson,
    required int coalesceGap,
    required Directory? effectiveSdkDir,
  }) async {
    if (wantMode2) {
      final targetManifest = ManifestConverter.load(targetFile.path);
      final sourceManifest = await _resolveSourceManifest(
        fromOpt: fromOpt,
        sdkDirOpt: sdkDirOpt,
        isCold: isCold,
        serverUrlStr: serverOpt,
      );
      final filter = parseComponentFilter(
        argResults,
        targetDir: effectiveSdkDir,
      );
      final stats = _resolveShardedManifestStats(targetFile, filter);
      final costReport = ArtifactInspector.estimateClientCost(
        targetManifest: targetManifest,
        fromManifest: sourceManifest,
        filter: filter,
        manifestWireBytes: stats.wireBytes,
        manifestShardCount: stats.shardCount,
        coalesceGapThreshold: coalesceGap,
      );
      _outputReports(isJson: isJson, costReport: costReport);
    } else {
      final diagReport = ArtifactInspector.inspectDiagnostic(targetFile);
      _outputReports(isJson: isJson, diagReport: diagReport);
    }
  }

  Future<void> _handleVersionTarget({
    required String version,
    required String? manifestOpt,
    required String? fromOpt,
    required String? sdkDirOpt,
    required String? serverOpt,
    required bool isCold,
    required bool isJson,
    required int coalesceGap,
    required Directory? effectiveSdkDir,
  }) async {
    final tempDir = Directory.systemTemp.createTempSync('inspect_ver_');
    try {
      File? targetFile;
      if (manifestOpt != null) {
        targetFile = File(manifestOpt);
        if (!targetFile.existsSync()) {
          throw UsageException('Manifest file not found: $manifestOpt', usage);
        }
      } else {
        targetFile = await _resolveVersionManifestWithHttp(
          version: version,
          serverUrlStr: serverOpt,
          tempDir: tempDir,
        );
      }

      if (targetFile == null || !targetFile.existsSync()) {
        throw UsageException(
          'Could not resolve manifest for version "$version". '
          'Provide a local manifest file or pass --manifest / --server.',
          usage,
        );
      }

      final targetManifest = ManifestConverter.load(targetFile.path);
      final sourceManifest = await _resolveSourceManifest(
        fromOpt: fromOpt,
        sdkDirOpt: sdkDirOpt,
        isCold: isCold,
        serverUrlStr: serverOpt,
      );
      final filter = parseComponentFilter(
        argResults,
        targetDir: effectiveSdkDir,
      );
      final stats = _resolveShardedManifestStats(targetFile, filter);
      final costReport = ArtifactInspector.estimateClientCost(
        targetManifest: targetManifest,
        fromManifest: sourceManifest,
        filter: filter,
        manifestWireBytes: stats.wireBytes,
        manifestShardCount: stats.shardCount,
        coalesceGapThreshold: coalesceGap,
      );
      _outputReports(isJson: isJson, costReport: costReport);
    } finally {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
  }

  Future<File?> _resolveVersionManifestWithHttp({
    required String version,
    required String? serverUrlStr,
    required Directory tempDir,
  }) async {
    final local = _resolveManifestFileForVersion(version, serverUrlStr);
    if (local != null) return local;
    return await _fetchHttpManifest(
      version: version,
      serverUrlStr: serverUrlStr,
      tempDir: tempDir,
    );
  }

  static ({int wireBytes, int shardCount}) _resolveShardedManifestStats(
    File file,
    ComponentFilter? filter, {
    ProjectProfile? profile,
  }) {
    if (!file.existsSync()) return (wireBytes: 0, shardCount: 0);
    final effectiveFilter =
        filter ??
        ComponentFilter.all().copyWith(
          hostOs: ComponentFilter.detectHostOs(),
          hostArch: ComponentFilter.detectHostArch(),
          includeDebugSymbols: false,
          includeWindowsPdbs: false,
          includeMacosDsym: false,
          includeIosDsym: true,
        );

    final bytes = file.readAsBytesSync();
    if (ShardedManifestCodec.isSkippablePmsiFrame(bytes)) {
      final dir = ShardedManifestCodec.parseDirectory(bytes);
      final selected = dir.selectShards(effectiveFilter);
      var shardBytes = 0;
      for (final s in selected) {
        shardBytes += s.byteLength;
      }
      return (
        wireBytes: dir.indexFrameBytes + shardBytes,
        shardCount: selected.length,
      );
    }
    try {
      final manifest = ManifestConverter.load(file.path, profile: profile);
      final stats = ShardedManifestCodec.estimateFilteredWireStats(
        manifest,
        effectiveFilter,
        profile: profile,
      );
      return (
        wireBytes: stats.shardedWireSize,
        shardCount: stats.activeShardCount,
      );
    } catch (_) {
      return (wireBytes: file.lengthSync(), shardCount: 1);
    }
  }

  static Future<File?> _fetchHttpManifest({
    required String version,
    required String? serverUrlStr,
    required Directory tempDir,
    ComponentFilter? filter,
  }) async {
    if (serverUrlStr == null) return null;
    if (!serverUrlStr.startsWith('http://') &&
        !serverUrlStr.startsWith('https://')) {
      return null;
    }
    final downloader = PackDownloader();
    try {
      final dest = File(p.join(tempDir.path, 'manifest_$version.fb.zst'));
      return await downloader.fetchManifest(
        serverUrl: Uri.parse(serverUrlStr),
        version: version,
        destinationFile: dest,
        filter: filter,
      );
    } catch (_) {
      return null;
    } finally {
      downloader.close();
    }
  }

  static Future<ReleaseManifest?> _resolveManifestForVersionAsync(
    String version,
    String? serverUrlStr,
  ) async {
    final localManifest = _resolveManifestForVersion(version, serverUrlStr);
    if (localManifest != null) return localManifest;

    final tempDir = Directory.systemTemp.createTempSync('inspect_src_ver_');
    try {
      final file = await _fetchHttpManifest(
        version: version,
        serverUrlStr: serverUrlStr,
        tempDir: tempDir,
      );
      if (file != null && file.existsSync()) {
        return ManifestConverter.load(file.path);
      }
    } finally {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    }
    return null;
  }

  Future<ReleaseManifest?> _resolveSourceManifest({
    required String? fromOpt,
    required String? sdkDirOpt,
    required bool isCold,
    required String? serverUrlStr,
  }) async {
    if (isCold) return null;
    if (fromOpt != null) {
      return await _resolveManifestFromFromOpt(fromOpt, serverUrlStr);
    }
    if (sdkDirOpt != null) {
      return await _resolveManifestFromExplicitSdkDir(sdkDirOpt, serverUrlStr);
    }
    final currentDir = Directory.current;
    if (_hasSdkIndicators(currentDir)) {
      return await _resolveManifestFromSdkDir(currentDir, serverUrlStr);
    }
    return null;
  }

  Future<ReleaseManifest> _resolveManifestFromFromOpt(
    String fromOpt,
    String? serverUrlStr,
  ) async {
    if (File(fromOpt).existsSync()) {
      return ManifestConverter.load(fromOpt);
    }
    if (Directory(fromOpt).existsSync()) {
      final dirManifest = await _resolveManifestFromSdkDir(
        Directory(fromOpt),
        serverUrlStr,
      );
      if (dirManifest != null) return dirManifest;
      throw UsageException(
        'Could not find manifest in SDK directory: $fromOpt',
        usage,
      );
    }
    final verManifest = await _resolveManifestForVersionAsync(
      fromOpt,
      serverUrlStr,
    );
    if (verManifest != null) return verManifest;
    throw UsageException(
      'Unable to resolve source manifest from --from: $fromOpt',
      usage,
    );
  }

  Future<ReleaseManifest> _resolveManifestFromExplicitSdkDir(
    String sdkDirOpt,
    String? serverUrlStr,
  ) async {
    final dir = Directory(sdkDirOpt);
    if (!dir.existsSync()) {
      throw UsageException('SDK directory not found: $sdkDirOpt', usage);
    }
    final dirManifest = await _resolveManifestFromSdkDir(dir, serverUrlStr);
    if (dirManifest != null) return dirManifest;
    throw UsageException(
      'Could not find manifest in SDK directory: $sdkDirOpt',
      usage,
    );
  }

  static bool _hasSdkIndicators(Directory dir) {
    for (final name in const [
      '.version_manifest.fb.zst',
      '.version_manifest.fb',
      '.version_manifest.json',
    ]) {
      if (File(p.join(dir.path, name)).existsSync()) return true;
      if (File(p.join(dir.path, 'bin', 'cache', name)).existsSync()) {
        return true;
      }
    }
    return ComponentStateManager.getStateFile(dir).existsSync() ||
        File(p.join(dir.path, 'version')).existsSync() ||
        File(p.join(dir.path, '.version')).existsSync();
  }

  static Future<ReleaseManifest?> _resolveManifestFromSdkDir(
    Directory sdkDir,
    String? serverUrlStr,
  ) async {
    final embeddedPaths = [
      p.join(sdkDir.path, '.version_manifest.fb.zst'),
      p.join(sdkDir.path, '.version_manifest.fb'),
      p.join(sdkDir.path, '.version_manifest.json'),
      p.join(sdkDir.path, 'bin', 'cache', '.version_manifest.fb.zst'),
      p.join(sdkDir.path, 'bin', 'cache', '.version_manifest.fb'),
      p.join(sdkDir.path, 'bin', 'cache', '.version_manifest.json'),
      p.join(sdkDir.path, 'bin', 'cache', 'pachunk.manifest.fb.zst'),
      p.join(sdkDir.path, '.pachunk_manifest.fb.zst'),
      p.join(sdkDir.path, 'manifest.fb.zst'),
    ];
    for (final path in embeddedPaths) {
      if (File(path).existsSync()) {
        try {
          return ManifestConverter.load(path);
        } catch (_) {}
      }
    }

    final state = ComponentStateManager.load(sdkDir);
    if (state != null && state.installedVersion.isNotEmpty) {
      return await _resolveManifestForVersionAsync(
        state.installedVersion,
        serverUrlStr,
      );
    }

    final versionStr = _readVersionFile(sdkDir);
    if (versionStr != null) {
      return await _resolveManifestForVersionAsync(versionStr, serverUrlStr);
    }
    return null;
  }

  static String? _readVersionFile(Directory sdkDir) {
    for (final name in const ['version', '.version']) {
      final file = File(p.join(sdkDir.path, name));
      if (file.existsSync()) {
        final content = file.readAsStringSync().trim();
        if (content.isNotEmpty) return content;
      }
    }
    return null;
  }

  static ReleaseManifest? _resolveManifestForVersion(
    String version,
    String? serverUrlStr,
  ) {
    final file = _resolveManifestFileForVersion(version, serverUrlStr);
    if (file != null && file.existsSync()) {
      try {
        return ManifestConverter.load(file.path);
      } catch (_) {}
    }
    return null;
  }

  static File? _resolveManifestFileForVersion(
    String version,
    String? serverUrlStr,
  ) {
    final searchDirs = <Directory>[Directory.current];
    if (serverUrlStr != null && Directory(serverUrlStr).existsSync()) {
      searchDirs.add(Directory(serverUrlStr));
    }

    for (final dir in searchDirs) {
      final file = _searchManifestFileInDir(dir, version);
      if (file != null) return file;
    }
    return null;
  }

  static File? _searchManifestFileInDir(Directory dir, String version) {
    final candidates = [
      p.join(dir.path, 'manifests', 'manifest_$version.fb.zst'),
      p.join(dir.path, 'manifests', 'manifest_$version.fb'),
      p.join(dir.path, 'manifests', 'manifest_$version.json'),
      p.join(dir.path, 'manifests', '$version.fb.zst'),
      p.join(dir.path, 'manifests', '$version.fb'),
      p.join(dir.path, 'manifests', '$version.json'),
      p.join(dir.path, 'manifest_$version.fb.zst'),
      p.join(dir.path, 'manifest_$version.fb'),
      p.join(dir.path, 'manifest_$version.json'),
      p.join(dir.path, '$version.fb.zst'),
      p.join(dir.path, '$version.fb'),
      p.join(dir.path, '$version.json'),
    ];

    for (final candidate in candidates) {
      final file = File(candidate);
      if (file.existsSync()) {
        return file;
      }
    }
    return null;
  }

  void _outputReports({
    required bool isJson,
    ArtifactDiagnosticReport? diagReport,
    ClientCostEstimateReport? costReport,
  }) {
    if (isJson) {
      _outputJson(diagReport: diagReport, costReport: costReport);
    } else {
      _outputText(diagReport: diagReport, costReport: costReport);
    }
  }

  void _outputJson({
    ArtifactDiagnosticReport? diagReport,
    ClientCostEstimateReport? costReport,
  }) {
    const encoder = JsonEncoder.withIndent('  ');
    if (diagReport != null && costReport != null) {
      _writeln(
        encoder.convert({
          'diagnostic': diagReport.toJson(),
          'client_cost': costReport.toJson(),
        }),
      );
    } else if (diagReport != null) {
      _writeln(encoder.convert(diagReport.toJson()));
    } else if (costReport != null) {
      _writeln(encoder.convert(costReport.toJson()));
    }
  }

  void _outputText({
    ArtifactDiagnosticReport? diagReport,
    ClientCostEstimateReport? costReport,
  }) {
    if (diagReport != null) {
      _writeln(ArtifactInspector.formatDiagnosticReport(diagReport));
    }
    if (costReport != null) {
      if (diagReport != null) _writeln('');
      _writeln(ArtifactInspector.formatClientCostReport(costReport));
    }
  }
}
