#!/usr/bin/env bash
# Copyright 2026 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

set -euo pipefail

if ! command -v dart >/dev/null 2>&1; then
  export PATH="${PATH}:/opt/flutter/stable/bin:/opt/flutter/bin:/usr/local/bin"
fi

ROOT_DIR="${BUILD_WORKSPACE_DIRECTORY:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PACHUNK_DIR="${ROOT_DIR}/pachunk"

if [ ! -f "${PACHUNK_DIR}/.dart_tool/package_config.json" ]; then
  (cd "${PACHUNK_DIR}" && (dart pub get --offline >/dev/null 2>&1 || dart pub get >/dev/null 2>&1 || true))
fi

# Locate exact Bazel-built dependencies if running under Bazel or in workspace
if [ -z "${LIBZUCCHINI_PATH:-}" ]; then
  if [ -n "${RUNFILES_DIR:-}" ] && [ -f "${RUNFILES_DIR}/_main/zucchini/libzucchini.so" ]; then
    export LIBZUCCHINI_PATH="${RUNFILES_DIR}/_main/zucchini/libzucchini.so"
  elif [ -f "${ROOT_DIR}/bazel-bin/zucchini/libzucchini.so" ]; then
    export LIBZUCCHINI_PATH="${ROOT_DIR}/bazel-bin/zucchini/libzucchini.so"
  fi
fi

if [ -z "${LIBZSTD_PATH:-}" ]; then
  if [ -n "${RUNFILES_DIR:-}" ] && [ -f "${RUNFILES_DIR}/_main/third_party/zstd/libzstd.so" ]; then
    export LIBZSTD_PATH="${RUNFILES_DIR}/_main/third_party/zstd/libzstd.so"
  elif [ -f "${ROOT_DIR}/bazel-bin/third_party/zstd/libzstd.so" ]; then
    export LIBZSTD_PATH="${ROOT_DIR}/bazel-bin/third_party/zstd/libzstd.so"
  fi
fi

cd "${ROOT_DIR}"
exec dart --old_gen_heap_size=32768 --packages="${PACHUNK_DIR}/.dart_tool/package_config.json" "${PACHUNK_DIR}/bin/pachunk_patch.dart" "$@"
