# Copyright 2026 The Flutter Authors
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

load("@rules_cc//cc:defs.bzl", "cc_library")

package(default_visibility = ["//visibility:public"])

cc_library(
    name = "libdeflate_core",
    srcs = glob([
        "lib/*.c",
        "lib/arm/*.c",
        "lib/x86/*.c",
    ]),
    hdrs = glob([
        "*.h",
        "lib/*.h",
        "lib/arm/*.h",
        "lib/riscv/*.h",
        "lib/x86/*.h",
    ]),
    copts = select({
        "@bazel_tools//src/conditions:windows": ["/O2"],
        "//conditions:default": [
            "-O3",
            "-fPIC",
        ],
    }),
    includes = [
        ".",
        "lib",
    ],
    local_defines = select({
        "@bazel_tools//src/conditions:windows": ["LIBDEFLATE_DLL=1"],
        "//conditions:default": [],
    }),
    alwayslink = True,
)
