// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ABSL_STRINGS_ASCII_H_
#define ABSL_STRINGS_ASCII_H_

#include <cctype>

namespace absl {
inline bool ascii_isdigit(unsigned char c) { return std::isdigit(c); }
inline bool ascii_isprint(unsigned char c) { return std::isprint(c); }
inline bool ascii_isspace(unsigned char c) { return std::isspace(c); }
}  // namespace absl

#endif  // ABSL_STRINGS_ASCII_H_
