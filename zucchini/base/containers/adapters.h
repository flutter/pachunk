// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_CONTAINERS_ADAPTERS_H_
#define BASE_CONTAINERS_ADAPTERS_H_

#include <iterator>

namespace base {

template <typename T>
class ReversedAdapter {
 public:
  ReversedAdapter(T& t) : t_(t) {}
  auto begin() const { return std::rbegin(t_); }
  auto end() const { return std::rend(t_); }
 private:
  T& t_;
};

template <typename T>
ReversedAdapter<T> Reversed(T& t) {
  return ReversedAdapter<T>(t);
}

template <typename T>
ReversedAdapter<const T> Reversed(const T& t) {
  return ReversedAdapter<const T>(t);
}

}  // namespace base

#endif  // BASE_CONTAINERS_ADAPTERS_H_
