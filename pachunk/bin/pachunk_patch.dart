// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:pachunk/src/cli/patch_cli_runner.dart';

export 'package:pachunk/src/cli/patch_cli_runner.dart';

/// Pachunk CLI entrypoint for in-place Zero-CAS upgrades and CAS management
/// across any project or SDK directory tree.
Future<void> main(List<String> args) async {
  await runPatchCli(
    args,
    executableName: 'pachunk_patch',
    description: 'Pachunk Artifact Content-Addressable Storage (CAS) & Standalone Updater CLI',
  );
}
