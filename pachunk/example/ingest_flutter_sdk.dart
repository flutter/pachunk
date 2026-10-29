// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// Example CI script demonstrating how to batch-ingest Flutter SDK git commits
/// or release tags into content-addressable manifests and packfiles with
/// dual-keyed version tag and engine content SHA aliases.
///
/// Usage:
/// ```bash
/// dart run example/ingest_flutter_sdk.dart --sdk-dir=/path/to/flutter 3.44.8 3.44.9
/// dart run example/ingest_flutter_sdk.dart --sdk-dir=/path/to/flutter --count=4 HEAD
/// ```
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:pachunk/src/cli/pack_cli_runner.dart';
import 'package:path/path.dart' as p;

final RegExp _positiveIntPattern = RegExp(r'^[1-9][0-9]*$');
final RegExp _vPrefixedVersionPattern = RegExp(r'^v[0-9]+\.[0-9]+');
final RegExp _vPrefixedDigitPattern = RegExp(r'^v[0-9]');
final RegExp _numericVersionPattern = RegExp(r'^[0-9]+\.[0-9]+');
final RegExp _safeAliasNamePattern = RegExp(r'^[a-zA-Z0-9._+-]+$');
final RegExp _engineChangePathPattern = RegExp(
  r'^(DEPS|engine/.*|bin/internal/release-candidate-branch\.version)$',
);

/// FastCDC options forwarded verbatim to `pachunk_pack ingest`.
const List<String> _kFastCdcOptionNames = [
  'cdc-profile',
  'cdc-min',
  'cdc-avg',
  'cdc-max',
  'cdc-mask-s',
  'cdc-mask-l',
  'cdc-shift',
];

ArgParser _buildArgParser() {
  return ArgParser()
    ..addMultiOption(
      'commit',
      valueHelp: 'REF',
      help: 'Git ref, branch, or commit SHA to ingest (can specify multiple).',
    )
    ..addMultiOption(
      'version',
      abbr: 'v',
      valueHelp: 'VER',
      help: 'Release version tag or string (alias for --commit).',
    )
    ..addOption(
      'count',
      abbr: 'n',
      valueHelp: 'N',
      help:
          'Number of commits to ingest ending at the anchor ref '
          '(default: 4 when no ref is provided).',
    )
    ..addOption(
      'strategy',
      abbr: 's',
      valueHelp: 'S',
      allowed: const ['sealed', 'head'],
      defaultsTo: 'sealed',
      help: 'Ingestion strategy: sealed, head.',
    )
    ..addOption(
      'channel',
      allowed: const ['stable', 'beta', 'master', 'main'],
      help: 'Flutter SDK release channel: stable, beta, master, main.',
    )
    ..addFlag(
      'stable',
      negatable: false,
      help: 'Set release channel to stable (shorthand for --channel=stable).',
    )
    ..addFlag(
      'beta',
      negatable: false,
      help: 'Set release channel to beta (shorthand for --channel=beta).',
    )
    ..addFlag(
      'master',
      negatable: false,
      help: 'Set release channel to master (shorthand for --channel=master).',
    )
    ..addFlag(
      'main',
      negatable: false,
      help: 'Set release channel to main (shorthand for --channel=main).',
    )
    ..addOption(
      'compression',
      abbr: 'c',
      valueHelp: 'C',
      allowed: const ['fast', 'balanced', 'ultra'],
      help:
          'Compression profile (defaults to "balanced" for --stable/--beta, '
          '"fast" otherwise). On a ~6.4 GB SDK: fast -> ~1.82 GB (~1.8m), '
          'balanced -> ~1.72 GB (~2.5m), ultra -> ~1.71 GB (~3.9m).',
    )
    ..addOption(
      'sdk-dir',
      abbr: 'S',
      valueHelp: 'PATH',
      defaultsTo: p.join(
        Directory.systemTemp.path,
        'flutter_releases',
        'master_head',
      ),
      help: 'Flutter SDK git checkout directory.',
    )
    ..addOption(
      'output-dir',
      abbr: 'o',
      aliases: const ['dir'],
      valueHelp: 'DIR',
      defaultsTo: p.join(Directory.systemTemp.path, 'served_releases'),
      help: 'Base output directory for manifests and packs.',
    )
    ..addOption(
      'cas-pool',
      aliases: const ['cas'],
      valueHelp: 'DIR',
      help: 'Parent temporary directory under which an isolated cas_pool_* subfolder is created (default: /tmp).',
    )
    ..addFlag(
      'keep-cas-pool',
      aliases: const ['keep-cas'],
      negatable: false,
      help: 'Preserve temporary cas_pool_* subfolder on exit.',
    )
    ..addOption(
      'concurrency',
      abbr: 'j',
      valueHelp: 'N',
      help: 'Number of parallel worker isolate threads.',
    )
    ..addOption(
      'cdc-profile',
      valueHelp: 'PROFILE',
      allowed: const [
        't0',
        'c32k',
        'c24k',
        'c16k',
        'c12k',
        'c8k',
        'c4k',
        'c2k',
      ],
      help:
          'FastCDC chunking profile forwarded to pachunk_pack '
          '(default: profile default, c8k for Flutter).',
    )
    ..addOption(
      'cdc-min',
      valueHelp: 'BYTES',
      help: 'FastCDC minimum chunk size override.',
    )
    ..addOption(
      'cdc-avg',
      valueHelp: 'BYTES',
      help: 'FastCDC normalization point (avg / mid) override.',
    )
    ..addOption(
      'cdc-max',
      valueHelp: 'BYTES',
      help: 'FastCDC maximum chunk size override.',
    )
    ..addOption(
      'cdc-mask-s',
      valueHelp: 'MASK',
      help: 'FastCDC small-phase mask override (e.g. 0x7fff).',
    )
    ..addOption(
      'cdc-mask-l',
      valueHelp: 'MASK',
      help: 'FastCDC large-phase mask override (e.g. 0x0fff).',
    )
    ..addOption(
      'cdc-shift',
      valueHelp: 'BITS',
      help: 'FastCDC Gear fingerprint shift override.',
    )
    ..addFlag(
      'force',
      abbr: 'f',
      negatable: false,
      help: 'Force proceeding despite modified or staged files in SDK repo.',
    )
    ..addFlag(
      'clean',
      negatable: false,
      help: 'Clean untracked files (git clean -fxxd) in SDK repo before ingestion.',
    )
    ..addFlag(
      'trace',
      abbr: 't',
      negatable: false,
      help: 'Record Perfetto execution trace (.json.gz).',
    )
    ..addFlag(
      'dry-run',
      abbr: 'd',
      negatable: false,
      help: 'Print commands without executing them.',
    )
    ..addFlag(
      'help',
      abbr: 'h',
      negatable: false,
      help: 'Show this help message.',
    );
}

void _printUsage(StringSink out, ArgParser parser) {
  out.writeln(
    'Usage: ingest_flutter_sdk.dart [OPTIONS] [ANCHOR_REF | COMMIT_HASHES...]',
  );
  out.writeln();
  out.writeln(
    'Batch ingests Flutter SDK git commits or tags into release manifests and packfiles.',
  );
  out.writeln();
  out.writeln('Options:');
  out.writeln(parser.usage);
}

/// Resolves a git ref, tag (with or without a leading `v`), branch, or commit
/// prefix in [sdkDir] to a full 40-character commit SHA, or returns `null`.
String? resolveGitRef(String sdkDir, String ref) {
  if (ref.isEmpty) return null;

  String? tryRevParse(String candidate) {
    final res = Process.runSync('git', [
      '-C',
      sdkDir,
      'rev-parse',
      '--verify',
      '--quiet',
      '$candidate^{commit}',
    ]);
    if (res.exitCode == 0) {
      final sha = res.stdout.toString().trim();
      if (sha.isNotEmpty) return sha;
    }
    return null;
  }

  const refPrefixes = <String>[
    '',
    'refs/tags/',
    'refs/heads/',
    'refs/remotes/origin/',
    'origin/',
  ];

  // 1. Direct resolution.
  final direct = tryRevParse(ref);
  if (direct != null) return direct;

  // 2. If ref starts with 'v' + digit (e.g. v3.44.8), try without 'v'.
  if (_vPrefixedDigitPattern.hasMatch(ref)) {
    final withoutV = ref.substring(1);
    for (final prefix in refPrefixes) {
      final sha = tryRevParse('$prefix$withoutV');
      if (sha != null) return sha;
    }
  }

  // 3. If ref does not start with 'v', try with 'v' prepended (e.g. 3.44.8 -> v3.44.8).
  if (!ref.startsWith('v')) {
    final withV = 'v$ref';
    for (final prefix in refPrefixes) {
      final sha = tryRevParse('$prefix$withV');
      if (sha != null) return sha;
    }
  }

  // 4. Try standard tag/branch/remote prefixes on the raw ref.
  for (final prefix in refPrefixes.skip(1)) {
    final sha = tryRevParse('$prefix$ref');
    if (sha != null) return sha;
  }

  return null;
}

/// Returns `true` if [commit] modified `DEPS`, files under `engine/`, or
/// `bin/internal/release-candidate-branch.version`.
bool didEngineChange(String sdkDir, String commit) {
  final res = Process.runSync('git', [
    '-C',
    sdkDir,
    'diff-tree',
    '--no-commit-id',
    '--name-only',
    '-r',
    '--root',
    commit,
  ]);
  if (res.exitCode != 0) return false;
  for (final rawLine in const LineSplitter().convert(res.stdout.toString())) {
    final line = rawLine.trim().replaceAll(r'\', '/');
    if (line.isNotEmpty && _engineChangePathPattern.hasMatch(line)) {
      return true;
    }
  }
  return false;
}

/// Extracts the Flutter engine content SHA from [sdkDir] (or [commit]).
///
/// Checks the content-aware hash first (both on `master` and on release
/// branches), falling back to `bin/cache/engine_stamp.json`,
/// `bin/internal/engine.version`, `bin/cache/engine.stamp`, and
/// `bin/cache/engine.version`.
String? extractEngineContentSha(String sdkDir, {String? commit}) {
  String? readTrimmedNonEmpty(String relPath) {
    final file = File(p.join(sdkDir, relPath));
    if (!file.existsSync()) return null;
    final text = file.readAsStringSync().replaceAll(RegExp(r'\s+'), '');
    return text.isNotEmpty ? text : null;
  }

  final headSha = resolveGitRef(sdkDir, 'HEAD');
  final commitSha = (commit != null && commit.isNotEmpty)
      ? (resolveGitRef(sdkDir, commit) ?? commit)
      : null;
  final isCommitAtHead = commitSha == null || commitSha == headSha;

  String? computeGitTreeContentHash(String targetRef) {
    final lsTreeRes = Process.runSync('git', [
      '-C',
      sdkDir,
      'ls-tree',
      targetRef,
      '--',
      'DEPS',
      'engine',
      'bin/internal/release-candidate-branch.version',
    ]);
    if (lsTreeRes.exitCode != 0) return null;
    final treeText = lsTreeRes.stdout.toString().replaceAll('\r\n', '\n');
    if (treeText.trim().isEmpty) return null;
    final payload = utf8.encode(treeText);
    final header = utf8.encode('blob ${payload.length}\x00');
    return sha1.convert(<int>[...header, ...payload]).toString();
  }

  // 1. Content-aware hash script (or git ls-tree hash when querying a
  // non-HEAD commit such as during --dry-run).
  if (!isCommitAtHead) {
    final treeHash = computeGitTreeContentHash(commitSha);
    if (treeHash != null) return treeHash;
  } else {
    final hashScript = File(
      p.join(
        sdkDir,
        'bin',
        'internal',
        Platform.isWindows ? 'content_aware_hash.ps1' : 'content_aware_hash.sh',
      ),
    );
    if (hashScript.existsSync()) {
      final res = Process.runSync(
        Platform.isWindows ? 'powershell' : 'bash',
        Platform.isWindows
            ? [
                '-NoProfile',
                '-NonInteractive',
                '-ExecutionPolicy',
                'Bypass',
                '-File',
                hashScript.path,
              ]
            : [hashScript.path],
        workingDirectory: sdkDir,
        environment: {
          ...Platform.environment,
          'LUCI_CONTEXT': Platform.environment['LUCI_CONTEXT'] ?? '1',
        },
      );
      if (res.exitCode == 0) {
        final sha = res.stdout.toString().replaceAll(RegExp(r'\s+'), '');
        if (sha.isNotEmpty) return sha;
      }
    }
    if (commitSha != null) {
      final treeHash = computeGitTreeContentHash(commitSha);
      if (treeHash != null) return treeHash;
    }
  }

  // 2. bin/cache/engine_stamp.json (`content_hash` or `git_revision`).
  if (isCommitAtHead) {
    final stampJsonFile = File(
      p.join(sdkDir, 'bin', 'cache', 'engine_stamp.json'),
    );
    if (stampJsonFile.existsSync()) {
      try {
        final decoded = jsonDecode(stampJsonFile.readAsStringSync());
        if (decoded case {'content_hash': final String rawHash}) {
          final contentHash = rawHash.replaceAll(RegExp(r'\s+'), '');
          if (contentHash.isNotEmpty) return contentHash;
        }
        if (decoded case {'git_revision': final String rawRev}) {
          final gitRev = rawRev.replaceAll(RegExp(r'\s+'), '');
          if (gitRev.isNotEmpty) return gitRev;
        }
      } on FormatException {
        // Ignore malformed JSON and fall through to stamp files.
      }
    }
  }

  // 3. Release-branch checked-in git pin: `git show <commit>:bin/internal/engine.version`
  // or `bin/internal/engine.version` on disk.
  if (commit != null && commit.isNotEmpty) {
    final res = Process.runSync('git', [
      '-C',
      sdkDir,
      'show',
      '$commit:bin/internal/engine.version',
    ]);
    if (res.exitCode == 0) {
      final sha = res.stdout.toString().replaceAll(RegExp(r'\s+'), '');
      if (sha.isNotEmpty) return sha;
    }
  }
  if (isCommitAtHead) {
    final internalVer = readTrimmedNonEmpty(
      p.join('bin', 'internal', 'engine.version'),
    );
    if (internalVer != null) return internalVer;
  }

  // 4. bin/cache/engine.stamp.
  if (isCommitAtHead) {
    final cacheStamp = readTrimmedNonEmpty(
      p.join('bin', 'cache', 'engine.stamp'),
    );
    if (cacheStamp != null) return cacheStamp;

    // 5. bin/cache/engine.version.
    return readTrimmedNonEmpty(p.join('bin', 'cache', 'engine.version'));
  }
  return null;
}

({bool ok, bool hasUntrackedFiles}) _checkGitCleanliness({
  required String sdkDir,
  required bool force,
  required StringSink err,
}) {
  final statusRes = Process.runSync('git', [
    '-C',
    sdkDir,
    'status',
    '--porcelain',
  ]);
  if (statusRes.exitCode != 0) {
    err.writeln(
      'Error: git status failed in $sdkDir: ${statusRes.stderr.toString().trim()}',
    );
    return (ok: false, hasUntrackedFiles: false);
  }
  var hasTrackedChanges = false;
  var hasUntrackedFiles = false;

  for (final line in const LineSplitter().convert(
    statusRes.stdout.toString(),
  )) {
    if (line.trim().isEmpty) continue;
    if (line.startsWith('??')) {
      hasUntrackedFiles = true;
    } else {
      hasTrackedChanges = true;
    }
  }

  if (hasTrackedChanges) {
    if (force) {
      err.writeln(
        '⚠️  Warning: Staged/modified changes detected in $sdkDir, '
        'but proceeding due to --force.',
      );
    } else {
      err.writeln('Error: Staged or modified changes detected in $sdkDir.');
      err.writeln('Please commit, stash, or pass --force to proceed.');
      return (ok: false, hasUntrackedFiles: hasUntrackedFiles);
    }
  }
  return (ok: true, hasUntrackedFiles: hasUntrackedFiles);
}

bool _cleanOrWarnUntracked({
  required String sdkDir,
  required bool clean,
  required bool hasUntrackedFiles,
  required bool dryRun,
  required StringSink out,
  required StringSink err,
}) {
  if (clean) {
    out.writeln(
      '🧹 Cleaning untracked and ignored files in $sdkDir (--clean specified)...',
    );
    if (dryRun) {
      out.writeln('[DRY-RUN] git -C "$sdkDir" clean -fxxd');
    } else {
      final cleanRes = Process.runSync('git', ['-C', sdkDir, 'clean', '-fxxd']);
      if (cleanRes.exitCode != 0) {
        err.writeln(
          'Error: git clean failed in $sdkDir: ${cleanRes.stderr.toString().trim()}',
        );
        return false;
      }
    }
  } else if (hasUntrackedFiles) {
    err.writeln('⚠️  Warning: Untracked files detected in $sdkDir.');
    err.writeln(
      '   To avoid dirty artifacts in builds, consider running: '
      'git -C "$sdkDir" clean -fxxd',
    );
  }
  return true;
}

String? _normalizeAliasName(String rawRef) {
  var name = rawRef.trim();
  for (final prefix in const [
    'refs/tags/',
    'refs/heads/',
    'refs/remotes/origin/',
    'origin/',
  ]) {
    if (name.startsWith(prefix)) {
      name = name.substring(prefix.length);
      break;
    }
  }
  if (name.isEmpty ||
      name == 'HEAD' ||
      name == '.' ||
      name == '..' ||
      !_safeAliasNamePattern.hasMatch(name)) {
    return null;
  }
  return name;
}

void _addAliasWithVersionCounterpart(Set<String> aliases, String rawCandidate) {
  final normalized = _normalizeAliasName(rawCandidate);
  if (normalized == null) return;
  aliases.add(normalized);
  if (_vPrefixedVersionPattern.hasMatch(normalized)) {
    aliases.add(normalized.substring(1));
  } else if (_numericVersionPattern.hasMatch(normalized)) {
    aliases.add('v$normalized');
  }
}

void _createOrReplaceLinkOrCopy({
  required String dirPath,
  required String targetFileName,
  required String aliasFileName,
}) {
  final targetFile = File(p.join(dirPath, targetFileName));
  if (!targetFile.existsSync()) return;

  final aliasPath = p.join(dirPath, aliasFileName);
  final existingType = FileSystemEntity.typeSync(aliasPath, followLinks: false);
  if (existingType == FileSystemEntityType.directory) return;
  if (existingType != FileSystemEntityType.notFound) {
    try {
      existingType == FileSystemEntityType.link
          ? Link(aliasPath).deleteSync()
          : File(aliasPath).deleteSync();
    } on FileSystemException {
      return;
    }
  }

  try {
    Link(aliasPath).createSync(targetFileName);
  } on FileSystemException {
    try {
      targetFile.copySync(aliasPath);
    } on FileSystemException {
      // Ignore fallback copy failure.
    }
  }
}

/// Runs the Flutter SDK batch commit ingestion workflow and returns an exit code.
Future<int> runIngestFlutterSdk(
  List<String> args, {
  StringSink? out,
  StringSink? err,
  Future<void> Function(List<String> packArgs)? packRunner,
}) async {
  final stdoutSink = out ?? stdout;
  final stderrSink = err ?? stderr;
  final parser = _buildArgParser();

  final ArgResults parsed;
  try {
    parsed = parser.parse(args);
  } on ArgParserException catch (e) {
    stderrSink.writeln('Error: ${e.message}');
    return 1;
  }

  if (parsed.flag('help')) {
    _printUsage(stdoutSink, parser);
    return 0;
  }

  final sdkDir = parsed.option('sdk-dir')!;
  final outputDir = parsed.option('output-dir')!;
  final casPool = parsed.option('cas-pool');
  final casPoolSpecified = parsed.wasParsed('cas-pool');
  final keepCasPool = parsed.flag('keep-cas-pool');
  final concurrencyRaw = parsed.option('concurrency');
  final concurrencySpecified = parsed.wasParsed('concurrency');
  final strategy = parsed.option('strategy')!;
  final channelSelections = <String>[
    if (parsed.wasParsed('channel') &&
        parsed.option('channel')?.isNotEmpty == true)
      parsed.option('channel')!,
    for (final ch in const ['stable', 'beta', 'master', 'main'])
      if (parsed.flag(ch)) ch,
  ];
  if (channelSelections.length > 1) {
    stderrSink.writeln(
      'Error: Conflicting channel flags (${channelSelections.join(', ')}); '
      'specify at most one of --channel, --stable, --beta, --master, or --main.',
    );
    return 1;
  }
  final resolvedChannel = channelSelections.singleOrNull;
  final compression = parsed.wasParsed('compression')
      ? parsed.option('compression')!
      : (resolvedChannel == 'stable' || resolvedChannel == 'beta')
      ? 'balanced'
      : 'fast';
  final force = parsed.flag('force');
  final clean = parsed.flag('clean');
  final trace = parsed.flag('trace');
  final dryRun = parsed.flag('dry-run');
  final countRaw = parsed.option('count');
  final countSpecified = parsed.wasParsed('count');
  // Forward only explicitly given FastCDC flags; pachunk_pack validates them.
  final fastCdcArgs = <String>[
    for (final name in _kFastCdcOptionNames)
      if (parsed.wasParsed(name)) '--$name=${parsed.option(name)}',
  ];

  if (casPoolSpecified && (casPool == null || casPool.trim().isEmpty)) {
    stderrSink.writeln('Error: --cas-pool cannot be empty.');
    return 1;
  }
  if (concurrencySpecified &&
      (concurrencyRaw == null ||
          !_positiveIntPattern.hasMatch(concurrencyRaw))) {
    stderrSink.writeln(
      "Error: --concurrency must be a positive integer, got '${concurrencyRaw ?? ''}'.",
    );
    return 1;
  }

  final explicitRefs = <String>[
    ...parsed.multiOption('commit'),
    ...parsed.multiOption('version'),
    ...parsed.rest,
  ];

  var count = 4;
  if (countSpecified) {
    if (countRaw == null || !_positiveIntPattern.hasMatch(countRaw)) {
      stderrSink.writeln(
        "Error: --count must be a positive integer, got '${countRaw ?? ''}'.",
      );
      return 1;
    }
    count = int.parse(countRaw);
    if (explicitRefs.length > 1) {
      stderrSink.writeln(
        'Error: --count cannot be combined with multiple commit/version arguments.',
      );
      return 1;
    }
  }

  if (!Directory(sdkDir).existsSync()) {
    stderrSink.writeln("Error: SDK directory '$sdkDir' does not exist.");
    return 1;
  }

  final isGitRes = Process.runSync('git', [
    '-C',
    sdkDir,
    'rev-parse',
    '--is-inside-work-tree',
  ]);
  if (isGitRes.exitCode != 0) {
    stderrSink.writeln('Error: $sdkDir is not a git repository.');
    return 1;
  }

  final cleanliness = _checkGitCleanliness(
    sdkDir: sdkDir,
    force: force,
    err: stderrSink,
  );
  if (!cleanliness.ok) {
    return 1;
  }

  final hashes = <String>[];
  final explicitRefsByCommit = <String, List<String>>{};
  if (explicitRefs.isEmpty) {
    final revList = Process.runSync('git', [
      '-C',
      sdkDir,
      'rev-list',
      '--reverse',
      '-n',
      '$count',
      'HEAD',
    ]);
    if (revList.exitCode != 0) {
      stderrSink.writeln(
        'Error: git rev-list failed in $sdkDir: ${revList.stderr.toString().trim()}',
      );
      return 1;
    }
    for (final line in const LineSplitter().convert(
      revList.stdout.toString(),
    )) {
      if (line.trim().isNotEmpty) hashes.add(line.trim());
    }
  } else if (explicitRefs.length == 1) {
    final ref = explicitRefs.single;
    final resolved = resolveGitRef(sdkDir, ref);
    if (resolved == null) {
      stderrSink.writeln("Error: Could not resolve git ref '$ref' in $sdkDir.");
      return 1;
    }
    (explicitRefsByCommit[resolved] ??= <String>[]).add(ref);
    if (countSpecified) {
      final revList = Process.runSync('git', [
        '-C',
        sdkDir,
        'rev-list',
        '--reverse',
        '-n',
        '$count',
        resolved,
      ]);
      if (revList.exitCode != 0) {
        stderrSink.writeln(
          'Error: git rev-list failed in $sdkDir: ${revList.stderr.toString().trim()}',
        );
        return 1;
      }
      for (final line in const LineSplitter().convert(
        revList.stdout.toString(),
      )) {
        if (line.trim().isNotEmpty) hashes.add(line.trim());
      }
    } else {
      hashes.add(resolved);
    }
  } else {
    for (final ref in explicitRefs) {
      final resolved = resolveGitRef(sdkDir, ref);
      if (resolved == null) {
        stderrSink.writeln(
          "Error: Could not resolve git ref '$ref' in $sdkDir.",
        );
        return 1;
      }
      (explicitRefsByCommit[resolved] ??= <String>[]).add(ref);
      hashes.add(resolved);
    }
  }

  if (!_cleanOrWarnUntracked(
    sdkDir: sdkDir,
    clean: clean,
    hasUntrackedFiles: cleanliness.hasUntrackedFiles,
    dryRun: dryRun,
    out: stdoutSink,
    err: stderrSink,
  )) {
    return 1;
  }

  if (hashes.isEmpty) {
    stdoutSink.writeln('No commits found to process.');
    return 0;
  }

  final manifestsDir = p.join(outputDir, 'manifests');
  final packsDir = p.join(outputDir, 'packs');
  if (!dryRun) {
    Directory(manifestsDir).createSync(recursive: true);
    Directory(packsDir).createSync(recursive: true);
  }

  stdoutSink.writeln('Found ${hashes.length} commit(s) to process:');
  for (final h in hashes) {
    stdoutSink.writeln('  - $h');
  }

  final targetHashSet = hashes.toSet();
  final executePack = packRunner ?? (packArgs) => runPackCli(packArgs);

  for (final v in hashes) {
    stdoutSink.writeln();
    stdoutSink.writeln('🚀 Ingesting commit: $v');
    final manifestOut = p.join(manifestsDir, 'manifest_$v.fb.zst');
    final packOut = p.join(packsDir, '$v.pack');
    final packArgs = <String>[
      'ingest',
      sdkDir,
      '-v',
      v,
      '--checkout=$v',
      '--all-platforms',
      '--all-targets',
      '--trim',
      '--compression=$compression',
      '--strategy=$strategy',
      if (resolvedChannel != null) '--channel=$resolvedChannel',
      if (casPool != null && casPool.trim().isNotEmpty)
        '--cas-pool=${casPool.trim()}',
      if (keepCasPool) '--keep-cas-pool',
      if (concurrencyRaw != null) '--concurrency=$concurrencyRaw',
      ...fastCdcArgs,
      '-o',
      manifestOut,
      '-p',
      packOut,
      if (trace) '--trace',
    ];

    if (dryRun) {
      stdoutSink.writeln('[DRY-RUN] pachunk_pack ${packArgs.join(' ')}');
    } else {
      await executePack(packArgs);
    }

    // Collect tag and engine content SHA aliases for dual-keyed lookup.
    final aliases = <String>{};
    final tagRes = Process.runSync('git', [
      '-C',
      sdkDir,
      'tag',
      '--points-at',
      v,
    ]);
    if (tagRes.exitCode == 0) {
      for (final rawTag in const LineSplitter().convert(
        tagRes.stdout.toString(),
      )) {
        final tagName = rawTag.trim();
        if (tagName.isNotEmpty) {
          _addAliasWithVersionCounterpart(aliases, tagName);
        }
      }
    }

    for (final r in explicitRefsByCommit[v] ?? const <String>[]) {
      if (r.isNotEmpty && r != v) {
        _addAliasWithVersionCounterpart(aliases, r);
      }
    }

    final engineSha = extractEngineContentSha(sdkDir, commit: v);
    if (engineSha != null && engineSha.isNotEmpty && engineSha != v) {
      final normalizedSha = _normalizeAliasName(engineSha);
      if (normalizedSha != null) {
        aliases.add(normalizedSha);
      }
    }
    aliases.removeAll(targetHashSet);

    for (final alias in aliases) {
      if (dryRun) {
        stdoutSink.writeln('   [DRY-RUN] Linking alias $alias -> $v');
      } else {
        for (final suffix in const [
          '.fb.zst',
          '.fb',
          '.json',
          '.db',
          '.fb_trace.json.gz',
          '_trace.json.gz',
        ]) {
          _createOrReplaceLinkOrCopy(
            dirPath: manifestsDir,
            targetFileName: 'manifest_$v$suffix',
            aliasFileName: 'manifest_$alias$suffix',
          );
        }
        _createOrReplaceLinkOrCopy(
          dirPath: packsDir,
          targetFileName: '$v.pack',
          aliasFileName: '$alias.pack',
        );
      }
    }
  }

  stdoutSink.writeln();
  stdoutSink.writeln('✅ Successfully processed ${hashes.length} commit(s).');
  return 0;
}

Future<void> main(List<String> args) async {
  exitCode = await runIngestFlutterSdk(args);
}
