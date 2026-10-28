// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:args/command_runner.dart';

import 'package:pachunk/src/cli/pack_cli_runner.dart';
import 'package:pachunk/src/cli/patch_cli_runner.dart';

export 'package:pachunk/src/cli/exit_code.dart';
export 'package:pachunk/src/cli/pack_cli_runner.dart';
export 'package:pachunk/src/cli/patch_cli_runner.dart';

const Set<String> _kPackSubcommands = {
  'build',
  'ingest',
  'manifest-build',
  'inject',
  'pack',
  'update',
  'manifest-update',
  'patch-update',
  'serve',
  'server',
  'manifest',
  'diff',
  'inspect',
  'sample',
  'generate-sample',
  'generate-samples',
  'schema',
  '--help',
  '-h',
  'help',
};

/// Unified Pachunk ("patch + chunk") CLI entrypoint combining release packing,
/// manifest building, HTTP range serving, and in-place Zero-CAS delta patching.
Future<void> runPachunkCli(
  List<String> args, {
  String executableName = 'pachunk',
  String description = 'Pachunk: Content-Defined Chunking, Binary Disassembly & Zero-CAS Delta Patcher',
}) async {
  if (args.isNotEmpty) {
    if (args.first == 'patch') {
      await runPatchCli(
        args.sublist(1),
        executableName: '$executableName patch',
        description: 'Pachunk Artifact Content-Addressable Storage (CAS) & Standalone Updater CLI',
      );
      return;
    }
    if (args.first == 'pack' &&
        (args.length == 1 || _kPackSubcommands.contains(args[1]))) {
      await runPackCli(
        args.sublist(1),
        executableName: '$executableName pack',
        description: 'Pachunk Release Packing & Manifest Engine CLI',
      );
      return;
    }
  }

  final runner = CommandRunner<void>(executableName, description);
  addPackCommands(runner);
  addPatchCommands(runner);
  await executeCliRunner(runner, args);
}
