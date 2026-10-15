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
import 'package:pachunk/src/cli/pack_cli_runner.dart';
import 'package:path/path.dart' as p;

final RegExp _positiveIntPattern = RegExp(r'^[1-9][0-9]*$');
final RegExp _vPrefixedVersionPattern = RegExp(r'^v[0-9]');
final RegExp _numericVersionPattern = RegExp(r'^[0-9]');
final RegExp _engineChangePathPattern = RegExp(
  r'^(DEPS|engine/.*|bin/internal/release-candidate-branch\.version)$',
);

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
      defaultsTo: 'sealed',
      help: 'Ingestion strategy: sealed, head.',
    )
    ..addOption(
      'compression',
      abbr: 'c',
      valueHelp: 'C',
      defaultsTo: 'fast',
      help: 'Compression profile: fast, balanced, ultra.',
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
  if (_vPrefixedVersionPattern.hasMatch(ref)) {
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
String? extractEngineContentSha(String sdkDir, {String? commit}) {
  String? readTrimmedNonEmpty(String relPath) {
    final file = File(p.join(sdkDir, relPath));
    if (!file.existsSync()) return null;
    final text = file.readAsStringSync().replaceAll(RegExp(r'\s+'), '');
    return text.isNotEmpty ? text : null;
  }

  // 1. Checked-in git pin: bin/internal/engine.version.
  final internalVer = readTrimmedNonEmpty(
    p.join('bin', 'internal', 'engine.version'),
  );
  if (internalVer != null) return internalVer;

  // 2. Fallback to `git show <commit>:bin/internal/engine.version`.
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

  // 3. Content-aware hash script if present.
  final hashScript = File(
    p.join(sdkDir, 'bin', 'internal', 'content_aware_hash.sh'),
  );
  if (!Platform.isWindows && hashScript.existsSync()) {
    final res = Process.runSync('bash', [
      hashScript.path,
    ], workingDirectory: sdkDir);
    if (res.exitCode == 0) {
      final sha = res.stdout.toString().replaceAll(RegExp(r'\s+'), '');
      if (sha.isNotEmpty) return sha;
    }
  }

  // 4. bin/cache/engine_stamp.json (`content_hash` or `git_revision`).
  final stampJsonFile = File(
    p.join(sdkDir, 'bin', 'cache', 'engine_stamp.json'),
  );
  if (stampJsonFile.existsSync()) {
    try {
      final decoded = jsonDecode(stampJsonFile.readAsStringSync());
      if (decoded is Map<String, Object?>) {
        final contentHash = (decoded['content_hash'] as String?)?.replaceAll(
          RegExp(r'\s+'),
          '',
        );
        if (contentHash != null && contentHash.isNotEmpty) return contentHash;
        final gitRev = (decoded['git_revision'] as String?)?.replaceAll(
          RegExp(r'\s+'),
          '',
        );
        if (gitRev != null && gitRev.isNotEmpty) return gitRev;
      }
    } on FormatException {
      // Ignore malformed JSON and fall through to stamp files.
    }
  }

  // 5. bin/cache/engine.stamp.
  final cacheStamp = readTrimmedNonEmpty(
    p.join('bin', 'cache', 'engine.stamp'),
  );
  if (cacheStamp != null) return cacheStamp;

  // 6. bin/cache/engine.version.
  return readTrimmedNonEmpty(p.join('bin', 'cache', 'engine.version'));
}

bool _checkGitCleanliness({
  required String sdkDir,
  required bool force,
  required bool clean,
  required bool dryRun,
  required StringSink out,
  required StringSink err,
}) {
  final statusRes = Process.runSync('git', [
    '-C',
    sdkDir,
    'status',
    '--porcelain',
  ]);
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
      return false;
    }
  }

  if (clean) {
    out.writeln(
      '🧹 Cleaning untracked and ignored files in $sdkDir (--clean specified)...',
    );
    if (dryRun) {
      out.writeln('[DRY-RUN] git -C "$sdkDir" clean -fxxd');
    } else {
      Process.runSync('git', ['-C', sdkDir, 'clean', '-fxxd']);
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

void _createOrReplaceLinkOrCopy({
  required String dirPath,
  required String targetFileName,
  required String aliasFileName,
}) {
  final targetFile = File(p.join(dirPath, targetFileName));
  if (!targetFile.existsSync()) return;

  final aliasPath = p.join(dirPath, aliasFileName);
  final existingType = FileSystemEntity.typeSync(aliasPath, followLinks: false);
  if (existingType != FileSystemEntityType.notFound) {
    FileSystemEntity.isLinkSync(aliasPath)
        ? Link(aliasPath).deleteSync()
        : File(aliasPath).deleteSync();
  }

  try {
    Link(aliasPath).createSync(targetFileName);
  } on FileSystemException {
    targetFile.copySync(aliasPath);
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

  // Check for empty-string positional arguments before ArgParser processes them.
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
  final compression = parsed.option('compression')!;
  final strategy = parsed.option('strategy')!;
  final force = parsed.flag('force');
  final clean = parsed.flag('clean');
  final trace = parsed.flag('trace');
  final dryRun = parsed.flag('dry-run');
  final countRaw = parsed.option('count');
  final countSpecified = parsed.wasParsed('count');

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

  if (!_checkGitCleanliness(
    sdkDir: sdkDir,
    force: force,
    clean: clean,
    dryRun: dryRun,
    out: stdoutSink,
    err: stderrSink,
  )) {
    return 1;
  }

  final hashes = <String>[];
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
      hashes.add(resolved);
    }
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
      'describe',
      '--tags',
      '--exact-match',
      v,
    ]);
    if (tagRes.exitCode == 0) {
      final tagName = tagRes.stdout.toString().trim();
      if (tagName.isNotEmpty) {
        aliases.add(tagName);
        if (_vPrefixedVersionPattern.hasMatch(tagName)) {
          aliases.add(tagName.substring(1));
        } else if (_numericVersionPattern.hasMatch(tagName)) {
          aliases.add('v$tagName');
        }
      }
    }

    for (final r in explicitRefs) {
      if (r.isNotEmpty && r != v) {
        final rSha = resolveGitRef(sdkDir, r);
        if (rSha == v) {
          aliases.add(r);
          if (_vPrefixedVersionPattern.hasMatch(r)) {
            aliases.add(r.substring(1));
          } else if (_numericVersionPattern.hasMatch(r)) {
            aliases.add('v$r');
          }
        }
      }
    }

    final engineSha = extractEngineContentSha(sdkDir, commit: v);
    if (engineSha != null && engineSha.isNotEmpty && engineSha != v) {
      aliases.add(engineSha);
    }
    aliases.remove(v);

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
