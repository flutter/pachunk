// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:pachunk/src/cli/pack_cli_runner.dart';

export 'package:pachunk/src/cli/pack_cli_runner.dart';

/// Pachunk CLI entrypoint for building and serving content-defined chunked
/// release manifests and packfiles across any project or SDK directory tree.
Future<void> main(List<String> args) async {
  await runPackCli(
    args,
    executableName: 'pachunk_pack',
    description: 'Pachunk Release Packing & Manifest Engine CLI',
  );
}
