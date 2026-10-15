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

namespace internal {

template <typename T>
struct StdIntTypeImpl {
  using type = std::conditional_t<std::is_signed_v<T>,
                                  std::make_signed_t<T>,
                                  std::make_unsigned_t<T>>;
};

template <>
struct StdIntTypeImpl<bool> {
  using type = unsigned int;
};

template <typename T>
using StdIntType = typename StdIntTypeImpl<std::remove_cv_t<T>>::type;

}  // namespace internal

template <typename Dst, typename Src>
constexpr bool IsValueInRangeForNumericType(Src value) {
  static_assert(std::is_integral_v<Dst> && std::is_integral_v<Src>);
  using StdSrc = internal::StdIntType<Src>;
  using StdDst = internal::StdIntType<Dst>;
  const auto v = static_cast<StdSrc>(value);
  if constexpr (std::is_same_v<std::remove_cv_t<Dst>, bool>) {
    return v == 0 || v == 1;
  } else {
    return std::in_range<StdDst>(v);
  }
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
  static_assert(std::is_integral_v<Dst> && std::is_integral_v<Src>);
  using StdSrc = internal::StdIntType<Src>;
  const auto v = static_cast<StdSrc>(value);
  if constexpr (std::is_same_v<std::remove_cv_t<Dst>, bool>) {
    return std::cmp_greater(v, StdSrc{0});
  } else {
    using StdDst = internal::StdIntType<Dst>;
    if (std::cmp_less(
            v, static_cast<StdDst>(std::numeric_limits<Dst>::min()))) {
      return std::numeric_limits<Dst>::min();
    }
    if (std::cmp_greater(
            v, static_cast<StdDst>(std::numeric_limits<Dst>::max()))) {
      return std::numeric_limits<Dst>::max();
    }
    return static_cast<Dst>(v);
  }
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
