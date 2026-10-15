// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_MEMORY_RAW_REF_H_
#define BASE_MEMORY_RAW_REF_H_

namespace base {

template <typename T>
class raw_ref {
 public:
  constexpr raw_ref(T& ref) noexcept : ptr_(&ref) {}
  constexpr raw_ref(const raw_ref& other) noexcept = default;
  constexpr raw_ref& operator=(const raw_ref& other) noexcept = default;

  constexpr T& operator*() const noexcept { return *ptr_; }
  constexpr T* operator->() const noexcept { return ptr_; }
  constexpr T* get() const noexcept { return ptr_; }

 private:
  T* ptr_;
};

}  // namespace base

using base::raw_ref;

#endif  // BASE_MEMORY_RAW_REF_H_
