// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_STRINGS_STRINGPRINTF_H_
#define BASE_STRINGS_STRINGPRINTF_H_

#include <cstdarg>
#include <cstdio>
#include <memory>
#include <string>

namespace base {

inline std::string StringPrintf(const char* format, ...) {
  va_list args;
  va_start(args, format);
  va_list args_copy;
  va_copy(args_copy, args);
  int len = vsnprintf(nullptr, 0, format, args_copy);
  va_end(args_copy);
  if (len < 0) {
    va_end(args);
    return "";
  }
  std::string result(len, '\0');
  vsnprintf(&result[0], len + 1, format, args);
  va_end(args);
  return result;
}

inline void StringAppendF(std::string* dst, const char* format, ...) {
  va_list args;
  va_start(args, format);
  va_list args_copy;
  va_copy(args_copy, args);
  int len = vsnprintf(nullptr, 0, format, args_copy);
  va_end(args_copy);
  if (len > 0) {
    size_t old_size = dst->size();
    dst->resize(old_size + len);
    vsnprintf(&(*dst)[old_size], len + 1, format, args);
  }
  va_end(args);
}

}  // namespace base

#endif  // BASE_STRINGS_STRINGPRINTF_H_
