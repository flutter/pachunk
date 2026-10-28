// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;

import 'package:pachunk/ci/flutter_precacher.dart';
import 'package:pachunk/client/client_cas_db.dart';
import 'package:pachunk/client/component_state.dart';
import 'package:pachunk/client/pack_downloader.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/component_filter.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/manifest_flatbuffer.dart';
import 'package:pachunk/common/progress_view.dart';
import 'package:pachunk/common/progress_view_model.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/tracing.dart';
import 'package:pachunk/common/upstream_artifact_sizer.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/cli/exit_code.dart';
import 'package:pachunk/src/cli/inspect_command.dart';

export 'package:pachunk/src/cli/exit_code.dart';

const Map<String, String> _kComponentFilterFlags = {
  'android': 'Include Android engine & Gradle wrapper artifacts',
  'ios': 'Include iOS engine framework artifacts',
  'web': 'Include Flutter Web SDK artifacts',
  'linux': 'Include Linux desktop engine artifacts',
  'windows': 'Include Windows desktop engine artifacts',
  'macos': 'Include macOS desktop engine artifacts',
  'android-arm64': 'Include Android ARM64 ABI binaries',
  'android-arm': 'Include Android ARM 32-bit ABI binaries',
  'android-x64': 'Include Android x86_64 emulator binaries',
  'android-x86': 'Include Android x86 32-bit emulator binaries',
  'android-all-abis': 'Include all Android ABIs',
  'include-debug-symbols': 'Include all native debug symbols (.pdb, .dSYM)',
  'include-windows-pdbs': 'Include Windows PDB symbol files',
  'include-macos-dsym': 'Include macOS dSYM symbol bundles',
  'include-ios-dsym': 'Include iOS dSYM symbol bundles',
};

const List<String> _kPlatformComponentNames = [
  'android',
  'ios',
  'web',
  'linux',
  'windows',
  'macos',
];

const List<String> _kExplicitAbiFlagNames = [
  'android-arm64',
  'android-arm',
  'android-x64',
  'android-x86',
  'android-all-abis',
  'android-abi',
];

void addComponentFilterOptions(ArgParser parser) {
  parser
    ..addOption(
      'profile',
      help: 'Project profile for artifact taxonomy and client hooks (flutter, pachunk, generic, auto, or path to profile.yaml)',
      defaultsTo: 'auto',
    )
    ..addOption(
      'preset',
      help: 'Delivery preset (mobile, web, desktop, ci)',
      allowed: ['mobile', 'web', 'desktop', 'ci', 'all'],
    )
    ..addFlag(
      'cache-only',
      aliases: const ['no-code', 'no-framework', 'cache'],
      help: 'Download and patch only bin/cache (Dart SDK, engine artifacts, platform binaries) leaving framework code untouched.',
      defaultsTo: false,
    )
    ..addOption(
      'host',
      help: 'Target host environment override (e.g. linux-x64, macos-arm64, windows-x64)',
    )
    ..addOption(
      'android-abi',
      help: 'Comma-separated Android ABIs to include (e.g. arm64,x64)',
    );
  addCliFilterOption(parser);
  for (final entry in _kComponentFilterFlags.entries) {
    parser.addFlag(entry.key, help: entry.value, defaultsTo: false);
  }
}

void _addComponentFilterOptions(ArgParser parser) =>
    addComponentFilterOptions(parser);

void _addArchiveMismatchAndTraceFlags(
  ArgParser parser, {
  bool includeComponentFilter = true,
}) {
  parser
    ..addFlag(
      'trace',
      abbr: 't',
      negatable: false,
      help: 'Record Perfetto execution trace',
    )
    ..addFlag(
      'ignore-archive-size-mismatch',
      aliases: const [
        'allow-archive-size-mismatch',
        'ignore-archive-mismatch',
        'ignore-size-mismatch',
      ],
      negatable: false,
      help: 'Ignore outer archive container size/hash mismatch as long as all internal members match byte-for-byte',
    );
  if (includeComponentFilter) {
    _addComponentFilterOptions(parser);
  }
}

const String _kCoalesceGapOption = 'coalesce-gap';
const String _kMaxConcurrentRequestsOption = 'max-concurrent-requests';

void _addCoalesceGapOption(ArgParser parser) {
  parser
    ..addOption(
      _kCoalesceGapOption,
      valueHelp: 'bytes',
      defaultsTo: '${PackDownloader.kDefaultCoalesceGapThreshold}',
      help:
          'Maximum byte gap bridged when coalescing missing chunks into one HTTP '
          'Range request (0 = adjacent chunks only, -1 = never coalesce). Over '
          'multiplexed HTTP/2 an extra Range costs ~65 B of headers, so bridging '
          'large gaps downloads and discards unchanged bytes.',
    )
    ..addOption(
      _kMaxConcurrentRequestsOption,
      valueHelp: 'count',
      defaultsTo: '${PackDownloader.kDefaultMaxConcurrentRequests}',
      help:
          'Maximum concurrent HTTP Range requests multiplexed over HTTP/2 '
          '(must be >= 1).',
    );
}

void addCoalesceGapOption(ArgParser parser) => _addCoalesceGapOption(parser);

/// Parses `--coalesce-gap`, defaulting to
/// [PackDownloader.kDefaultCoalesceGapThreshold] when the command does not
/// define or receive the option.
int _parseCoalesceGap(ArgResults? args) {
  if (args == null || !args.options.contains(_kCoalesceGapOption)) {
    return PackDownloader.kDefaultCoalesceGapThreshold;
  }
  final raw = args[_kCoalesceGapOption] as String?;
  if (raw == null) return PackDownloader.kDefaultCoalesceGapThreshold;
  final parsed = int.tryParse(raw.trim());
  if (parsed == null || parsed < -1) {
    throw UsageException(
      'Invalid --$_kCoalesceGapOption value "$raw": expected an integer >= -1.',
      '',
    );
  }
  return parsed;
}

int parseCoalesceGap(ArgResults? args) => _parseCoalesceGap(args);

/// Parses `--max-concurrent-requests`, defaulting to
/// [PackDownloader.kDefaultMaxConcurrentRequests] when the command does not
/// define or receive the option.
int _parseMaxConcurrentRequests(ArgResults? args) {
  if (args == null || !args.options.contains(_kMaxConcurrentRequestsOption)) {
    return PackDownloader.kDefaultMaxConcurrentRequests;
  }
  final raw = args[_kMaxConcurrentRequestsOption] as String?;
  if (raw == null) return PackDownloader.kDefaultMaxConcurrentRequests;
  final parsed = int.tryParse(raw.trim());
  if (parsed == null || parsed < 1) {
    throw UsageException(
      'Invalid --$_kMaxConcurrentRequestsOption value "$raw": expected an integer >= 1.',
      '',
    );
  }
  return parsed;
}

PackDownloader _createPackDownloader(
  ArgResults? args, {
  TraceRecorder? tracer,
}) => PackDownloader(
  tracer: tracer,
  defaultCoalesceGapThreshold: _parseCoalesceGap(args),
  defaultMaxConcurrentRequests: _parseMaxConcurrentRequests(args),
);

void _addDualModeClientOptions(ArgParser parser) {
  _addCoalesceGapOption(parser);
  parser
    ..addOption('db', abbr: 'd', help: 'Path to local cas.db (for --cas mode)')
    ..addFlag(
      'zero-cas',
      defaultsTo: true,
      help: 'Use consumer Zero-CAS in-place upgrade without cas.db (default)',
    )
    ..addFlag(
      'cas',
      negatable: false,
      help: 'Use persistent local CAS repository (power-user / CI mode)',
    )
    ..addOption(
      'on-tamper',
      allowed: ['download', 'keep'],
      defaultsTo: 'download',
      help: 'Action on local file modification: download clean delta or keep local slice',
    );
  _addArchiveMismatchAndTraceFlags(parser);
}

(String?, String?) _parseHostTuple(String? hostOption) {
  if (hostOption == null || hostOption.isEmpty) return (null, null);
  final parts = hostOption.split('-');
  final os = parts.isNotEmpty ? parts[0] : null;
  final arch = parts.length > 1 ? parts[1] : null;
  return (os, arch);
}

({bool master, bool winPdbs, bool macDsym, bool iosDsym, bool anyExplicit})
_parseDebugSymbolFlags(ArgResults args) {
  final master = args['include-debug-symbols'] as bool? ?? false;
  final winExplicit = args['include-windows-pdbs'] as bool? ?? false;
  final macExplicit = args['include-macos-dsym'] as bool? ?? false;
  final iosParsed = args.wasParsed('include-ios-dsym');
  final iosVal = iosParsed
      ? (args['include-ios-dsym'] as bool? ?? false)
      : true;
  return (
    master: master,
    winPdbs: winExplicit || master,
    macDsym: macExplicit || master,
    iosDsym: iosVal,
    anyExplicit: master || winExplicit || macExplicit || (iosParsed && iosVal),
  );
}

ComponentFilter? _loadSavedComponentFilter(
  Directory? targetDir, {
  required bool cacheOnly,
  required PathFilter? pathFilter,
  required bool cacheOnlyParsed,
}) {
  if (targetDir != null) {
    final savedState = ComponentStateManager.load(targetDir);
    if (savedState != null) {
      final filter = savedState.toFilter().copyWith(
        cacheOnly: cacheOnly,
        pathFilter: pathFilter,
      );
      return filter.hostOs == 'any'
          ? ComponentFilter.forCurrentPlatform(
              cacheOnly: cacheOnly,
              pathFilter: pathFilter,
            )
          : filter;
    }
  }
  if (!cacheOnlyParsed && pathFilter == null) {
    return null;
  }
  return ComponentFilter.forCurrentPlatform(
    cacheOnly: cacheOnly,
    pathFilter: pathFilter,
  );
}

Set<String> _resolveSelectedComponents(
  ArgResults args,
  ComponentFilter defaultPlatform, {
  required bool hasExplicitComponents,
  required bool hasExplicitAbis,
}) {
  final components = <String>{'universal'};
  if (hasExplicitAbis) components.add('android');
  for (final name in _kPlatformComponentNames) {
    if (args[name] == true) components.add(name);
  }
  if (!hasExplicitComponents) {
    components.addAll(defaultPlatform.components);
  }
  return components;
}

Set<String> _resolveTargetAbis(
  ArgResults args,
  ComponentFilter defaultPlatform, {
  required bool hasExplicitAbis,
}) {
  final targetAbis = <String>{'any'};
  if (args['android-all-abis'] == true) {
    return targetAbis..addAll(['arm64', 'arm', 'x64', 'x86']);
  }
  if (!hasExplicitAbis) {
    return targetAbis..addAll(defaultPlatform.targetAbis);
  }
  for (final abi in const ['arm64', 'arm', 'x64', 'x86']) {
    if (args['android-$abi'] == true) targetAbis.add(abi);
  }
  final abiOption = args['android-abi'] as String?;
  if (abiOption != null && abiOption.isNotEmpty) {
    for (final abi in abiOption.split(',')) {
      targetAbis.add(abi.trim());
    }
  }
  return targetAbis;
}

ComponentFilter? _parseComponentFilter(
  ArgResults? args, {
  Directory? targetDir,
}) {
  if (args == null) return null;

  final cacheOnly = args['cache-only'] as bool? ?? false;
  final pathFilter = parseCliPathFilter(args);
  final debugFlags = _parseDebugSymbolFlags(args);
  final (parsedHostOs, parsedHostArch) = _parseHostTuple(
    args['host'] as String?,
  );

  final preset = args['preset'] as String?;
  if (preset != null && preset.isNotEmpty) {
    return ComponentFilter.fromPreset(
      preset,
      hostOs: parsedHostOs,
      hostArch: parsedHostArch,
      includeDebugSymbols: debugFlags.master,
      includeWindowsPdbs: debugFlags.winPdbs,
      includeMacosDsym: debugFlags.macDsym,
      includeIosDsym: debugFlags.iosDsym,
      cacheOnly: cacheOnly,
      pathFilter: pathFilter,
    );
  }

  final hasExplicitAbis = _kExplicitAbiFlagNames.any(args.wasParsed);
  final hasExplicitComponents =
      hasExplicitAbis || _kPlatformComponentNames.any(args.wasParsed);

  if (!hasExplicitComponents &&
      !debugFlags.anyExplicit &&
      !args.wasParsed('host')) {
    return _loadSavedComponentFilter(
      targetDir,
      cacheOnly: cacheOnly,
      pathFilter: pathFilter,
      cacheOnlyParsed: args.wasParsed('cache-only'),
    );
  }

  final defaultPlatform = ComponentFilter.forCurrentPlatform(
    cacheOnly: cacheOnly,
    pathFilter: pathFilter,
  );
  return ComponentFilter(
    components: _resolveSelectedComponents(
      args,
      defaultPlatform,
      hasExplicitComponents: hasExplicitComponents,
      hasExplicitAbis: hasExplicitAbis,
    ),
    targetAbis: _resolveTargetAbis(
      args,
      defaultPlatform,
      hasExplicitAbis: hasExplicitAbis,
    ),
    hostOs: parsedHostOs ?? defaultPlatform.hostOs,
    hostArch: parsedHostArch ?? defaultPlatform.hostArch,
    includeDebugSymbols: debugFlags.master,
    includeWindowsPdbs: debugFlags.winPdbs,
    includeMacosDsym: debugFlags.macDsym,
    includeIosDsym: debugFlags.iosDsym,
    cacheOnly: cacheOnly,
    pathFilter: pathFilter,
  );
}

ComponentFilter? parseComponentFilter(
  ArgResults? args, {
  Directory? targetDir,
}) => _parseComponentFilter(args, targetDir: targetDir);

ProjectProfile _resolveProjectProfile(
  ArgResults? args, {
  Directory? targetDir,
  ReleaseManifest? targetManifest,
}) {
  final profileOpt = args?['profile'] as String? ?? 'auto';
  if (profileOpt != 'auto') {
    return ProjectProfile.byId(profileOpt, sourceDir: targetDir);
  }
  if (targetManifest != null) {
    return ProjectProfile.detectForManifest(
      targetManifest,
      targetDir: targetDir,
    );
  }
  if (targetDir != null && targetDir.existsSync()) {
    return ProjectProfile.detectForDirectory(targetDir);
  }
  return ProjectProfile.flutter;
}

String _resolveClientDbPath(String? explicitPath) {
  if (explicitPath != null && explicitPath.isNotEmpty) {
    return explicitPath;
  }
  final home =
      Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      '.';
  final flutterDir = Directory(p.join(home, '.flutter_cas'));
  if (!flutterDir.existsSync()) {
    flutterDir.createSync(recursive: true);
  }
  return p.join(flutterDir.path, 'cas.db');
}

Future<T> _withClientCasDb<T>(
  ArgResults? argResults,
  Future<T> Function(ClientCasDb client, String dbPath) action, {
  TraceRecorder? tracer,
}) async {
  final dbPath = _resolveClientDbPath(argResults?['db'] as String?);
  final client = ClientCasDb.open(dbPath, tracer: tracer);
  try {
    return await action(client, dbPath);
  } finally {
    client.dispose();
  }
}

void _maybeSaveTrace(
  TraceRecorder? traceRecorder,
  Directory targetDir,
  String fileName, {
  String label = 'Trace Log:',
}) {
  if (traceRecorder == null) return;
  final traceFile = p.join(targetDir.path, fileName);
  traceRecorder.saveToFile(traceFile);
  print('   $label $traceFile (Open in ui.perfetto.dev)');
}

void _failWithErrors(String header, Iterable<String> errors) {
  stderr.writeln(header);
  for (final err in errors) {
    stderr.writeln('   - $err');
  }
  throw const CliExitException(ExitCode.software);
}

class _ClientTargetContext {
  final String version;
  final Directory targetDir;
  final ComponentFilter? componentFilter;
  final bool allowArchiveSizeMismatch;
  final TraceRecorder? traceRecorder;

  const _ClientTargetContext({
    required this.version,
    required this.targetDir,
    required this.componentFilter,
    required this.allowArchiveSizeMismatch,
    required this.traceRecorder,
  });

  factory _ClientTargetContext.parse(
    ArgResults? argResults,
    String usageLine,
    String usage, {
    required bool defaultPlatformFilterWhenNull,
  }) {
    final rest = requirePositionalArgs(argResults, 2, usageLine, usage);
    final targetDir = Directory(rest[1]);
    final parsedFilter = _parseComponentFilter(
      argResults,
      targetDir: targetDir,
    );
    final enableTrace = argResults?['trace'] as bool? ?? false;
    return _ClientTargetContext(
      version: rest[0],
      targetDir: targetDir,
      componentFilter:
          parsedFilter ??
          (defaultPlatformFilterWhenNull
              ? ComponentFilter.forCurrentPlatform()
              : null),
      allowArchiveSizeMismatch:
          argResults?['ignore-archive-size-mismatch'] as bool? ?? false,
      traceRecorder: enableTrace ? TraceRecorder() : null,
    );
  }
}

Future<void> _runCasServerDownload({
  required ArgResults? argResults,
  required _ClientTargetContext ctx,
  required Uri serverUrl,
  required String tracePrefix,
  required String failureTitle,
}) async {
  final profile = _resolveProjectProfile(argResults, targetDir: ctx.targetDir);
  final engineContentSha = profile.clientHooks.readInstalledEngineRevision(
    ctx.targetDir,
  );
  final downloader = _createPackDownloader(
    argResults,
    tracer: ctx.traceRecorder,
  );
  try {
    await _withClientCasDb(argResults, tracer: ctx.traceRecorder, (
      clientDb,
      _,
    ) async {
      final report = await downloader.downloadRelease(
        serverUrl: serverUrl,
        version: ctx.version,
        engineContentSha: engineContentSha,
        clientDb: clientDb,
        outputDir: ctx.targetDir,
        allowArchiveSizeMismatch: ctx.allowArchiveSizeMismatch,
        filter: ctx.componentFilter,
      );
      _maybeSaveTrace(
        ctx.traceRecorder,
        ctx.targetDir,
        '${tracePrefix}_${ctx.version}_trace.json.gz',
      );
      if (!report.isSuccess) {
        _failWithErrors('❌ $failureTitle failed:', report.errors);
      }
      if (report.telemetry != null) {
        print('\n${report.telemetry!.formatReport()}\n');
      } else {
        print('\n$report\n');
      }
    });
  } finally {
    downloader.close();
  }
}

/// Fetches or loads a target [ReleaseManifest], storing any temporary network
/// download in an isolated `Directory.systemTemp.createTempSync('pachunk_manifest_')`
/// directory that is deleted in `finally`.
Future<ReleaseManifest> _loadOrFetchManifest({
  required String? manifestPath,
  required Uri? serverUrl,
  required String? version,
  required String? engineContentSha,
  required PackDownloader? downloader,
  required String missingSourceMessage,
  ComponentFilter? filter,
}) async {
  if (manifestPath != null) {
    return ManifestConverter.load(manifestPath, filter: filter);
  }
  if (serverUrl != null && version != null && downloader != null) {
    final tempDir = Directory.systemTemp.createTempSync('pachunk_manifest_');
    try {
      final tempManifestFile = File(
        p.join(tempDir.path, 'manifest_$version.fb.zst'),
      );
      final fetched = await downloader.fetchManifest(
        serverUrl: serverUrl,
        version: version,
        engineContentSha: engineContentSha,
        destinationFile: tempManifestFile,
        filter: filter,
      );
      return ManifestConverter.load(fetched.path, filter: filter);
    } finally {
      if (tempDir.existsSync()) {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  }
  throw StateError(missingSourceMessage);
}

Future<void> _executeZeroCasFlow({
  required ArgResults? argResults,
  required _ClientTargetContext ctx,
  required Uri? serverUrl,
  required String? manifestPath,
  required String? sourceManifestPath,
  required String? packPath,
  required TamperPolicy tamperPolicy,
  required String tracePrefix,
  required String failureTitle,
  String? startLogMessage,
}) async {
  final initialProfile = _resolveProjectProfile(
    argResults,
    targetDir: ctx.targetDir,
  );
  final engineContentSha = initialProfile.clientHooks
      .readInstalledEngineRevision(ctx.targetDir);
  final progress = ProgressViewModel(view: ProgressView.detect());
  final downloader = serverUrl != null
      ? _createPackDownloader(argResults, tracer: ctx.traceRecorder)
      : null;

  try {
    if (startLogMessage != null) {
      progress.log(startLogMessage);
    }

    final targetManifest = await _loadOrFetchManifest(
      manifestPath: manifestPath,
      serverUrl: serverUrl,
      version: ctx.version,
      engineContentSha: engineContentSha,
      downloader: downloader,
      missingSourceMessage: 'Must provide either --server=<url> or --manifest=<path> for in-place upgrade.',
      filter: ctx.componentFilter,
    );

    final sourceManifest = sourceManifestPath != null
        ? ManifestConverter.load(sourceManifestPath)
        : null;
    final resolvedProfile = _resolveProjectProfile(
      argResults,
      targetDir: ctx.targetDir,
      targetManifest: targetManifest,
    );
    final engine = ZeroCasEngine(
      tracer: ctx.traceRecorder,
      progress: progress,
      profile: resolvedProfile,
    );

    final result = await engine.upgrade(
      targetDir: ctx.targetDir,
      targetManifest: targetManifest,
      sourceManifest: sourceManifest,
      filter: ctx.componentFilter,
      localPackFile: packPath != null ? File(packPath) : null,
      serverUrl: serverUrl,
      packDownloader: downloader,
      engineContentSha: engineContentSha,
      tamperPolicy: tamperPolicy,
      allowArchiveSizeMismatch: ctx.allowArchiveSizeMismatch,
      manifestWireBytes: downloader?.lastManifestWireBytes,
      profile: resolvedProfile,
    );

    _maybeSaveTrace(
      ctx.traceRecorder,
      ctx.targetDir,
      '${tracePrefix}_${ctx.version}_trace.json.gz',
    );
    if (!result.isSuccess) {
      _failWithErrors('❌ $failureTitle failed:', result.errors);
    }
    print('\n${result.telemetry.formatReport()}\n');
  } finally {
    progress.dispose();
    downloader?.close();
  }
}

TamperPolicy _parseTamperPolicy(ArgResults? args) =>
    (args?['on-tamper'] as String? ?? 'download') == 'keep'
    ? TamperPolicy.keep
    : TamperPolicy.download;

/// Command for client downloading and reconstruction.
class DownloadCommand extends Command<void> {
  @override
  final String name = 'download';
  @override
  final String description =
      'Downloads manifest & missing chunks via HTTP Range requests and reconstructs SDK (Dual-Mode: Zero-CAS default or --cas).';
  @override
  final List<String> aliases = const ['fetch'];

  DownloadCommand() {
    argParser
      ..addOption(
        'server',
        abbr: 's',
        help: 'Server base URL (e.g. http://127.0.0.1:8080)',
        mandatory: true,
      )
      ..addOption(
        'format',
        allowed: ['flatbuffer', 'fb', 'json'],
        defaultsTo: 'flatbuffer',
        help: 'Manifest format for transfer',
      );
    _addDualModeClientOptions(argParser);
  }

  bool _shouldUseCasMode() {
    final args = argResults;
    if (args == null) return false;
    return (args['cas'] as bool? ?? false) ||
        (args.wasParsed('zero-cas') && args['zero-cas'] == false) ||
        (args.wasParsed('db') && !args.wasParsed('zero-cas'));
  }

  @override
  Future<void> run() async {
    final useCasMode = _shouldUseCasMode();
    final ctx = _ClientTargetContext.parse(
      argResults,
      'Usage: pachunk_patch download <version> <target_dir> --server=<url> [options]',
      usage,
      defaultPlatformFilterWhenNull: !useCasMode,
    );
    final serverUrl = Uri.parse(argResults?['server'] as String);

    if (useCasMode) {
      await _runCasServerDownload(
        argResults: argResults,
        ctx: ctx,
        serverUrl: serverUrl,
        tracePrefix: 'download',
        failureTitle: 'Download',
      );
      return;
    }

    await _executeZeroCasFlow(
      argResults: argResults,
      ctx: ctx,
      serverUrl: serverUrl,
      manifestPath: null,
      sourceManifestPath: null,
      packPath: null,
      tamperPolicy: _parseTamperPolicy(argResults),
      tracePrefix: 'zero_cas',
      failureTitle: 'Zero-CAS Upgrade',
      startLogMessage:
          '⚡ [Consumer Zero-CAS] In-place upgrading ${ctx.version} to ${ctx.targetDir.path}...',
    );
  }
}

/// Command for consumer in-place upgrade.
class UpgradeCommand extends Command<void> {
  @override
  final String name = 'upgrade';
  @override
  final String description =
      'Upgrades a local Flutter SDK directory in place (Dual-Mode: Zero-CAS default or --cas).';

  UpgradeCommand() {
    argParser
      ..addOption('server', abbr: 's', help: 'Server base URL for delta packs')
      ..addOption(
        'manifest',
        abbr: 'm',
        help: 'Local manifest file path (.fb.zst, .fb, .json)',
      )
      ..addOption(
        'source-manifest',
        abbr: 'S',
        help: 'Source release manifest file path',
      )
      ..addOption('pack', abbr: 'p', help: 'Local packfile path (.pack)');
    _addDualModeClientOptions(argParser);
  }

  @override
  Future<void> run() async {
    final useCas = argResults?['cas'] as bool? ?? false;
    final ctx = _ClientTargetContext.parse(
      argResults,
      'Usage: pachunk_patch upgrade <target_version> <target_dir> [options]',
      usage,
      defaultPlatformFilterWhenNull: !useCas,
    );
    final serverUrlStr = argResults?['server'] as String?;

    if (useCas) {
      await _runCasUpgrade(ctx: ctx, serverUrlStr: serverUrlStr);
      return;
    }

    await _executeZeroCasFlow(
      argResults: argResults,
      ctx: ctx,
      serverUrl: serverUrlStr != null ? Uri.parse(serverUrlStr) : null,
      manifestPath: argResults?['manifest'] as String?,
      sourceManifestPath: argResults?['source-manifest'] as String?,
      packPath: argResults?['pack'] as String?,
      tamperPolicy: _parseTamperPolicy(argResults),
      tracePrefix: 'upgrade',
      failureTitle: 'Upgrade',
    );
  }

  Future<void> _runCasUpgrade({
    required _ClientTargetContext ctx,
    required String? serverUrlStr,
  }) async {
    if (serverUrlStr != null) {
      await _runCasServerDownload(
        argResults: argResults,
        ctx: ctx,
        serverUrl: Uri.parse(serverUrlStr),
        tracePrefix: 'upgrade',
        failureTitle: 'Upgrade',
      );
      return;
    }

    await _withClientCasDb(argResults, tracer: ctx.traceRecorder, (
      clientDb,
      _,
    ) async {
      final result = await clientDb.reconstructVersion(
        ctx.version,
        ctx.targetDir,
        allowArchiveSizeMismatch: ctx.allowArchiveSizeMismatch,
        filter: ctx.componentFilter,
      );
      _maybeSaveTrace(
        ctx.traceRecorder,
        ctx.targetDir,
        'reconstruction_trace.json.gz',
      );
      if (!result.isSuccess) {
        stderr.writeln('❌ Reconstitution failed: ${result.errors}');
        throw const CliExitException(ExitCode.software);
      }
      if (result.telemetry != null) {
        print('\n${result.telemetry!.formatReport()}\n');
      } else {
        print('\n$result\n');
      }
    });
  }
}

abstract class _CasDbCommand extends Command<void> {
  @override
  final String name;
  @override
  final String description;
  @override
  final List<String> aliases;

  _CasDbCommand(this.name, this.description, {this.aliases = const []}) {
    argParser.addOption('db', abbr: 'd', help: 'Path to local cas.db');
  }

  Future<void> withDb(
    Future<void> Function(ClientCasDb client, String dbPath) action, {
    TraceRecorder? tracer,
  }) => _withClientCasDb(argResults, action, tracer: tracer);

  String requireSingleArg(String usageLine) =>
      requirePositionalArgs(argResults, 1, usageLine, usage).first;
}

/// Command to list installed versions in cas.db.
class ListCommand extends _CasDbCommand {
  ListCommand()
    : super(
        'list',
        'Lists all installed and tracked versions in local cas.db.',
        aliases: const ['list-versions'],
      );

  @override
  Future<void> run() => withDb((client, dbPath) async {
    final versions = client.listVersions();
    print('📦 Local CAS Database: $dbPath');
    if (versions.isEmpty) {
      print('   (No versions currently installed or tracked)');
      return;
    }

    print('\n Tracked Versions:');
    for (final v in versions) {
      final artifacts = client.getArtifactsForVersion(v);
      final totalBytes = artifacts.fold<int>(0, (sum, a) => sum + a.finalSize);
      final status = client.isVersionComplete(v)
          ? '✅ Complete'
          : '⚠️ Missing Data';
      print(
        '  ├─ $v ($status) | ${artifacts.length} files | ${(totalBytes / 1024 / 1024).toStringAsFixed(2)} MB',
      );
    }
    print('');
  });
}

/// Command to import a manifest into local cas.db.
class ImportCommand extends _CasDbCommand {
  ImportCommand()
    : super(
        'import',
        'Imports a release manifest database into local cas.db.',
        aliases: const ['import-manifest'],
      );

  @override
  Future<void> run() async {
    final manifestPath = requireSingleArg(
      'Usage: pachunk_patch import <manifest_db> [options]',
    );
    await withDb((client, dbPath) async {
      print('📥 Importing manifest $manifestPath into $dbPath...');
      final sw = clock.stopwatch()..start();

      if (manifestPath.endsWith('.db')) {
        client.importManifestDb(manifestPath);
        sw.stop();
        print('✅ Imported manifest database in ${sw.elapsedMilliseconds} ms');
      } else {
        final manifest = ManifestConverter.load(manifestPath);
        client.importReleaseManifest(manifest);
        sw.stop();
        print('✅ Imported manifest in ${sw.elapsedMilliseconds} ms');
      }
    });
  }
}

/// Command to inspect missing chunks for a version.
class MissingCommand extends _CasDbCommand {
  MissingCommand()
    : super(
        'missing',
        'Queries and lists all missing chunks, refs, and blobs for target version.',
      );

  @override
  Future<void> run() async {
    final version = requireSingleArg(
      'Usage: pachunk_patch missing <version> [options]',
    );
    await withDb((client, _) async {
      final missingChunks = client.getMissingChunks(version);
      final missingRefs = client.getMissingRefs(version);
      final missingBlobs = client.getMissingBlobs(version);

      print('🔍 Missing Data Analysis for $version:');
      final missingBytes = missingChunks.fold<int>(0, (sum, c) => sum + c.size);
      print(
        '   Missing Chunks:  ${missingChunks.length} (${(missingBytes / 1024 / 1024).toStringAsFixed(2)} MB)',
      );
      print('   Missing Refs:    ${missingRefs.length}');
      print('   Missing Blobs:   ${missingBlobs.length}');

      if (missingChunks.isEmpty &&
          missingRefs.isEmpty &&
          missingBlobs.isEmpty) {
        print('   Status:          ✅ All data present in local CAS pool!');
      }
    });
  }
}

/// Command to reconstruct a version from local cas.db.
class ReconstructCommand extends _CasDbCommand {
  ReconstructCommand()
    : super(
        'reconstruct',
        'Reconstructs 100% bit-exact artifacts for target version from local CAS.',
        aliases: const ['switch'],
      ) {
    _addArchiveMismatchAndTraceFlags(argParser);
  }

  @override
  Future<void> run() async {
    final ctx = _ClientTargetContext.parse(
      argResults,
      'Usage: pachunk_patch reconstruct <version> <target_dir> [options]',
      usage,
      defaultPlatformFilterWhenNull: false,
    );

    await withDb(tracer: ctx.traceRecorder, (client, _) async {
      print(
        '🔨 Reconstructing release ${ctx.version} into ${ctx.targetDir.path}...',
      );
      final sw = clock.stopwatch()..start();

      final result = await client.reconstructVersion(
        ctx.version,
        ctx.targetDir,
        allowArchiveSizeMismatch: ctx.allowArchiveSizeMismatch,
        filter: ctx.componentFilter,
      );
      sw.stop();

      if (!result.isSuccess) {
        _failWithErrors(
          '❌ Reconstitution failed: ${result.failed} errors',
          result.errors,
        );
      }

      print(
        '✅ Reconstructed ${result.succeeded} files (${(result.totalBytesWritten / 1024 / 1024).toStringAsFixed(2)} MB) in ${sw.elapsedMilliseconds} ms',
      );
      print(
        '   Throughput: ${((result.totalBytesWritten / 1024 / 1024) / (sw.elapsedMilliseconds / 1000.0)).toStringAsFixed(2)} MB/s',
      );
      _maybeSaveTrace(
        ctx.traceRecorder,
        ctx.targetDir,
        'reconstruction_trace.json.gz',
        label: 'Trace Log:  ',
      );
    });
  }
}

/// Command to run GC on cas.db.
class GcCommand extends _CasDbCommand {
  GcCommand()
    : super(
        'gc',
        'Prunes all unreferenced chunks and runs VACUUM on cas.db.',
        aliases: const ['prune'],
      );

  @override
  Future<void> run() => withDb((client, dbPath) async {
    print('🧹 Running Garbage Collection & Compaction on $dbPath...');
    final sw = clock.stopwatch()..start();
    final prunedChunks = client.pruneUnreferencedData();
    client.vacuum();
    sw.stop();

    print(
      '✅ GC Complete: Pruned $prunedChunks unreferenced chunks and vacuumed database in ${sw.elapsedMilliseconds} ms',
    );
  });
}

/// Command to delete a specific version.
class DeleteCommand extends _CasDbCommand {
  DeleteCommand()
    : super(
        'delete',
        'Removes a version manifest and cascades deletion.',
        aliases: const ['delete-version', 'rm'],
      );

  @override
  Future<void> run() async {
    final version = requireSingleArg(
      'Usage: pachunk_patch delete <version> [options]',
    );
    await withDb((client, dbPath) async {
      print('🗑️ Deleting version $version from $dbPath...');
      final gcResult = client.deleteVersion(version);
      if (gcResult != null) {
        print(
          '✅ Version $version deleted cleanly: ${gcResult.deletedArtifacts} artifacts removed, ${gcResult.prunedChunks} chunks pruned.',
        );
      } else {
        print('⚠️ Version $version was not found.');
      }
    });
  }
}

Directory _requireExistingTargetDir(String path) {
  final dir = Directory(path);
  if (!dir.existsSync()) {
    throw FileSystemException(
      'Target SDK directory does not exist: ${dir.path}',
    );
  }
  return dir;
}

/// Command to add and download a component.
class AddCommand extends Command<void> {
  @override
  final String name = 'add';
  @override
  final String description =
      'Adds and downloads a new component to an existing Flutter SDK installation.';

  AddCommand() {
    argParser
      ..addOption(
        'server',
        abbr: 's',
        help: 'Server base URL (e.g. http://127.0.0.1:8080)',
      )
      ..addOption('manifest', abbr: 'm', help: 'Local manifest file path')
      ..addOption('db', help: 'Path to local cas.db (for --cas mode)')
      ..addFlag(
        'cas',
        negatable: false,
        help: 'Use persistent local CAS repository',
      )
      ..addFlag(
        'trace',
        abbr: 't',
        negatable: false,
        help: 'Record Perfetto execution trace',
      );
    _addCoalesceGapOption(argParser);
    _addComponentFilterOptions(argParser);
  }

  static String? _resolveInstalledVersion(
    Directory targetDir,
    ComponentState currentState,
  ) {
    if (currentState.installedVersion.isNotEmpty) {
      return currentState.installedVersion;
    }
    final vFile = File(p.join(targetDir.path, '.version'));
    if (vFile.existsSync()) {
      final content = vFile.readAsStringSync().trim();
      if (content.isNotEmpty) return content;
    }
    return null;
  }

  @override
  Future<void> run() async {
    final rest = requirePositionalArgs(
      argResults,
      2,
      'Usage: pachunk_patch add <component> <sdk_dir> [options]',
      usage,
    );

    final componentToAdd = rest[0];
    final targetDir = _requireExistingTargetDir(rest[1]);
    final profile = _resolveProjectProfile(argResults, targetDir: targetDir);

    final currentState =
        ComponentStateManager.load(targetDir) ??
        ComponentState(
          installedVersion: '',
          installedComponents: {'universal'},
        );
    final mergedComponents = Set<String>.from(currentState.installedComponents)
      ..add(componentToAdd);
    final filter = currentState.toFilter().copyWith(
      components: mergedComponents,
    );

    final version = _resolveInstalledVersion(targetDir, currentState);
    final serverUrlStr = argResults?['server'] as String?;
    final manifestPath = argResults?['manifest'] as String?;

    if (version == null && manifestPath == null) {
      throw StateError(
        'Could not determine installed Flutter version in ${targetDir.path}.',
      );
    }

    print(
      '➕ Adding component "$componentToAdd" to Flutter SDK at ${targetDir.path}...',
    );

    final serverUrl = serverUrlStr != null ? Uri.parse(serverUrlStr) : null;
    final downloader = _createPackDownloader(argResults);
    final progress = ProgressViewModel(view: ProgressView.detect());
    try {
      final manifest = await _loadOrFetchManifest(
        manifestPath: manifestPath,
        serverUrl: serverUrl,
        version: version,
        engineContentSha: null,
        downloader: downloader,
        missingSourceMessage:
            'Must specify --server or --manifest to add a component.',
      );

      final engine = ZeroCasEngine(progress: progress, profile: profile);
      final result = await engine.upgrade(
        targetDir: targetDir,
        targetManifest: manifest,
        filter: filter,
        serverUrl: serverUrl,
        packDownloader: downloader,
        profile: profile,
      );

      if (!result.isSuccess) {
        stderr.writeln('❌ Failed to add "$componentToAdd": ${result.errors}');
        throw const CliExitException(ExitCode.software);
      }
      print('✅ Successfully added "$componentToAdd".');
    } finally {
      progress.dispose();
      downloader.close();
    }
  }
}

/// Command to selectively uninstall a component.
class UninstallCommand extends Command<void> {
  @override
  final String name = 'uninstall';
  @override
  final String description =
      'Selectively uninstalls and deletes a component from a Flutter SDK installation.';
  @override
  final List<String> aliases = const ['remove'];

  UninstallCommand() {
    argParser
      ..addOption('manifest', abbr: 'm', help: 'Path to manifest file')
      ..addOption(
        'server',
        abbr: 's',
        help: 'Server URL if manifest is needed',
      );
  }

  static ReleaseManifest _loadInstalledManifest(
    Directory targetDir,
    String? explicitManifestPath,
  ) {
    if (explicitManifestPath != null &&
        File(explicitManifestPath).existsSync()) {
      return ManifestConverter.load(explicitManifestPath);
    }
    final fbZstFile = File(p.join(targetDir.path, '.version_manifest.fb.zst'));
    if (fbZstFile.existsSync()) {
      try {
        return ManifestConverter.load(fbZstFile.path);
      } catch (_) {}
    }
    final fbFile = File(p.join(targetDir.path, '.version_manifest.fb'));
    if (fbFile.existsSync()) {
      return ManifestFlatBuffer.deserialize(fbFile.readAsBytesSync());
    }
    throw StateError('Could not load version manifest for ${targetDir.path}.');
  }

  @override
  Future<void> run() async {
    final rest = requirePositionalArgs(
      argResults,
      2,
      'Usage: pachunk_patch uninstall <component> <sdk_dir> [options]',
      usage,
    );

    final componentToUninstall = rest[0];
    final targetDir = _requireExistingTargetDir(rest[1]);
    if (componentToUninstall == 'universal') {
      throw ArgumentError('Cannot uninstall universal core components.');
    }

    print(
      '🗑️ Uninstalling component "$componentToUninstall" from ${targetDir.path}...',
    );

    final manifest = _loadInstalledManifest(
      targetDir,
      argResults?['manifest'] as String?,
    );
    final deletedCount = ComponentStateManager.uninstallComponent(
      sdkDir: targetDir,
      component: componentToUninstall,
      manifest: manifest,
    );

    print(
      '✅ Successfully uninstalled "$componentToUninstall" ($deletedCount files removed).',
    );
  }
}

Future<void> _runComponentsCommand(
  ArgResults? argResults, {
  bool ignoreListKeyword = false,
}) async {
  final rest = argResults?.rest ?? const [];
  final hasRestTarget =
      rest.isNotEmpty && (!ignoreListKeyword || rest.first != 'list');
  final targetDirPath =
      argResults?['dir'] as String? ?? (hasRestTarget ? rest.first : '.');
  await ComponentsCommand._printComponentState(Directory(targetDirPath));
}

/// Command to list component status.
class ComponentsCommand extends Command<void> {
  @override
  final String name = 'components';
  @override
  final String description =
      'Inspects and lists installed and available Flutter SDK components.';
  @override
  final List<String> aliases = const ['component'];

  ComponentsCommand() {
    argParser.addOption('dir', abbr: 'd', help: 'SDK target directory');
    addSubcommand(ComponentsListSubcommand());
  }

  @override
  Future<void> run() =>
      _runComponentsCommand(argResults, ignoreListKeyword: true);

  static Future<void> _printComponentState(Directory targetDir) async {
    final state = ComponentStateManager.load(targetDir);
    print('📦 Flutter SDK Component State for ${targetDir.path}:');
    if (state == null) {
      print(
        '   Status: No .flutter_components.json found (all components installed or unmanaged)',
      );
      return;
    }

    print('   Installed Version:     ${state.installedVersion}');
    print('   Host Platform:         ${state.hostOs}-${state.hostArch}');
    print('   Installed Components:  ${state.installedComponents.join(', ')}');
    print('   Target ABIs:           ${state.targetAbis.join(', ')}');
    print('   Include Debug Symbols: ${state.includeDebugSymbols}');
    print('   Windows PDBs:          ${state.includeWindowsPdbs}');
    print('   macOS dSYMs:           ${state.includeMacosDsym}');
    print('   iOS dSYMs:             ${state.includeIosDsym}');

    final uninstalled = [
      'universal',
      ..._kPlatformComponentNames,
    ].where((c) => !state.installedComponents.contains(c)).toList();
    if (uninstalled.isNotEmpty) {
      print('   Available to add:      ${uninstalled.join(', ')}');
    }
  }
}

class ComponentsListSubcommand extends Command<void> {
  @override
  final String name = 'list';
  @override
  final String description =
      'Lists installed and available components for a Flutter SDK directory.';

  ComponentsListSubcommand() {
    argParser.addOption('dir', abbr: 'd', help: 'SDK target directory');
  }

  @override
  Future<void> run() => _runComponentsCommand(argResults);
}

/// Command to query and report actual upstream `flutter precache` and `update_dart_sdk`
/// download sizes via HTTP HEAD requests against Google Cloud Storage.
class PrecacheSizeCommand extends Command<void> {
  @override
  final String name = 'precache-size';
  @override
  final String description =
      'Performs HTTP HEAD requests on upstream Flutter precache & Dart SDK archives to report actual upgrade download sizes.';
  @override
  final List<String> aliases = const ['upstream-size', 'head-size'];

  PrecacheSizeCommand() {
    argParser
      ..addOption(
        'engine',
        abbr: 'e',
        help: 'Engine commit SHA (40-char hex) to query',
      )
      ..addOption(
        'dir',
        abbr: 'd',
        help: 'Flutter SDK directory to read engine revision from',
      )
      ..addOption(
        'manifest',
        abbr: 'm',
        help:
            'Manifest file (.fb.zst, .fb, .json) to read engine revision from',
      )
      ..addOption(
        'host',
        help: 'Target host platform (e.g. linux-x64, macos-arm64, windows-x64)',
      );
  }

  static String? _readShaFromTarget(String target) {
    if (UpstreamArtifactSizer.isValidEngineSha(target)) return target;
    if (Directory(target).existsSync()) {
      return FlutterPrecacher.readEngineRevision(Directory(target));
    }
    if (File(target).existsSync()) {
      return ManifestConverter.load(target).engineRevision;
    }
    return null;
  }

  String? _resolveEngineSha() {
    final explicitSha = argResults?['engine'] as String?;
    if (explicitSha != null && explicitSha.isNotEmpty) return explicitSha;

    final rest = argResults?.rest ?? const [];
    final candidates = <String?>[
      argResults?['manifest'] as String?,
      argResults?['dir'] as String?,
      if (rest.isNotEmpty) rest.first,
    ];
    for (final candidate in candidates) {
      if (candidate == null || candidate.isEmpty) continue;
      final sha = _readShaFromTarget(candidate);
      if (sha != null && sha.isNotEmpty) return sha;
    }
    return FlutterPrecacher.readEngineRevision(Directory.current);
  }

  static (String, String) _resolveHostPlatform(String? hostOpt) {
    var hostOs = Platform.isMacOS
        ? 'macos'
        : (Platform.isWindows ? 'windows' : 'linux');
    final versionLower = Platform.version.toLowerCase();
    var hostArch =
        (versionLower.contains('arm64') || versionLower.contains('aarch64'))
        ? 'arm64'
        : 'x64';
    final (parsedOs, parsedArch) = _parseHostTuple(hostOpt);
    if (parsedOs != null) {
      hostOs = parsedOs == 'darwin' ? 'macos' : parsedOs;
    }
    if (parsedArch != null) {
      hostArch = parsedArch;
    }
    return (hostOs, hostArch);
  }

  @override
  Future<void> run() async {
    final engineSha = _resolveEngineSha();
    if (!UpstreamArtifactSizer.isValidEngineSha(engineSha)) {
      throw UsageException(
        'Could not resolve a valid 40-character engine commit SHA.\n'
        'Usage: pachunk_patch precache-size <sdk_dir_or_engine_sha> [--host=linux-x64]',
        usage,
      );
    }

    final (hostOs, hostArch) = _resolveHostPlatform(
      argResults?['host'] as String?,
    );
    final artifacts = await UpstreamArtifactSizer.probeEngineArtifacts(
      engineRevision: engineSha!,
      hostOs: hostOs,
      hostArch: hostArch,
    );

    print(
      UpstreamArtifactSizer.formatPrecacheTree(
        engineRevision: engineSha,
        hostOs: hostOs,
        hostArch: hostArch,
        artifacts: artifacts,
      ),
    );
  }
}

/// Registers all client patching & CAS commands onto [runner].
void addPatchCommands(CommandRunner<dynamic> runner) {
  if (!runner.commands.containsKey('inspect')) {
    runner.addCommand(InspectCommand());
  }
  runner
    ..addCommand(DownloadCommand())
    ..addCommand(UpgradeCommand())
    ..addCommand(AddCommand())
    ..addCommand(UninstallCommand())
    ..addCommand(ComponentsCommand())
    ..addCommand(PrecacheSizeCommand())
    ..addCommand(GcCommand())
    ..addCommand(ListCommand())
    ..addCommand(ImportCommand())
    ..addCommand(MissingCommand())
    ..addCommand(ReconstructCommand())
    ..addCommand(DeleteCommand());
}

/// Runs the Artifact Content-Addressable Storage (CAS) & Standalone Updater CLI.
Future<void> runPatchCli(
  List<String> args, {
  String executableName = 'patch',
  String description =
      'Artifact Content-Addressable Storage (CAS) & Standalone Updater CLI',
}) async {
  final runner = CommandRunner<void>(executableName, description);
  addPatchCommands(runner);
  await executeCliRunner(runner, args);
}
