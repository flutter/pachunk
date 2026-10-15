// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_NUMERICS_CHECKED_MATH_H_
#define BASE_NUMERICS_CHECKED_MATH_H_

#include <cstddef>
#include <cstdint>
#include <type_traits>
#include "base/numerics/safe_conversions.h"

namespace base {

template <typename T>
class CheckedNumeric {
 public:
  constexpr CheckedNumeric() : val_(0), valid_(true) {}
  constexpr CheckedNumeric(T val) : val_(val), valid_(true) {}
  constexpr CheckedNumeric(T val, bool valid) : val_(val), valid_(valid) {}

  template <typename U>
  constexpr CheckedNumeric(const CheckedNumeric<U>& other)
      : val_(static_cast<T>(other.ValueOrDefault(0))), valid_(other.IsValid()) {}

  template <typename U>
  CheckedNumeric& operator+=(U rhs) {
    T res;
    bool ovf = __builtin_add_overflow(val_, rhs, &res);
    val_ = res;
    valid_ = valid_ && !ovf;
    return *this;
  }

  template <typename U>
  CheckedNumeric& operator-=(U rhs) {
    T res;
    bool ovf = __builtin_sub_overflow(val_, rhs, &res);
    val_ = res;
    valid_ = valid_ && !ovf;
    return *this;
  }

  template <typename U>
  CheckedNumeric& operator*=(U rhs) {
    T res;
    bool ovf = __builtin_mul_overflow(val_, rhs, &res);
    val_ = res;
    valid_ = valid_ && !ovf;
    return *this;
  }

  constexpr bool IsValid() const { return valid_; }

  template <typename Dst = T>
  constexpr Dst ValueOrDie() const { return static_cast<Dst>(val_); }

  template <typename Dst = T>
  constexpr bool AssignIfValid(Dst* result) const {
    if (!valid_) return false;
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
  bool ovf = __builtin_add_overflow(a, b, &res);
  return CheckedNumeric<T>(res, !ovf);
}

template <typename T>
CheckedNumeric<T> CheckSub(T a, T b) {
  T res;
  bool ovf = __builtin_sub_overflow(a, b, &res);
  return CheckedNumeric<T>(res, !ovf);
}

template <typename T>
CheckedNumeric<T> CheckMul(T a, T b) {
  T res;
  bool ovf = __builtin_mul_overflow(a, b, &res);
  return CheckedNumeric<T>(res, !ovf);
}

template <typename T, typename U>
CheckedNumeric<T> operator+(CheckedNumeric<T> a, U b) {
  CheckedNumeric<T> res = a;
  res += b;
  return res;
}

template <typename T, typename U>
CheckedNumeric<U> operator+(T a, CheckedNumeric<U> b) {
  return b + a;
}

template <typename T, typename U>
CheckedNumeric<T> operator-(CheckedNumeric<T> a, U b) {
  CheckedNumeric<T> res = a;
  res -= b;
  return res;
}

template <typename T, typename U>
CheckedNumeric<U> operator-(T a, CheckedNumeric<U> b) {
  CheckedNumeric<U> res(a);
  res -= b.ValueOrDefault(0);
  return res;
}

template <typename T, typename U>
CheckedNumeric<T> operator*(CheckedNumeric<T> a, U b) {
  CheckedNumeric<T> res = a;
  res *= b;
  return res;
}

template <typename T, typename U>
CheckedNumeric<U> operator*(T a, CheckedNumeric<U> b) {
  return b * a;
}

}  // namespace base

#endif  // BASE_NUMERICS_CHECKED_MATH_H_
