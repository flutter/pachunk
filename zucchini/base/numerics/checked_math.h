// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_NUMERICS_CHECKED_MATH_H_
#define BASE_NUMERICS_CHECKED_MATH_H_

#include <cstddef>
#include <cstdint>
#include <type_traits>
#include <limits>
#include "base/numerics/safe_conversions.h"

namespace base {

namespace internal {

template <typename T>
constexpr bool IsNegative(T val) {
  if constexpr (std::is_signed_v<T>) {
    return val < 0;
  } else {
    return false;
  }
}

template <typename T>
constexpr uint64_t AbsToU64(T val) {
  if constexpr (std::is_signed_v<T>) {
    if (val < 0) {
      return static_cast<uint64_t>(0) - static_cast<uint64_t>(val);
    }
  }
  return static_cast<uint64_t>(val);
}

template <typename R>
constexpr bool StoreAndCheckOverflow(bool neg,
                                     uint64_t mag,
                                     bool carry,
                                     R* res) {
  uint64_t raw = neg ? (static_cast<uint64_t>(0) - mag) : mag;
  *res = static_cast<R>(raw);
  if (carry) {
    return true;
  }
  if (neg && mag != 0) {
    if constexpr (!std::is_signed_v<R>) {
      return true;
    } else {
      constexpr uint64_t kMaxNegMag =
          static_cast<uint64_t>(0) -
          static_cast<uint64_t>(std::numeric_limits<R>::min());
      return mag > kMaxNegMag;
    }
  }
  constexpr uint64_t kMaxPosMag =
      static_cast<uint64_t>(std::numeric_limits<R>::max());
  return mag > kMaxPosMag;
}

template <typename T, typename U, typename R>
constexpr bool CheckedAddFallback(T a, U b, R* res) {
  static_assert(std::is_integral_v<T> && std::is_integral_v<U> &&
                std::is_integral_v<R>);
  bool neg_a = IsNegative(a);
  bool neg_b = IsNegative(b);
  uint64_t mag_a = AbsToU64(a);
  uint64_t mag_b = AbsToU64(b);
  bool neg_r = false;
  uint64_t mag_r = 0;
  bool carry = false;
  if (neg_a == neg_b) {
    mag_r = mag_a + mag_b;
    carry = (mag_r < mag_a);
    neg_r = (mag_r != 0) && neg_a;
  } else if (mag_a >= mag_b) {
    mag_r = mag_a - mag_b;
    neg_r = (mag_r != 0) && neg_a;
  } else {
    mag_r = mag_b - mag_a;
    neg_r = neg_b;
  }
  return StoreAndCheckOverflow(neg_r, mag_r, carry, res);
}

template <typename T, typename U, typename R>
constexpr bool CheckedSubFallback(T a, U b, R* res) {
  static_assert(std::is_integral_v<T> && std::is_integral_v<U> &&
                std::is_integral_v<R>);
  bool neg_a = IsNegative(a);
  bool neg_b = !IsNegative(b);
  uint64_t mag_a = AbsToU64(a);
  uint64_t mag_b = AbsToU64(b);
  if (mag_b == 0) {
    neg_b = false;
  }
  bool neg_r = false;
  uint64_t mag_r = 0;
  bool carry = false;
  if (neg_a == neg_b) {
    mag_r = mag_a + mag_b;
    carry = (mag_r < mag_a);
    neg_r = (mag_r != 0) && neg_a;
  } else if (mag_a >= mag_b) {
    mag_r = mag_a - mag_b;
    neg_r = (mag_r != 0) && neg_a;
  } else {
    mag_r = mag_b - mag_a;
    neg_r = neg_b;
  }
  return StoreAndCheckOverflow(neg_r, mag_r, carry, res);
}

template <typename T, typename U, typename R>
constexpr bool CheckedMulFallback(T a, U b, R* res) {
  static_assert(std::is_integral_v<T> && std::is_integral_v<U> &&
                std::is_integral_v<R>);
  uint64_t mag_a = AbsToU64(a);
  uint64_t mag_b = AbsToU64(b);
  if (mag_a == 0 || mag_b == 0) {
    *res = static_cast<R>(0);
    return false;
  }
  bool neg_r = (IsNegative(a) != IsNegative(b));
  uint64_t mag_r = mag_a * mag_b;
  bool carry = (mag_r / mag_a != mag_b);
  return StoreAndCheckOverflow(neg_r, mag_r, carry, res);
}

template <typename T, typename U, typename R>
constexpr bool CheckedAddImpl(T a, U b, R* res) {
  static_assert(std::is_integral_v<T> && std::is_integral_v<U> &&
                std::is_integral_v<R>);
#if defined(__has_builtin) && !defined(_MSC_VER)
#if __has_builtin(__builtin_add_overflow)
  return __builtin_add_overflow(a, b, res);
#else
  return CheckedAddFallback(a, b, res);
#endif
#else
  return CheckedAddFallback(a, b, res);
#endif
}

template <typename T, typename U, typename R>
constexpr bool CheckedSubImpl(T a, U b, R* res) {
  static_assert(std::is_integral_v<T> && std::is_integral_v<U> &&
                std::is_integral_v<R>);
#if defined(__has_builtin) && !defined(_MSC_VER)
#if __has_builtin(__builtin_sub_overflow)
  return __builtin_sub_overflow(a, b, res);
#else
  return CheckedSubFallback(a, b, res);
#endif
#else
  return CheckedSubFallback(a, b, res);
#endif
}

template <typename T, typename U, typename R>
constexpr bool CheckedMulImpl(T a, U b, R* res) {
  static_assert(std::is_integral_v<T> && std::is_integral_v<U> &&
                std::is_integral_v<R>);
#if defined(__has_builtin) && !defined(_MSC_VER)
#if __has_builtin(__builtin_mul_overflow)
  return __builtin_mul_overflow(a, b, res);
#else
  return CheckedMulFallback(a, b, res);
#endif
#else
  return CheckedMulFallback(a, b, res);
#endif
}

}  // namespace internal

template <typename T>
class CheckedNumeric {
 public:
  constexpr CheckedNumeric() : val_(0), valid_(true) {}

  template <typename U, typename = std::enable_if_t<std::is_integral_v<U>>>
  constexpr CheckedNumeric(U val)
      : val_(static_cast<T>(val)),
        valid_(IsValueInRangeForNumericType<T>(val)) {}

  constexpr CheckedNumeric(T val, bool valid) : val_(val), valid_(valid) {}

  template <typename U>
  constexpr CheckedNumeric(const CheckedNumeric<U>& other)
      : val_(static_cast<T>(other.ValueOrDefault(0))),
        valid_(other.IsValid() &&
               IsValueInRangeForNumericType<T>(other.ValueOrDefault(0))) {}

  template <typename U,
            typename = std::enable_if_t<
                std::is_integral_v<U> &&
                !std::is_same_v<std::remove_cv_t<U>, bool>>>
  CheckedNumeric& operator+=(U rhs) {
    T res;
    bool ovf = internal::CheckedAddImpl(val_, rhs, &res);
    val_ = res;
    valid_ = valid_ && !ovf;
    return *this;
  }

  template <typename U>
  CheckedNumeric& operator+=(const CheckedNumeric<U>& rhs) {
    T res;
    bool ovf = internal::CheckedAddImpl(val_, rhs.ValueOrDefault(0), &res);
    val_ = res;
    valid_ = valid_ && rhs.IsValid() && !ovf;
    return *this;
  }

  template <typename U,
            typename = std::enable_if_t<
                std::is_integral_v<U> &&
                !std::is_same_v<std::remove_cv_t<U>, bool>>>
  CheckedNumeric& operator-=(U rhs) {
    T res;
    bool ovf = internal::CheckedSubImpl(val_, rhs, &res);
    val_ = res;
    valid_ = valid_ && !ovf;
    return *this;
  }

  template <typename U>
  CheckedNumeric& operator-=(const CheckedNumeric<U>& rhs) {
    T res;
    bool ovf = internal::CheckedSubImpl(val_, rhs.ValueOrDefault(0), &res);
    val_ = res;
    valid_ = valid_ && rhs.IsValid() && !ovf;
    return *this;
  }

  template <typename U,
            typename = std::enable_if_t<
                std::is_integral_v<U> &&
                !std::is_same_v<std::remove_cv_t<U>, bool>>>
  CheckedNumeric& operator*=(U rhs) {
    T res;
    bool ovf = internal::CheckedMulImpl(val_, rhs, &res);
    val_ = res;
    valid_ = valid_ && !ovf;
    return *this;
  }

  template <typename U>
  CheckedNumeric& operator*=(const CheckedNumeric<U>& rhs) {
    T res;
    bool ovf = internal::CheckedMulImpl(val_, rhs.ValueOrDefault(0), &res);
    val_ = res;
    valid_ = valid_ && rhs.IsValid() && !ovf;
    return *this;
  }

  constexpr bool IsValid() const { return valid_; }

  template <typename Dst = T>
  constexpr Dst ValueOrDie() const {
    if (!valid_ || !IsValueInRangeForNumericType<Dst>(val_)) {
      std::abort();
    }
    return static_cast<Dst>(val_);
  }

  template <typename Dst = T>
  constexpr bool AssignIfValid(Dst* result) const {
    if (!valid_ || !IsValueInRangeForNumericType<Dst>(val_)) return false;
    *result = static_cast<Dst>(val_);
    return true;
  }

  constexpr T ValueOrDefault(T default_val) const {
    return valid_ ? val_ : default_val;
  }

 private:
  T val_;
  bool valid_ = true;
};

template <typename T>
CheckedNumeric<T> CheckAdd(T a, T b) {
  T res;
  bool ovf = internal::CheckedAddImpl(a, b, &res);
  return CheckedNumeric<T>(res, !ovf);
}

template <typename T>
CheckedNumeric<T> CheckSub(T a, T b) {
  T res;
  bool ovf = internal::CheckedSubImpl(a, b, &res);
  return CheckedNumeric<T>(res, !ovf);
}

template <typename T>
CheckedNumeric<T> CheckMul(T a, T b) {
  T res;
  bool ovf = internal::CheckedMulImpl(a, b, &res);
  return CheckedNumeric<T>(res, !ovf);
}

template <typename T,
          typename U,
          typename = std::enable_if_t<std::is_integral_v<U>>>
CheckedNumeric<T> operator+(CheckedNumeric<T> a, U b) {
  CheckedNumeric<T> res = a;
  res += b;
  return res;
}

template <typename T,
          typename U,
          typename = std::enable_if_t<std::is_integral_v<T>>>
CheckedNumeric<U> operator+(T a, CheckedNumeric<U> b) {
  return b + a;
}

template <typename T, typename U>
CheckedNumeric<std::common_type_t<T, U>> operator+(CheckedNumeric<T> a,
                                                   CheckedNumeric<U> b) {
  using R = std::common_type_t<T, U>;
  R res = 0;
  bool ovf =
      internal::CheckedAddImpl(a.ValueOrDefault(0), b.ValueOrDefault(0), &res);
  return CheckedNumeric<R>(res, a.IsValid() && b.IsValid() && !ovf);
}

template <typename T,
          typename U,
          typename = std::enable_if_t<std::is_integral_v<U>>>
CheckedNumeric<T> operator-(CheckedNumeric<T> a, U b) {
  CheckedNumeric<T> res = a;
  res -= b;
  return res;
}

template <typename T,
          typename U,
          typename = std::enable_if_t<std::is_integral_v<T>>>
CheckedNumeric<U> operator-(T a, CheckedNumeric<U> b) {
  U res = 0;
  bool ovf = internal::CheckedSubImpl(a, b.ValueOrDefault(0), &res);
  return CheckedNumeric<U>(res, b.IsValid() && !ovf);
}

template <typename T, typename U>
CheckedNumeric<std::common_type_t<T, U>> operator-(CheckedNumeric<T> a,
                                                   CheckedNumeric<U> b) {
  using R = std::common_type_t<T, U>;
  R res = 0;
  bool ovf =
      internal::CheckedSubImpl(a.ValueOrDefault(0), b.ValueOrDefault(0), &res);
  return CheckedNumeric<R>(res, a.IsValid() && b.IsValid() && !ovf);
}

template <typename T,
          typename U,
          typename = std::enable_if_t<std::is_integral_v<U>>>
CheckedNumeric<T> operator*(CheckedNumeric<T> a, U b) {
  CheckedNumeric<T> res = a;
  res *= b;
  return res;
}

template <typename T,
          typename U,
          typename = std::enable_if_t<std::is_integral_v<T>>>
CheckedNumeric<U> operator*(T a, CheckedNumeric<U> b) {
  return b * a;
}

template <typename T, typename U>
CheckedNumeric<std::common_type_t<T, U>> operator*(CheckedNumeric<T> a,
                                                   CheckedNumeric<U> b) {
  using R = std::common_type_t<T, U>;
  R res = 0;
  bool ovf =
      internal::CheckedMulImpl(a.ValueOrDefault(0), b.ValueOrDefault(0), &res);
  return CheckedNumeric<R>(res, a.IsValid() && b.IsValid() && !ovf);
}

}  // namespace base

#endif  // BASE_NUMERICS_CHECKED_MATH_H_
