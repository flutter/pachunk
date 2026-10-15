// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_LOGGING_H_
#define BASE_LOGGING_H_

#include <iostream>
#include <sstream>
#include "base/check.h"

namespace logging {
enum LogSeverity {
  LOG_VERBOSE = -1,
  LOG_INFO = 0,
  LOG_WARNING = 1,
  LOG_ERROR = 2,
  LOG_FATAL = 3,
  LOG_0 = 0,
};

constexpr LogSeverity LOGGING_FATAL = LOG_FATAL;
constexpr LogSeverity LOGGING_ERROR = LOG_ERROR;
constexpr LogSeverity LOGGING_WARNING = LOG_WARNING;
constexpr LogSeverity LOGGING_INFO = LOG_INFO;

class LogMessage {
 public:
  LogMessage(const char* file, int line, LogSeverity severity)
      : severity_(severity) {}
  ~LogMessage() {
    if (severity_ >= LOG_FATAL) {
      std::cerr << stream_.str() << "\n";
      std::abort();
    }
  }
  std::ostream& stream() { return stream_; }
 private:
  LogSeverity severity_;
  std::ostringstream stream_;
};

class NullLogStream {
 public:
  template <typename T>
  NullLogStream& operator<<(const T&) { return *this; }
};

inline void SetMinLogLevel(int) {}
}  // namespace logging

#define LOG(severity) ::logging::LogMessage(__FILE__, __LINE__, ::logging::LOG_##severity).stream()
#define LOG_IF(severity, condition) \
  (!(condition)) ? (void)0 : ::zucchini_base::CheckVoidify() & LOG(severity)
#define DLOG(severity) ::logging::NullLogStream()
#define VLOG(verbose_level) ::logging::NullLogStream()
#define PLOG(severity) LOG(severity)

#endif  // BASE_LOGGING_H_
