// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_CHECK_H_
#define BASE_CHECK_H_

#include <cassert>
#include <cstdlib>
#include <iostream>
#include <sstream>

namespace zucchini_base {
class CheckVoidify {
 public:
  void operator&(std::ostream&) {}
};

class CheckMessage {
 public:
  CheckMessage(const char* file, int line, const char* condition) {
    stream_ << file << ":" << line << ": Check failed: " << condition << ": ";
  }
  ~CheckMessage() {
    std::cerr << stream_.str() << std::endl;
    std::abort();
  }
  std::ostream& stream() { return stream_; }
 private:
  std::ostringstream stream_;
};
}  // namespace zucchini_base

#define CHECK(condition) \
  ((condition) ? (void)0 : ::zucchini_base::CheckVoidify() & ::zucchini_base::CheckMessage(__FILE__, __LINE__, #condition).stream())

#define CHECK_EQ(a, b) CHECK((a) == (b))
#define CHECK_NE(a, b) CHECK((a) != (b))
#define CHECK_LE(a, b) CHECK((a) <= (b))
#define CHECK_LT(a, b) CHECK((a) < (b))
#define CHECK_GE(a, b) CHECK((a) >= (b))
#define CHECK_GT(a, b) CHECK((a) > (b))

#ifdef NDEBUG
#define DCHECK(condition) ((true) ? (void)0 : ::zucchini_base::CheckVoidify() & ::zucchini_base::CheckMessage(__FILE__, __LINE__, #condition).stream())
#define DCHECK_EQ(a, b) DCHECK(true)
#define DCHECK_NE(a, b) DCHECK(true)
#define DCHECK_LE(a, b) DCHECK(true)
#define DCHECK_LT(a, b) DCHECK(true)
#define DCHECK_GE(a, b) DCHECK(true)
#define DCHECK_GT(a, b) DCHECK(true)
#else
#define DCHECK(condition) CHECK(condition)
#define DCHECK_EQ(a, b) CHECK_EQ(a, b)
#define DCHECK_NE(a, b) CHECK_NE(a, b)
#define DCHECK_LE(a, b) CHECK_LE(a, b)
#define DCHECK_LT(a, b) CHECK_LT(a, b)
#define DCHECK_GE(a, b) CHECK_GE(a, b)
#define DCHECK_GT(a, b) CHECK_GT(a, b)
#endif

#define NOTREACHED() CHECK(false)

#endif  // BASE_CHECK_H_
