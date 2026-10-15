// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BUILD_BUILD_CONFIG_H_
#define BUILD_BUILD_CONFIG_H_

#if defined(__APPLE__)
#define BUILDFLAG_INTERNAL_IS_MAC() (1)
#define BUILDFLAG_INTERNAL_IS_APPLE() (1)
#define BUILDFLAG_INTERNAL_IS_POSIX() (1)
#define BUILDFLAG_INTERNAL_IS_WIN() (0)
#define BUILDFLAG_INTERNAL_IS_LINUX() (0)
#elif defined(_WIN32)
#define BUILDFLAG_INTERNAL_IS_MAC() (0)
#define BUILDFLAG_INTERNAL_IS_APPLE() (0)
#define BUILDFLAG_INTERNAL_IS_POSIX() (0)
#define BUILDFLAG_INTERNAL_IS_WIN() (1)
#define BUILDFLAG_INTERNAL_IS_LINUX() (0)
#else
#define BUILDFLAG_INTERNAL_IS_MAC() (0)
#define BUILDFLAG_INTERNAL_IS_APPLE() (0)
#define BUILDFLAG_INTERNAL_IS_POSIX() (1)
#define BUILDFLAG_INTERNAL_IS_WIN() (0)
#define BUILDFLAG_INTERNAL_IS_LINUX() (1)
#endif

#define BUILDFLAG(flag) (BUILDFLAG_INTERNAL_##flag())

#endif  // BUILD_BUILD_CONFIG_H_
