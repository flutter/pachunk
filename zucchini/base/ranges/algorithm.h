// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_RANGES_ALGORITHM_H_
#define BASE_RANGES_ALGORITHM_H_

#include <algorithm>

namespace base {
namespace ranges {

template <typename R1, typename R2>
bool equal(const R1& r1, const R2& r2) {
  return std::equal(std::begin(r1), std::end(r1), std::begin(r2), std::end(r2));
}

template <typename R1, typename R2, typename Pred>
bool equal(const R1& r1, const R2& r2, Pred pred) {
  return std::equal(std::begin(r1), std::end(r1), std::begin(r2), std::end(r2), pred);
}

template <typename R, typename Pred>
bool all_of(const R& r, Pred pred) {
  return std::all_of(std::begin(r), std::end(r), pred);
}

template <typename R, typename Pred>
bool any_of(const R& r, Pred pred) {
  return std::any_of(std::begin(r), std::end(r), pred);
}

template <typename R, typename Comp = std::less<>>
void sort(R& r, Comp comp = Comp{}) {
  std::sort(std::begin(r), std::end(r), comp);
}

template <typename R1, typename R2, typename Comp = std::less<>>
bool lexicographical_compare(const R1& r1, const R2& r2, Comp comp = Comp{}) {
  return std::lexicographical_compare(
      std::begin(r1), std::end(r1), std::begin(r2), std::end(r2), comp);
}

}  // namespace ranges
}  // namespace base

#endif  // BASE_RANGES_ALGORITHM_H_
