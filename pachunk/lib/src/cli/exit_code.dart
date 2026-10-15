// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:pachunk/common/path_filter.dart';

/// POSIX / BSD `sysexits.h` process exit codes for Pachunk CLI executables.
extension type const ExitCode(int code) implements int {
  /// Successful termination (`EX_OK`).
  static const ExitCode success = ExitCode(0);

  /// General runtime or software failure (`EXIT_FAILURE`).
  static const ExitCode software = ExitCode(1);

  /// Command-line usage error (`EX_USAGE`).
  static const ExitCode usage = ExitCode(64);

  /// Input data format or schema validation error (`EX_DATAERR`).
  static const ExitCode data = ExitCode(65);
}

/// Exception thrown by CLI commands to unwind `try`/`finally` cleanup blocks
/// before terminating the process with [exitCode] at the top-level CLI runner.
class CliExitException implements Exception {
  final int exitCode;
  final String? message;

  const CliExitException(this.exitCode, [this.message]);

  @override
  String toString() => message ?? 'CliExitException(exitCode: $exitCode)';
}

/// Registers the standard `--filter` multi-option on [parser].
void addCliFilterOption(ArgParser parser) {
  parser.addMultiOption(
    'filter',
    help:
        'Exclude paths matching glob or regex pattern (gitignore-style; '
        'prefix with "!" to re-include, e.g. --filter ".git/**" --filter "dev/**")',
  );
}

/// Parses a [PathFilter] from `--filter` arguments on [args], or `null` if none.
PathFilter? parseCliPathFilter(ArgResults? args) {
  final raw = args?['filter'] as List<String>?;
  if (raw == null || raw.isEmpty) return null;
  final filter = PathFilter.fromCliPatterns(raw);
  return filter.isEmpty ? null : filter;
}

/// Validates that [argResults] contains at least [minCount] positional arguments,
/// throwing a [UsageException] with [usageLine] and [usage] if fewer are present.
List<String> requirePositionalArgs(
  ArgResults? argResults,
  int minCount,
  String usageLine,
  String usage,
) {
  final rest = argResults?.rest ?? const <String>[];
  if (rest.length < minCount) {
    throw UsageException(usageLine, usage);
  }
  return rest;
}

/// Executes [runner] with [args], mapping [UsageException], [CliExitException],
/// and unhandled exceptions to [ExitCode] process exits after `finally` blocks unwind.
Future<ExitCode> executeCliRunner(
  CommandRunner<dynamic> runner,
  List<String> args,
) async {
  try {
    await runner.run(args);
    return ExitCode.success;
  } on UsageException catch (e) {
    stderr.writeln(e.message);
    stderr.writeln(e.usage);
    exit(ExitCode.usage);
  } on CliExitException catch (e) {
    if (e.message != null && e.message!.isNotEmpty) {
      stderr.writeln(e.message);
    }
    if (e.exitCode != ExitCode.success) {
      exit(e.exitCode);
    }
    return ExitCode.success;
  } catch (e, st) {
    stderr.writeln('Error: $e');
    if (args.contains('--verbose')) {
      stderr.writeln(st);
    }
    exit(ExitCode.software);
  }
}
