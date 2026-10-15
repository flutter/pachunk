// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_STRINGS_STRING_UTIL_H_
#define BASE_STRINGS_STRING_UTIL_H_

#include <cctype>
#include <string>
#include <string_view>
#include <vector>
#include <sstream>
#include <iomanip>
#include "base/containers/span.h"

namespace base {

inline bool IsAsciiDigit(char c) {
  return c >= '0' && c <= '9';
}

inline bool IsAsciiAlpha(char c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
}

inline bool StartsWith(std::string_view str, std::string_view prefix) {
  return str.rfind(prefix, 0) == 0;
}

inline bool EndsWith(std::string_view str, std::string_view suffix) {
  if (suffix.size() > str.size()) return false;
  return str.compare(str.size() - suffix.size(), suffix.size(), suffix) == 0;
}

inline std::string HexEncode(const void* bytes, size_t size) {
  const auto* b = static_cast<const uint8_t*>(bytes);
  std::ostringstream oss;
  for (size_t i = 0; i < size; ++i) {
    oss << std::hex << std::setw(2) << std::setfill('0') << static_cast<int>(b[i]);
  }
  return oss.str();
}

inline std::string NumberToString(int64_t val) {
  return std::to_string(val);
}

inline std::string NumberToString(uint64_t val) {
  return std::to_string(val);
}

inline std::string JoinString(const std::vector<std::string>& parts, std::string_view separator) {
  std::string result;
  for (size_t i = 0; i < parts.size(); ++i) {
    if (i > 0) result += separator;
    result += parts[i];
  }
  return result;
}

}  // namespace base

#endif  // BASE_STRINGS_STRING_UTIL_H_
