// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_NUMERICS_SAFE_CONVERSIONS_H_
#define BASE_NUMERICS_SAFE_CONVERSIONS_H_

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <limits>
#include <type_traits>
#include <utility>

namespace base {

template <typename Dst, typename Src>
constexpr bool IsValueInRangeForNumericType(Src value) {
  return std::in_range<Dst>(value);
}

template <typename Dst, typename Src>
constexpr Dst checked_cast(Src value) {
  if (!IsValueInRangeForNumericType<Dst>(value)) {
    std::abort();
  }
  return static_cast<Dst>(value);
}

template <typename Dst, typename Src>
constexpr Dst strict_cast(Src value) {
  return static_cast<Dst>(value);
}

template <typename Dst, typename Src>
constexpr Dst saturated_cast(Src value) {
  if (std::cmp_less(value, std::numeric_limits<Dst>::min())) {
    return std::numeric_limits<Dst>::min();
  }
  if (std::cmp_greater(value, std::numeric_limits<Dst>::max())) {
    return std::numeric_limits<Dst>::max();
  }
  return static_cast<Dst>(value);
}

template <typename T>
constexpr auto as_signed(T value) {
  return static_cast<std::make_signed_t<T>>(value);
}

template <typename T>
constexpr auto as_unsigned(T value) {
  return static_cast<std::make_unsigned_t<T>>(value);
}

template <typename T>
using StrictNumeric = T;

}  // namespace base

#endif  // BASE_NUMERICS_SAFE_CONVERSIONS_H_
