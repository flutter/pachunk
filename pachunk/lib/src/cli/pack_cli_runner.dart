// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:checked_yaml/checked_yaml.dart';
import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/ci/flutter_precacher.dart';
import 'package:pachunk/ci/manifest_differ.dart';
import 'package:pachunk/ci/manifest_updater.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/packfile.dart';
import 'package:pachunk/common/progress_view.dart';
import 'package:pachunk/common/progress_view_model.dart';
import 'package:pachunk/common/project_profile.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/schema.dart'
    show FastCdcConfig, parseFlexibleInt;
import 'package:pachunk/common/tracing.dart';
import 'package:pachunk/server/pack_server.dart';
import 'package:pachunk/src/cli/exit_code.dart';
import 'package:pachunk/src/cli/inspect_command.dart';
import 'package:pachunk/tri_path_dispatcher.dart';

export 'package:pachunk/ci/manifest_differ.dart';
export 'package:pachunk/src/cli/exit_code.dart';

const List<(String, bool, String)> _kPrecacheFlags = [
  (
    'precache',
    false,
    'Precache Flutter engine artifacts before building release manifest',
  ),
  (
    'force-precache',
    false,
    'Force re-download and re-extract all precached engine artifacts',
  ),
  (
    'all-platforms',
    true,
    'Precache engine artifacts for all host and target platforms',
  ),
  ('all-targets', true, 'Precache engine artifacts for all target platforms'),
  ('no-fuchsia', true, 'Skip Fuchsia artifacts during precache'),
];

void _addPrecacheOptions(ArgParser parser) {
  for (final (name, defaultVal, help) in _kPrecacheFlags) {
    parser.addFlag(name, defaultsTo: defaultVal, help: help);
  }
  parser.addOption(
    'checkout',
    help:
        'Git ref (branch, tag, or commit) to checkout before building manifest',
  );
}

void _addUpdateOptions(ArgParser parser) {
  parser
    ..addFlag(
      'update',
      defaultsTo: false,
      help: 'Perform incremental update on an existing release manifest and packfile',
    )
    ..addOption(
      'version',
      abbr: 'v',
      help: 'Release version string (e.g. 3.44.8)',
    )
    ..addMultiOption(
      'add-dir',
      abbr: 'a',
      help: 'Directory or folder to add to the existing release (can specify multiple)',
    )
    ..addMultiOption(
      'add-file',
      help:
          'Specific file to add to the existing release (can specify multiple)',
    )
    ..addOption(
      'prefix',
      help: 'Target directory prefix path in manifest for added files (e.g. bin/cache/pkg)',
    )
    ..addMultiOption(
      'remove',
      abbr: 'r',
      help: 'Paths or prefixes to remove from the manifest (can specify multiple)',
    )
    ..addFlag(
      'compact',
      defaultsTo: false,
      help: 'Compact packfile by garbage-collecting unreferenced chunks',
    )
    ..addOption(
      'output-manifest',
      help: 'Custom output path for the updated manifest (.fb.zst, .fb, .json)',
    )
    ..addOption(
      'output-pack',
      help: 'Custom output path for the updated packfile (.pack)',
    )
    ..addOption(
      'manifest',
      help: 'Path to existing manifest file (default: inferred from out-dir and version)',
    )
    ..addOption(
      'pack',
      help: 'Path to existing packfile (default: inferred from out-dir and version)',
    );
}

void _addServerDirOptions(
  ArgParser parser, {
  String? defaultOutDir = 'served_releases',
  String help = 'Server distribution directory',
}) {
  parser
    ..addOption('out-dir', abbr: 'o', help: help, defaultsTo: defaultOutDir)
    ..addOption('dir', abbr: 'd', help: '$help (alias for --out-dir)');
}

void _addCommonPackOptions(ArgParser parser) {
  parser
    ..addOption(
      'cas-pool',
      aliases: const ['cas-dir', 'cas'],
      help: 'Parent temporary directory under which an isolated cas_pool_* subfolder is created (default: /tmp)',
    )
    ..addFlag(
      'keep-cas-pool',
      aliases: const ['keep-cas'],
      defaultsTo: false,
      help: 'Preserve temporary cas_pool_* subfolder on exit',
    )
    ..addOption(
      'compression',
      abbr: 'c',
      help:
          'Compression profile (defaults to "balanced" for --stable/--beta, "fast" otherwise). '
          'On a ~6.4 GB SDK: fast -> ~1.82 GB (~1.8m), balanced -> ~1.72 GB (~2.5m), ultra -> ~1.71 GB (~3.9m).',
      allowed: ['fast', 'balanced', 'ultra'],
      allowedHelp: {
        'fast':
            'Zstd Level 9 (~1.82 GB in ~1.8m; default for main/master & dev)',
        'balanced': 'Zstd Level 15 (btopt) (~1.72 GB in ~2.5m; default for --stable/--beta)',
        'ultra':
            'Zstd Level 22 (~1.71 GB in ~3.9m; ~13 MB smaller than balanced)',
      },
    )
    ..addOption(
      'strategy',
      abbr: 's',
      help:
          'Ingestion strategy:\n'
          '  sealed - Deterministic release builds for named version tags\n'
          '  head   - Rolling commit builds for master/contributor workflows',
      allowed: ['sealed', 'head'],
      allowedHelp: {
        'sealed': 'Deterministic release builds (default)',
        'head': 'Rolling commit builds',
      },
      defaultsTo: 'sealed',
    )
    ..addOption(
      'concurrency',
      abbr: 'j',
      help: 'Number of parallel worker isolate threads',
    )
    ..addOption(
      'profile',
      help: 'Project orchestration profile (flutter, pachunk, generic, auto, or path to profile.yaml)',
      defaultsTo: 'auto',
    );
  addCliFilterOption(parser);
  _addFastCdcOptions(parser);
}

const List<String> _kFastCdcOptionNames = [
  'cdc-profile',
  'cdc-min',
  'cdc-avg',
  'cdc-max',
  'cdc-mask-s',
  'cdc-mask-l',
  'cdc-shift',
];

void _addFastCdcOptions(ArgParser parser) {
  parser
    ..addOption(
      'cdc-profile',
      help:
          'FastCDC chunking profile (default: profile cdc_profile, or c8k for '
          'Flutter / t0 fallback). Builds record it in the manifest and .pack '
          'info blocks; updates keep the release config unless a --cdc-* flag '
          'is given.',
      allowed: FastCdcConfig.namedProfiles.keys,
      allowedHelp: const {
        't0': '4096 / 32768 / 262144, 0x7fff / 0x0fff (~24 KiB mean; production default)',
        'c32k': '8192 / 26949 / 131072, 0x1ffff / 0x1fff (~34.6 KiB mean)',
        'c24k': '4096 / 32768 / 262144, 0x7fff / 0x0fff (~24 KiB mean; alias for t0)',
        'c16k': '4096 / 13474 / 65536, 0xffff / 0x0fff (~17.3 KiB mean)',
        'c12k': '3072 / 10106 / 49152, 0xffff / 0x0fff (~13.8 KiB mean)',
        'c8k': '2048 / 6737 / 32768, 0x7fff / 0x07ff (~8.6 KiB mean)',
        'c4k': '1024 / 3369 / 16384, 0x3fff / 0x03ff (~4.2 KiB mean)',
        'c2k': '512 / 1684 / 8192, 0x1fff / 0x01ff (~2.1 KiB mean)',
      },
    )
    ..addOption(
      'cdc-min',
      valueHelp: 'BYTES',
      help: 'Override the FastCDC minimum chunk size',
    )
    ..addOption(
      'cdc-avg',
      valueHelp: 'BYTES',
      help: 'Override the FastCDC normalization point (avg / mid)',
    )
    ..addOption(
      'cdc-max',
      valueHelp: 'BYTES',
      help: 'Override the FastCDC maximum chunk size',
    )
    ..addOption(
      'cdc-mask-s',
      valueHelp: 'MASK',
      help: 'Override the FastCDC small-phase (strict) mask, e.g. 0x7fff',
    )
    ..addOption(
      'cdc-mask-l',
      valueHelp: 'MASK',
      help: 'Override the FastCDC large-phase (loose) mask, e.g. 0x0fff',
    )
    ..addOption(
      'cdc-shift',
      valueHelp: 'BITS',
      help: 'Override the FastCDC Gear fingerprint shift (default: 16)',
    );
}

bool _hasAnyFastCdcOption(ArgResults? args) {
  if (args == null) return false;
  return _kFastCdcOptionNames.any(
    (name) => args.options.contains(name) && args.wasParsed(name),
  );
}

/// Returns the FastCDC config selected by `--cdc-profile` plus any explicit
/// `--cdc-*` overrides, or `null` when no `--cdc-*` flag was given.
///
/// Throws [UsageException] for malformed values or parameter combinations
/// FastCDC cannot chunk with.
FastCdcConfig? _parseFastCdcOptions(
  ArgResults? args, [
  String usage = '',
  FastCdcConfig? baseConfig,
]) {
  if (!_hasAnyFastCdcOption(args)) {
    return null;
  }
  final nonNullArgs = args!;
  final base = nonNullArgs.wasParsed('cdc-profile')
      ? FastCdcConfig.namedProfiles[nonNullArgs['cdc-profile'] as String]!
      : (baseConfig ?? FastCdcConfig.t0);
  int? parseValue(String name) {
    if (!nonNullArgs.wasParsed(name)) return null;
    final raw = (nonNullArgs[name] as String?)?.trim() ?? '';
    final value = parseFlexibleInt(raw);
    if (value == null || value < 0) {
      throw UsageException(
        'Invalid --$name value "$raw": expected a non-negative decimal or '
        '0x-prefixed hexadecimal integer.',
        usage,
      );
    }
    return value;
  }

  final parsedAvg = parseValue('cdc-avg');
  final avgSize = parsedAvg ?? base.avgSize;
  final (
    defaultMaskS,
    defaultMaskL,
  ) = (parsedAvg != null && parsedAvg != base.avgSize)
      ? FastCdcConfig.deriveMasks(avgSize)
      : (base.maskS, base.maskL);

  final config = FastCdcConfig(
    minSize: parseValue('cdc-min') ?? base.minSize,
    avgSize: avgSize,
    maxSize: parseValue('cdc-max') ?? base.maxSize,
    maskS: parseValue('cdc-mask-s') ?? defaultMaskS,
    maskL: parseValue('cdc-mask-l') ?? defaultMaskL,
    shift: parseValue('cdc-shift') ?? base.shift,
    gearSeed: base.gearSeed,
    pdbPageSize: base.pdbPageSize,
  );
  final error = config.validationError;
  if (error != null) {
    throw UsageException('Invalid FastCDC parameters: $error', usage);
  }
  return config;
}

void _addBuildPipelineOptions(ArgParser parser, {bool includeFormat = false}) {
  _addCommonPackOptions(parser);
  if (includeFormat) {
    parser.addOption(
      'format',
      abbr: 'f',
      help: 'Manifest format: flatbuffer or json',
      allowed: ['flatbuffer', 'fb', 'json'],
      defaultsTo: 'flatbuffer',
    );
  }
  parser
    ..addFlag(
      'trim',
      aliases: const ['trimmed-framework'],
      defaultsTo: false,
      help: 'Ingest trimmed minimal Flutter framework SDK without git, tests, or non-essential files',
    )
    ..addFlag(
      'strip-cache',
      aliases: const ['no-cache'],
      defaultsTo: false,
      help: 'Omit bin/cache directory when trimming framework',
    )
    ..addOption(
      'channel',
      allowed: const ['stable', 'beta', 'master', 'main'],
      help: 'Override Flutter SDK release channel in flutter.version.json',
    )
    ..addFlag(
      'stable',
      negatable: false,
      help: 'Shorthand for --channel=stable',
    )
    ..addFlag('beta', negatable: false, help: 'Shorthand for --channel=beta')
    ..addFlag(
      'master',
      negatable: false,
      help: 'Shorthand for --channel=master',
    )
    ..addFlag('main', negatable: false, help: 'Shorthand for --channel=main')
    ..addFlag(
      'trace',
      abbr: 't',
      negatable: false,
      help: 'Record Perfetto execution trace',
    );
  _addPrecacheOptions(parser);
}

String? _parseChannelOption(ArgResults? args, [String usage = '']) {
  if (args == null) return null;
  final selections = <String>[
    if (args.wasParsed('channel') &&
        (args['channel'] as String?)?.isNotEmpty == true)
      args['channel'] as String,
    for (final ch in const ['stable', 'beta', 'master', 'main'])
      if (args.options.contains(ch) && (args[ch] as bool? ?? false)) ch,
  ];
  if (selections.isEmpty) return null;
  if (selections.length > 1) {
    throw UsageException(
      'Conflicting channel flags specified (${selections.join(', ')}); pass at most one of --channel, --stable, --beta, --master, or --main.',
      usage,
    );
  }
  return selections.single;
}

int? _parseConcurrencyOption(ArgResults? args, [String usage = '']) {
  if (args == null || !args.wasParsed('concurrency')) return null;
  final raw = (args['concurrency'] as String?)?.trim() ?? '';
  final value = int.tryParse(raw);
  if (value == null || value <= 0) {
    throw UsageException(
      'Invalid --concurrency value "$raw": must be a positive integer.',
      usage,
    );
  }
  return value;
}

String _expandTildePath(String rawPath) {
  if (rawPath == '~' || rawPath.startsWith('~/') || rawPath.startsWith(r'~\')) {
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (home != null && home.isNotEmpty) {
      return rawPath.length == 1 ? home : p.join(home, rawPath.substring(2));
    }
  }
  return rawPath;
}

Directory _resolveSafeCasDirectory(ArgResults? argResults) {
  final rawCasPath = argResults?['cas-pool'] as String?;

  if (argResults?.wasParsed('cas-pool') == true) {
    final trimmed = rawCasPath?.trim() ?? '';
    if (trimmed.isEmpty) {
      throw const CliExitException(
        ExitCode.usage,
        'Error: --cas-pool path cannot be empty.',
      );
    }
    final expanded = _expandTildePath(trimmed);
    if (File(expanded).existsSync()) {
      throw CliExitException(
        ExitCode.usage,
        'Error: --cas-pool path "$expanded" points to an existing file, not a directory.',
      );
    }
    final parentDir = Directory(expanded);
    if (!parentDir.existsSync()) {
      parentDir.createSync(recursive: true);
    }
    return parentDir.createTempSync('cas_pool_');
  }

  return Directory.systemTemp.createTempSync('cas_pool_');
}

Future<void> _withCasAndProgress({
  required ArgResults? argResults,
  required Future<void> Function(CasPool casPool, ProgressViewModel progress)
  action,
}) async {
  final keepCasPool = argResults?['keep-cas-pool'] as bool? ?? false;
  final casDir = _resolveSafeCasDirectory(argResults);
  final casPool = CasPool(casDir);
  final progress = ProgressViewModel(view: ProgressView.detect());

  final signalSubs = <StreamSubscription<ProcessSignal>>[];
  void onTerminationSignal(int exitCode) {
    progress.dispose();
    if (!keepCasPool) {
      casPool.dispose();
    }
    exit(exitCode);
  }

  if (!Platform.isWindows) {
    for (final (signal, code) in [
      (ProcessSignal.sigint, 130),
      (ProcessSignal.sigterm, 143),
    ]) {
      try {
        signalSubs.add(signal.watch().listen((_) => onTerminationSignal(code)));
      } catch (_) {}
    }
  }

  try {
    await action(casPool, progress);
  } finally {
    for (final sub in signalSubs) {
      await sub.cancel();
    }
    progress.dispose();
    if (!keepCasPool) {
      casPool.dispose();
    }
  }
}

File _locateExistingFile(
  String? explicitPath,
  List<String> candidates,
  String label,
) {
  File resolved;
  if (explicitPath != null && explicitPath.isNotEmpty) {
    resolved = File(explicitPath);
  } else {
    resolved = candidates
        .map(File.new)
        .firstWhere(
          (f) => f.existsSync(),
          orElse: () => File(candidates.first),
        );
  }
  if (!resolved.existsSync()) {
    throw CliExitException(
      ExitCode.software,
      'Error: $label does not exist: ${resolved.path}',
    );
  }
  return resolved;
}

(List<DirectoryAddition>, List<File>) _collectUpdateAdditions(
  ArgResults? argResults,
  List<String> rest,
) {
  final addDirOptions = argResults?['add-dir'] as List<String>? ?? const [];
  final addFileOptions = argResults?['add-file'] as List<String>? ?? const [];
  final prefixOption = argResults?['prefix'] as String?;

  final addDirectories = <DirectoryAddition>[];
  final addFiles = <File>[for (final path in addFileOptions) File(path)];

  void addEntityPath(String entityPath, {bool allowMissingDir = true}) {
    final type = FileSystemEntity.typeSync(entityPath);
    if (type == FileSystemEntityType.file) {
      addFiles.add(File(entityPath));
    } else if (allowMissingDir || type == FileSystemEntityType.directory) {
      addDirectories.add(
        DirectoryAddition(Directory(entityPath), targetPrefix: prefixOption),
      );
    }
  }

  for (final addPath in addDirOptions) {
    addEntityPath(addPath);
  }
  if (rest.length >= 2 && addDirOptions.isEmpty && addFileOptions.isEmpty) {
    addEntityPath(rest[1], allowMissingDir: false);
  }

  return (addDirectories, addFiles);
}

String _resolveUpdateVersion(
  ArgResults? argResults,
  List<String> rest,
  String usage,
) {
  final explicitManifest = argResults?['manifest'] as String?;
  final optVersion = argResults?['version'] as String?;
  if (rest.isEmpty &&
      explicitManifest == null &&
      (optVersion == null || optVersion.isEmpty)) {
    throw UsageException(
      'Usage: pachunk_pack inject --update <version> [options]\n'
      '       pachunk_pack inject <version> --update [--add-dir <dir>] [--remove <prefix>] [options]\n'
      '       pachunk_pack update <version> [--add-dir <dir>] [--remove <prefix>] [options]',
      usage,
    );
  }
  if (rest.isNotEmpty) return rest.first;
  if (optVersion != null && optVersion.isNotEmpty) return optVersion;
  return '1.0.0';
}

FastCdcConfig? _resolveUpdateFastCdcOptions(
  ArgResults? args,
  File manifestFile,
  File packFile,
  ProjectProfile profile, [
  String usage = '',
]) {
  if (!_hasAnyFastCdcOption(args)) return null;
  var baseFastCdc = profile.defaultFastCdcConfig ?? FastCdcConfig.t0;
  if (!args!.wasParsed('cdc-profile')) {
    final existingManifest = ManifestConverter.load(manifestFile.path);
    final oldHeader = PackfileReader.readHeaderFromFileSync(packFile);
    final existingInfo = ManifestUpdater.resolveExistingInfoBlock(
      existingManifest: existingManifest,
      oldHeader: oldHeader,
    );
    baseFastCdc = FastCdcConfig.fromInfoBlock(
      existingInfo,
      fallback: baseFastCdc,
    );
  }
  return _parseFastCdcOptions(args, usage, baseFastCdc);
}

Future<void> _runIncrementalUpdate({
  required ArgResults? argResults,
  required List<String> rest,
  required String usage,
}) async {
  final version = _resolveUpdateVersion(argResults, rest, usage);
  final outDir =
      argResults?['dir'] as String? ??
      argResults?['out-dir'] as String? ??
      (rest.length > 2 ? rest[2] : 'served_releases');

  final targetDir = Directory(outDir);
  final manifestsDir = Directory(p.join(targetDir.path, 'manifests'));
  final packsDir = Directory(p.join(targetDir.path, 'packs'));

  final manifestFile = _locateExistingFile(argResults?['manifest'] as String?, [
    for (final dir in [manifestsDir.path, targetDir.path])
      for (final ext in ['fb.zst', 'fb', 'json', 'db'])
        p.join(dir, 'manifest_$version.$ext'),
  ], 'Manifest file');
  final packFile = _locateExistingFile(argResults?['pack'] as String?, [
    p.join(packsDir.path, '$version.pack'),
    p.join(targetDir.path, '$version.pack'),
  ], 'Packfile');

  final (addDirectories, addFiles) = _collectUpdateAdditions(argResults, rest);
  final removeOptions = argResults?['remove'] as List<String>? ?? const [];
  final compact = argResults?['compact'] as bool? ?? false;
  final outputManifestOpt = argResults?['output-manifest'] as String?;
  final outputPackOpt = argResults?['output-pack'] as String?;
  final pathFilter = parseCliPathFilter(argResults);
  final compressionLevel = CompressionLevel.fromString(
    argResults?['compression'] as String? ?? 'fast',
  );
  final concurrency = _parseConcurrencyOption(argResults, usage);
  final profileOpt = argResults?['profile'] as String? ?? 'auto';
  final firstAddDir = addDirectories.isNotEmpty
      ? addDirectories.first.directory
      : null;
  final profile = profileOpt == 'auto'
      ? (firstAddDir != null
            ? ProjectProfile.detectForDirectory(firstAddDir)
            : ProjectProfile.flutter)
      : ProjectProfile.byId(profileOpt, sourceDir: firstAddDir);

  final fastCdcOverride = _resolveUpdateFastCdcOptions(
    argResults,
    manifestFile,
    packFile,
    profile,
    usage,
  );

  await _withCasAndProgress(
    argResults: argResults,
    action: (casPool, progress) async {
      progress.log(
        '💉 [CI] Incrementally updating release $version in ${targetDir.path}...',
      );
      final updater = ManifestUpdater(
        concurrency: concurrency,
        casPool: casPool,
        progress: progress,
        profile: profile,
        pathFilter: pathFilter,
      );

      final result = await updater.update(
        manifestFile: manifestFile,
        packFile: packFile,
        addDirectories: addDirectories,
        addFiles: addFiles,
        removePrefixes: removeOptions,
        compact: compact,
        outputManifestPath: outputManifestOpt ?? manifestFile.path,
        outputPackPath: outputPackOpt ?? packFile.path,
        version: version,
        compression: compressionLevel,
        createEngineAlias: true,
        sourceDir: firstAddDir,
        profile: profile,
        filter: pathFilter,
        fastCdcConfig: fastCdcOverride,
      );

      final summary = StringBuffer()
        ..writeln(
          '✅ Updated release $version cleanly in ${result.duration.inMilliseconds} ms:',
        )
        ..writeln('   Manifest:  ${result.manifestPath}')
        ..writeln(
          '   Packfile:  ${result.packPath} (${(result.packBytes / 1024 / 1024).toStringAsFixed(2)} MB)',
        )
        ..writeln(
          '   Files:     ${result.totalFiles} (+${result.addedFiles}, -${result.removedFiles}, =${result.retainedFiles})',
        )
        ..write(
          '   Chunks:    ${result.totalChunks} (+${result.newChunks} new, ${result.reusedChunks} reused)',
        );
      progress.complete(summary.toString());
    },
  );
}

class _BuildPipelineConfig {
  final CompressionLevel compressionLevel;
  final IngestStrategy ingestStrategy;
  final bool enableTrace;
  final bool trim;
  final bool stripCache;
  final String? channel;
  final ProjectProfile profile;
  final PathFilter? pathFilter;
  final int? concurrency;
  final FastCdcConfig fastCdcConfig;

  const _BuildPipelineConfig({
    required this.compressionLevel,
    required this.ingestStrategy,
    required this.enableTrace,
    required this.trim,
    required this.stripCache,
    required this.channel,
    required this.profile,
    required this.pathFilter,
    required this.concurrency,
    required this.fastCdcConfig,
  });

  factory _BuildPipelineConfig.fromArgs(ArgResults? args, Directory sdkDir) {
    final trim = args?['trim'] as bool? ?? false;
    final profileOpt = args?['profile'] as String? ?? 'auto';
    final profile = profileOpt == 'auto'
        ? (trim
              ? ProjectProfile.flutter
              : ProjectProfile.detectForDirectory(sdkDir))
        : ProjectProfile.byId(profileOpt, sourceDir: sdkDir);
    final defaultFastCdc = profile.defaultFastCdcConfig ?? FastCdcConfig.t0;
    final fastCdcConfig =
        _parseFastCdcOptions(args, '', defaultFastCdc) ?? defaultFastCdc;
    final channel = _parseChannelOption(args);
    final defaultCompression = (channel == 'stable' || channel == 'beta')
        ? 'balanced'
        : 'fast';
    return _BuildPipelineConfig(
      compressionLevel: CompressionLevel.fromString(
        (args?.wasParsed('compression') == true
                ? args!['compression'] as String?
                : null) ??
            defaultCompression,
      ),
      ingestStrategy: IngestStrategy.fromString(
        args?['strategy'] as String? ?? 'sealed',
      ),
      enableTrace: args?['trace'] as bool? ?? false,
      trim: trim,
      stripCache: args?['strip-cache'] as bool? ?? false,
      channel: channel,
      profile: profile,
      pathFilter: parseCliPathFilter(args),
      concurrency: _parseConcurrencyOption(args),
      fastCdcConfig: fastCdcConfig,
    );
  }
}

bool _shouldRunPrecache({
  required ArgResults? argResults,
  required _BuildPipelineConfig config,
}) {
  if (config.profile.id != 'flutter') return false;
  final explicitPrecache = argResults?['precache'] as bool? ?? false;
  final forcePrecache = argResults?['force-precache'] as bool? ?? false;
  final checkoutRef = argResults?['checkout'] as String?;
  final hasCheckout = checkoutRef != null && checkoutRef.isNotEmpty;
  return explicitPrecache || forcePrecache || hasCheckout;
}

Future<void> _maybePrecache({
  required ArgResults? argResults,
  required _BuildPipelineConfig config,
  required Directory sdkDir,
  required ProgressViewModel progress,
}) async {
  final shouldRun = _shouldRunPrecache(argResults: argResults, config: config);
  if (!shouldRun) return;
  await FlutterPrecacher.prepareAndPrecache(
    sdkDir: sdkDir,
    checkoutRef: argResults?['checkout'] as String?,
    allPlatforms: argResults?['all-platforms'] as bool? ?? true,
    allTargets: argResults?['all-targets'] as bool? ?? true,
    force: argResults?['force-precache'] as bool? ?? false,
    noFuchsia: argResults?['no-fuchsia'] as bool? ?? true,
    progress: progress,
  );
}

Future<void> _runBuildPipeline({
  required ArgResults? argResults,
  required String version,
  required Directory sdkDir,
  required String outputDbPath,
  required String outputPackPath,
  required String Function(ProjectProfile profile) startLogMessage,
  required String traceFilePath,
  required String traceLabel,
  required void Function(
    CiManifestBuildResult result,
    int elapsedMs,
    ProgressViewModel progress,
  )
  onCompleted,
}) async {
  if (!sdkDir.existsSync()) {
    throw CliExitException(
      ExitCode.software,
      'Error: SDK directory does not exist: ${sdkDir.path}',
    );
  }

  final config = _BuildPipelineConfig.fromArgs(argResults, sdkDir);
  final traceRecorder = config.enableTrace ? TraceRecorder() : null;

  await _withCasAndProgress(
    argResults: argResults,
    action: (casPool, progress) async {
      await _maybePrecache(
        argResults: argResults,
        config: config,
        sdkDir: sdkDir,
        progress: progress,
      );

      progress.log(startLogMessage(config.profile));
      if (!config.fastCdcConfig.isDefault) {
        progress.log('   FastCDC: ${config.fastCdcConfig}');
      }
      final sw = clock.stopwatch()..start();

      final builder = CiManifestBuilder(
        casPool: casPool,
        tracer: traceRecorder,
        concurrency: config.concurrency,
        progress: progress,
        compression: config.compressionLevel,
        strategy: config.ingestStrategy,
        trim: config.trim,
        stripCache: config.stripCache,
        channel: config.channel,
        profile: config.profile,
        pathFilter: config.pathFilter,
        fastCdcConfig: config.fastCdcConfig,
      );
      final result = await builder.buildManifest(
        sourceDir: sdkDir,
        version: version,
        outputDbPath: outputDbPath,
        outputPackPath: outputPackPath,
        progress: progress,
        compression: config.compressionLevel,
        strategy: config.ingestStrategy,
        trim: config.trim,
        stripCache: config.stripCache,
        channel: config.channel,
        profile: config.profile,
        filter: config.pathFilter,
        fastCdcConfig: config.fastCdcConfig,
      );
      sw.stop();

      onCompleted(result, sw.elapsedMilliseconds, progress);

      if (config.enableTrace && traceRecorder != null) {
        traceRecorder.saveToFile(traceFilePath);
        print('   $traceLabel $traceFilePath (Open in ui.perfetto.dev)');
      }
    },
  );
}

/// Manifest container extensions, longest first.
const List<String> _kManifestExtensions = [
  '.fb.zst',
  '.fb',
  '.zst',
  '.json',
  '.db',
  '.sqlite',
];

/// Strips one manifest container extension from [path] without touching
/// dotted version segments (`manifest_3.47.5.fb.zst` -> `manifest_3.47.5`).
String _stripFbZstExtension(String path) {
  for (final ext in _kManifestExtensions) {
    if (path.endsWith(ext)) return path.substring(0, path.length - ext.length);
  }
  return path;
}

/// Default packfile path next to [manifestPath], mirroring the
/// `packs/<version>.pack` server layout: `<dir>/manifest_3.47.5.fb.zst` ->
/// `<dir>/3.47.5.pack`.
String _defaultPackPathFor(String manifestPath) {
  final stem = _stripFbZstExtension(manifestPath);
  final base = p.basename(stem);
  const prefix = 'manifest_';
  final packBase = base.startsWith(prefix) && base.length > prefix.length
      ? base.substring(prefix.length)
      : base;
  final dir = p.dirname(stem);
  return dir == '.' ? '$packBase.pack' : p.join(dir, '$packBase.pack');
}

/// Command to generate sample lightweight releases for testing.
class SampleCommand extends Command<void> {
  @override
  final String name = 'sample';
  @override
  final String description =
      'Generates lightweight sample release directories (3.44.7, 3.44.8, 3.44.9) for testing.';
  @override
  final List<String> aliases = const ['generate-sample', 'generate-samples'];

  SampleCommand() {
    _addServerDirOptions(
      argParser,
      defaultOutDir: null,
      help: 'Target directory for sample releases',
    );
    argParser.addFlag(
      'synthetic',
      abbr: 's',
      negatable: false,
      help: 'Force synthetic lightweight mock generation instead of copying real engine binaries',
    );
  }

  @override
  Future<void> run() async {
    final rest = argResults?.rest ?? const [];
    final outDir =
        argResults?['dir'] as String? ??
        argResults?['out-dir'] as String? ??
        (rest.isNotEmpty ? rest.first : 'sample_releases');
    final forceSynthetic = argResults?['synthetic'] as bool? ?? false;

    final target = Directory(outDir);
    if (!target.existsSync()) {
      target.createSync(recursive: true);
    }

    print(
      '📦 Generating sample Flutter releases (3.44.7, 3.44.8, 3.44.9) in ${target.path}...',
    );
    for (final v in ['3.44.7', '3.44.8', '3.44.9']) {
      final vDir = Directory(p.join(target.path, v));
      await SampleReleaseGenerator.generateRelease(
        targetDir: vDir,
        version: v,
        forceSynthetic: forceSynthetic,
      );
      print('  ├─ ✅ Generated $v in ${vDir.path}');
    }
    print('✨ Sample releases ready for testing in ${target.path}!');
  }
}

/// Command to build a release manifest DB and packfile from an SDK directory.
class BuildCommand extends Command<void> {
  @override
  final String name = 'build';
  @override
  final String description =
      'Scans SDK directory, applies Tri-Path routing, and emits FlatBuffer manifest (.fb.zst) and .pack';
  @override
  final List<String> aliases = const ['manifest-build', 'ingest'];

  BuildCommand() {
    argParser
      ..addOption(
        'version',
        abbr: 'v',
        help: 'Release version string (e.g. 3.44.8)',
      )
      ..addOption(
        'output',
        abbr: 'o',
        help: 'Path to output FlatBuffer manifest (alias for --db)',
      )
      ..addOption('db', abbr: 'd', help: 'Path to output FlatBuffer manifest')
      ..addOption('pack', abbr: 'p', help: 'Path to output packfile (.pack)');
    _addBuildPipelineOptions(argParser, includeFormat: true);
  }

  (String, Directory) _parseBuildTarget() {
    final rest = argResults?.rest ?? const [];
    final optVersion = argResults?['version'] as String?;
    if (optVersion != null && optVersion.isNotEmpty) {
      if (rest.isEmpty) {
        throw UsageException(
          'Usage: pachunk_pack ingest <sdk_dir> -v <version> [options]',
          usage,
        );
      }
      return (optVersion, Directory(rest[0]));
    }
    if (rest.length < 2) {
      throw UsageException(
        'Usage: pachunk_pack build <version> <sdk_dir> [output_manifest] [options]',
        usage,
      );
    }
    return (rest[0], Directory(rest[1]));
  }

  @override
  Future<void> run() async {
    final rest = argResults?.rest ?? const [];
    final optVersion = argResults?['version'] as String?;
    final (version, sdkDir) = _parseBuildTarget();

    final outputDbPath =
        argResults?['output'] as String? ??
        argResults?['db'] as String? ??
        (rest.length > 2 && optVersion == null
            ? rest[2]
            : 'manifest_$version.fb.zst');
    final outputPackPath =
        argResults?['pack'] as String? ?? _defaultPackPathFor(outputDbPath);
    final format = argResults?['format'] as String? ?? 'flatbuffer';

    await _runBuildPipeline(
      argResults: argResults,
      version: version,
      sdkDir: sdkDir,
      outputDbPath: outputDbPath,
      outputPackPath: outputPackPath,
      startLogMessage: (profile) =>
          '🚀 [CI] Building release manifest & packfile for $version from ${sdkDir.path} (profile: ${profile.id})...',
      traceFilePath: '${p.withoutExtension(outputDbPath)}_trace.json.gz',
      traceLabel: 'Trace Log:  ',
      onCompleted: (result, elapsedMs, progress) {
        if (format.toLowerCase() == 'json') {
          final jsonPath = '${_stripFbZstExtension(outputDbPath)}.json';
          ManifestConverter.convert(result.manifestPath, jsonPath);
          progress.log('   JSON:        $jsonPath');
        }
        progress.complete(_formatBuildSummary(result, elapsedMs));
      },
    );
  }

  static String _formatBuildSummary(
    CiManifestBuildResult result,
    int elapsedMs,
  ) {
    final summary = StringBuffer()
      ..writeln('✅ Manifest & Pack build complete:')
      ..writeln('   Manifest:    ${result.manifestPath}');
    if (result.packPath != null) {
      summary.writeln(
        '   Packfile:    ${result.packPath} (${(result.packBytes / 1024 / 1024).toStringAsFixed(2)} MB)',
      );
    }
    summary
      ..writeln(
        '   Files:       ${result.totalFiles} (${(result.totalUncompressedBytes / 1024 / 1024).toStringAsFixed(2)} MB)',
      )
      ..writeln(
        '   Chunks:      ${result.totalChunks} (${result.uniqueChunks} unique 128-bit hashes)',
      )
      ..writeln(
        '   Tri-Path:    ${result.normalizedCdcCount} normalized_cdc | ${result.directCdcCount} cdc | ${result.blobCount} blob',
      )
      ..write('   Wall Time:   $elapsedMs ms');
    return summary.toString();
  }
}

/// Command to inject a release into server distribution directory.
class InjectCommand extends Command<void> {
  @override
  final String name = 'inject';
  @override
  final String description =
      'Builds release manifest DB and packfile into a server output directory (supports incremental updates via --update).';
  @override
  final List<String> aliases = const ['pack'];

  InjectCommand() {
    _addServerDirOptions(argParser);
    _addBuildPipelineOptions(argParser);
    _addUpdateOptions(argParser);
  }

  @override
  Future<void> run() async {
    final isUpdate = argResults?['update'] as bool? ?? false;
    final rest = argResults?.rest ?? const [];

    if (isUpdate) {
      await _runIncrementalUpdate(
        argResults: argResults,
        rest: rest,
        usage: usage,
      );
      return;
    }

    requirePositionalArgs(
      argResults,
      2,
      'Usage: pachunk_pack inject <version> <sdk_dir> [options]',
      usage,
    );

    final version = rest[0];
    final sdkDir = Directory(rest[1]);
    final outDir =
        argResults?['dir'] as String? ??
        argResults?['out-dir'] as String? ??
        'served_releases';
    final targetDir = Directory(outDir);
    final manifestsDir = Directory(p.join(targetDir.path, 'manifests'));
    final packsDir = Directory(p.join(targetDir.path, 'packs'));

    if (!manifestsDir.existsSync()) manifestsDir.createSync(recursive: true);
    if (!packsDir.existsSync()) packsDir.createSync(recursive: true);

    await _runBuildPipeline(
      argResults: argResults,
      version: version,
      sdkDir: sdkDir,
      outputDbPath: p.join(manifestsDir.path, 'manifest_$version.fb.zst'),
      outputPackPath: p.join(packsDir.path, '$version.pack'),
      startLogMessage: (profile) =>
          '💉 [CI] Injecting release $version into ${targetDir.path} (profile: ${profile.id})...',
      traceFilePath: p.join(
        targetDir.path,
        'manifests',
        '${version}_trace.json.gz',
      ),
      traceLabel: 'Trace Log:',
      onCompleted: (result, elapsedMs, progress) {
        _writeUncompressedFbCopy(
          result.manifestPath,
          p.join(manifestsDir.path, 'manifest_$version.fb'),
        );
        final summary = StringBuffer()
          ..writeln('✅ Injected release $version cleanly in $elapsedMs ms:')
          ..writeln('   Manifest:  ${result.manifestPath}')
          ..writeln(
            '   Packfile:  ${result.packPath} (${(result.packBytes / 1024 / 1024).toStringAsFixed(2)} MB)',
          );
        progress.complete(summary.toString());
      },
    );
  }

  static void _writeUncompressedFbCopy(
    String compressedPath,
    String uncompressedFbPath,
  ) {
    try {
      final decompressedFbBytes = TriPathDispatcher.decompressZstd(
        File(compressedPath).readAsBytesSync(),
      );
      File(uncompressedFbPath).writeAsBytesSync(decompressedFbBytes);
    } catch (_) {}
  }
}

/// Command to incrementally update an existing manifest & packfile.
class UpdateCommand extends Command<void> {
  @override
  final String name = 'update';
  @override
  final String description =
      'Incrementally updates an existing release manifest and packfile with added/removed files and chunk deduplication.';
  @override
  final List<String> aliases = const ['manifest-update', 'patch-update'];

  UpdateCommand() {
    _addServerDirOptions(argParser);
    _addCommonPackOptions(argParser);
    _addUpdateOptions(argParser);
  }

  @override
  Future<void> run() async {
    await _runIncrementalUpdate(
      argResults: argResults,
      rest: argResults?.rest ?? const [],
      usage: usage,
    );
  }
}

/// Command to run the lightweight Range HTTP server.
class ServeCommand extends Command<void> {
  @override
  final String name = 'serve';
  @override
  final String description =
      'Starts lightweight HTTP server supporting Range requests for manifests and packfiles.';
  @override
  final List<String> aliases = const ['server'];

  ServeCommand() {
    _addServerDirOptions(
      argParser,
      defaultOutDir: '.',
      help: 'Root directory containing manifests/ and packs/',
    );
    argParser
      ..addOption(
        'port',
        abbr: 'p',
        help: 'Port to listen on',
        defaultsTo: '8080',
      )
      ..addOption('host', help: 'Host to bind to', defaultsTo: '127.0.0.1')
      ..addFlag(
        'http2',
        help: 'Serve multiplexed HTTP/2 (h2c) instead of HTTP/1.1',
        defaultsTo: true,
      );
  }

  @override
  Future<void> run() async {
    final rest = argResults?.rest ?? const [];
    final dirPath = rest.isNotEmpty
        ? rest.first
        : (argResults?['dir'] as String? ??
              argResults?['out-dir'] as String? ??
              '.');
    final port = int.tryParse(argResults?['port'] as String? ?? '8080') ?? 8080;
    final host = argResults?['host'] as String? ?? '127.0.0.1';
    final useHttp2 = argResults?['http2'] as bool? ?? true;

    final rootDir = Directory(dirPath);
    if (!rootDir.existsSync()) {
      throw CliExitException(
        ExitCode.software,
        'Error: Server root directory does not exist: ${rootDir.path}',
      );
    }

    final server = await PackServer.startServer(
      rootDir: rootDir,
      host: host,
      port: port,
      useHttp2: useHttp2,
    );
    print(
      '🌐 Flutter Artifact HTTP Server (${useHttp2 ? "h2c" : "HTTP/1.1"}) listening at: ${server.url}',
    );
    print('   Serving directory: ${rootDir.absolute.path}');
    print('   Endpoints:');
    print('     - GET /manifests/<version>.fb.zst');
    print('     - GET /packs/<version>.pack (supports Range requests)');
    print('     - GET /status');
    print('   Press Ctrl+C to stop.');

    await _awaitServerShutdown(server);
  }

  static Future<void> _awaitServerShutdown(PackServer server) async {
    final shutdownCompleter = Completer<void>();
    StreamSubscription<ProcessSignal>? sigintSub;
    StreamSubscription<ProcessSignal>? sigtermSub;

    Future<void> handleSignal(ProcessSignal _) async {
      if (shutdownCompleter.isCompleted) return;
      print('\nShutting down server...');
      await server.stop();
      shutdownCompleter.complete();
    }

    try {
      sigintSub = ProcessSignal.sigint.watch().listen(handleSignal);
      if (!Platform.isWindows) {
        sigtermSub = ProcessSignal.sigterm.watch().listen(handleSignal);
      }
      await shutdownCompleter.future;
    } finally {
      await sigintSub?.cancel();
      await sigtermSub?.cancel();
    }
  }
}

/// Command for manifest utilities and format conversions.
class ManifestCommand extends Command<void> {
  @override
  final String name = 'manifest';
  @override
  final String description =
      'Manifest utilities including bi-directional format conversion (.fb.zst <-> .fb <-> .json) and semantic manifest diffing.';

  ManifestCommand() {
    addSubcommand(ManifestConvertSubcommand());
    addSubcommand(ManifestDiffSubcommand());
  }
}

class ManifestConvertSubcommand extends Command<void> {
  @override
  final String name = 'convert';
  @override
  final String description =
      'Converts manifest between FlatBuffer (.fb.zst, .fb) and JSON (.json) formats.';

  ManifestConvertSubcommand() {
    argParser
      ..addOption('out', abbr: 'o', help: 'Path to output converted manifest')
      ..addOption(
        'output',
        help: 'Path to output converted manifest (alias for --out)',
      );
  }

  @override
  Future<void> run() async {
    final rest = argResults?.rest ?? const [];
    final optOut =
        argResults?['out'] as String? ?? argResults?['output'] as String?;
    final String inputPath;
    final String outputPath;

    if (optOut != null && optOut.isNotEmpty) {
      if (rest.isEmpty) {
        throw UsageException(
          'Usage: pachunk_pack manifest convert <input_manifest> --out <output_manifest>',
          usage,
        );
      }
      inputPath = rest[0];
      outputPath = optOut;
    } else {
      if (rest.length < 2) {
        throw UsageException(
          'Usage: pachunk_pack manifest convert <input_manifest> <output_manifest>',
          usage,
        );
      }
      inputPath = rest[0];
      outputPath = rest[1];
    }

    print('🔄 Converting manifest: $inputPath ➡️  $outputPath...');
    final sw = clock.stopwatch()..start();
    ManifestConverter.convert(inputPath, outputPath);
    sw.stop();
    print('✅ Converted manifest cleanly in ${sw.elapsedMilliseconds} ms');
  }
}

void _addDiffFormatOptions(ArgParser parser) {
  parser
    ..addFlag(
      'verbose',
      abbr: 'v',
      defaultsTo: false,
      help: 'Display all file-level differences when diffing manifests',
    )
    ..addFlag(
      'json',
      defaultsTo: false,
      help: 'Output comparison report in JSON format',
    )
    ..addOption(
      'coalesce-gap',
      defaultsTo: '4096',
      help:
          'Maximum byte gap between missing chunks merged into one HTTP '
          'Range request when simulating manifest wire bytes (-1 to disable).',
    );
}

int _parseCoalesceGapOption(ArgResults? args, [String usage = '']) {
  final raw = (args?['coalesce-gap'] as String?)?.trim() ?? '4096';
  final parsed = int.tryParse(raw);
  if (parsed == null || parsed < -1) {
    throw UsageException(
      'Invalid --coalesce-gap value "$raw": expected an integer >= -1.',
      usage,
    );
  }
  return parsed;
}

class ManifestDiffSubcommand extends Command<void> {
  @override
  final String name = 'diff';
  @override
  final String description =
      'Compares two release manifests (.fb.zst, .fb, .json, .db) to report file, size, SHA-256, and chunk differences.';

  ManifestDiffSubcommand() {
    _addDiffFormatOptions(argParser);
  }

  @override
  Future<void> run() async {
    final rest = requirePositionalArgs(
      argResults,
      2,
      'Usage: pachunk_pack manifest diff <manifest_a> <manifest_b> [--verbose] [--json]',
      usage,
    );
    final coalesceGapThreshold = _parseCoalesceGapOption(argResults, usage);
    final fileA = _locateExistingFile(rest[0], [rest[0]], 'Manifest file');
    final fileB = _locateExistingFile(rest[1], [rest[1]], 'Manifest file');
    await ManifestDiffer.diffManifests(
      fileA,
      fileB,
      verbose: argResults?['verbose'] == true,
      jsonOutput: argResults?['json'] == true,
      coalesceGapThreshold: coalesceGapThreshold,
    );
  }
}

/// Command to diff two files or directories using Tri-Path and FastCDC.
class DiffCommand extends Command<void> {
  @override
  final String name = 'diff';
  @override
  final String description =
      'Analyzes and reports FastCDC chunk reuse and delta wire size between two files, manifests, or directories.';

  DiffCommand() {
    argParser.addFlag(
      'zucchini',
      help: 'Also evaluate Zucchini normalization for executable binaries',
      defaultsTo: true,
    );
    _addDiffFormatOptions(argParser);
    addCliFilterOption(argParser);
    _addFastCdcOptions(argParser);
  }

  @override
  Future<void> run() async {
    final rest = requirePositionalArgs(
      argResults,
      2,
      'Usage: pachunk_pack diff <source_file_or_dir> <target_file_or_dir>',
      usage,
    );
    // Manifest diffs reuse the recorded chunks; file and directory diffs
    // chunk with the selected FastCDC parameters.
    final fastCdcConfig =
        _parseFastCdcOptions(argResults, usage) ?? FastCdcConfig.t0;
    final coalesceGapThreshold = _parseCoalesceGapOption(argResults, usage);

    final srcFile = File(rest[0]);
    final tgtFile = File(rest[1]);
    final srcDir = Directory(rest[0]);
    final tgtDir = Directory(rest[1]);

    if (srcFile.existsSync() && tgtFile.existsSync()) {
      if (ManifestDiffer.isManifestFile(srcFile) &&
          ManifestDiffer.isManifestFile(tgtFile)) {
        await ManifestDiffer.diffManifests(
          srcFile,
          tgtFile,
          verbose: argResults?['verbose'] == true,
          jsonOutput: argResults?['json'] == true,
          coalesceGapThreshold: coalesceGapThreshold,
        );
        return;
      }
      await ManifestDiffer.diffSingleFiles(
        srcFile,
        tgtFile,
        evaluateZucchini: argResults?['zucchini'] == true,
        fastCdcConfig: fastCdcConfig,
      );
      return;
    }

    if (srcDir.existsSync() && tgtDir.existsSync()) {
      await ManifestDiffer.diffDirectories(
        srcDir,
        tgtDir,
        filter: parseCliPathFilter(argResults),
        fastCdcConfig: fastCdcConfig,
        evaluateZucchini: argResults?['zucchini'] == true,
      );
      return;
    }

    throw const CliExitException(
      ExitCode.software,
      'Error: Both source and target must exist and be of the same type (both files or both directories).',
    );
  }
}

class SchemaCommand extends Command<void> {
  @override
  final String name = 'schema';

  @override
  final String description =
      'Export, install, configure VS Code for, or validate Pachunk YAML profile schemas';

  SchemaCommand() {
    argParser
      ..addFlag(
        'install',
        defaultsTo: false,
        help: 'Install profile.schema.json into \$HOME/.pachunk/schemas/ (or \$PACHUNK_HOME/schemas/)',
      )
      ..addFlag(
        'stdout',
        defaultsTo: false,
        help: 'Print the generated JSON Schema to stdout',
      )
      ..addOption(
        'output',
        abbr: 'o',
        help: 'Write the generated JSON Schema to a specific file path',
      )
      ..addFlag(
        'init-vscode',
        defaultsTo: false,
        help: 'Install the schema into \$HOME/.pachunk/schemas/ and configure VS Code yaml.schemas',
      )
      ..addFlag(
        'global',
        defaultsTo: true,
        help: 'Configure global VS Code User settings.json (use --no-global for workspace .vscode/settings.json)',
      )
      ..addMultiOption(
        'validate',
        help: 'Validate one or more YAML profile files against YamlProfileSpec',
      );
  }

  @override
  Future<void> run() async {
    final args = argResults!;
    final install = args['install'] as bool;
    final toStdout = args['stdout'] as bool;
    final outputPath = args['output'] as String?;
    final initVsCode = args['init-vscode'] as bool;
    final global = args['global'] as bool;
    final validateFiles = <String>[
      ...(args['validate'] as List<String>),
      ...args.rest,
    ];

    if (validateFiles.isNotEmpty) {
      _validateProfileFiles(validateFiles);
      if (!install && !toStdout && outputPath == null && !initVsCode) {
        return;
      }
    }

    if (toStdout) {
      stdout.write(PachunkHome.formatJsonSchema());
      return;
    }

    if (outputPath != null) {
      final outFile = File(outputPath);
      outFile.parent.createSync(recursive: true);
      outFile.writeAsStringSync(PachunkHome.formatJsonSchema());
      stdout.writeln('✓ Exported JSON Schema to ${outFile.path}');
      return;
    }

    if (initVsCode) {
      final schemaFile = PachunkHome.ensureSchemaInstalled();
      final settingsFile = PachunkHome.configureVsCodeSettings(global: global);
      stdout.writeln('✓ Installed JSON Schema: ${schemaFile.path}');
      stdout.writeln('✓ Configured VS Code yaml.schemas: ${settingsFile.path}');
      return;
    }

    final schemaFile = PachunkHome.ensureSchemaInstalled();
    stdout.writeln('✓ Installed JSON Schema: ${schemaFile.path}');
    stdout.writeln(
      '  Add to the top of any YAML profile:\n'
      '  # yaml-language-server: \$schema=${schemaFile.absolute.uri}',
    );
  }

  static void _validateProfileFiles(List<String> validateFiles) {
    var hasValidationError = false;
    for (final path in validateFiles) {
      final file = PachunkHome.resolveProfileFile(path) ?? File(path);
      if (!file.existsSync()) {
        stderr.writeln('✗ YAML profile file not found: $path');
        hasValidationError = true;
        continue;
      }
      try {
        final spec = YamlProfileSpec.fromYamlString(
          file.readAsStringSync(),
          sourceUrl: file.absolute.uri,
        );
        stdout.writeln(
          '✓ Validated ${file.path} (id: ${spec.id}, name: ${spec.name})',
        );
      } on ParsedYamlException catch (e) {
        stderr.writeln(
          '✗ Invalid YAML profile (${file.path}):\n${e.formattedMessage ?? e.message}',
        );
        hasValidationError = true;
      }
    }
    if (hasValidationError) {
      throw const CliExitException(ExitCode.data);
    }
  }
}

/// Registers all packing & server commands onto [runner].
void addPackCommands(CommandRunner<dynamic> runner) {
  if (!runner.commands.containsKey('inspect')) {
    runner.addCommand(InspectCommand());
  }
  runner
    ..addCommand(SampleCommand())
    ..addCommand(BuildCommand())
    ..addCommand(InjectCommand())
    ..addCommand(UpdateCommand())
    ..addCommand(ServeCommand())
    ..addCommand(ManifestCommand())
    ..addCommand(DiffCommand())
    ..addCommand(SchemaCommand());
}

/// Runs the Release Packing & Manifest Engine CLI.
Future<void> runPackCli(
  List<String> args, {
  String executableName = 'pack',
  String description = 'Release Packing & Manifest Engine CLI',
}) async {
  final runner = CommandRunner<void>(executableName, description);
  addPackCommands(runner);
  await executeCliRunner(runner, args);
}
