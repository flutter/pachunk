# Copyright 2026 The Flutter Authors
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

load("@rules_cc//cc:defs.bzl", "cc_library")

package(default_visibility = ["//visibility:public"])

cc_library(
    name = "zstd_core",
    srcs = glob([
        "lib/common/*.c",
        "lib/compress/*.c",
        "lib/decompress/*.c",
        "lib/dictBuilder/*.c",
    ]) + select({
        "@bazel_tools//src/conditions:windows": [],
        "//conditions:default": glob(["lib/decompress/*.S"]),
    }),
    hdrs = glob([
        "lib/*.h",
        "lib/common/*.h",
        "lib/compress/*.h",
        "lib/decompress/*.h",
        "lib/dictBuilder/*.h",
    ]),
    copts = select({
        "@bazel_tools//src/conditions:windows": ["/O2"],
        "//conditions:default": [
            "-O3",
            "-fPIC",
        ],
    }),
    includes = [
        "lib",
        "lib/common",
        "lib/compress",
        "lib/decompress",
        "lib/dictBuilder",
    ],
    local_defines = select({
        "@bazel_tools//src/conditions:windows": [
            "ZSTD_DLL_EXPORT=1",
            "ZSTD_DISABLE_ASM=1",
        ],
        "//conditions:default": [],
    }),
    alwayslink = True,
)
