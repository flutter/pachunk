// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_CONTAINERS_HEAP_ARRAY_H_
#define BASE_CONTAINERS_HEAP_ARRAY_H_

#include <cstddef>
#include <cstdint>
#include <memory>
#include <span>
#include <vector>

namespace base {

template <typename T>
class HeapArray {
 public:
  HeapArray() = default;

  static HeapArray<T> Uninit(size_t size) {
    HeapArray<T> arr;
    arr.data_.resize(size);
    return arr;
  }
  static HeapArray<T> WithSize(size_t size) {
    HeapArray<T> arr;
    arr.data_.resize(size);
    return arr;
  }
  static HeapArray<T> CopiedFrom(base::span<const T> s) {
    HeapArray<T> arr;
    arr.data_.assign(s.begin(), s.end());
    return arr;
  }

  T* data() { return data_.data(); }
  const T* data() const { return data_.data(); }
  size_t size() const { return data_.size(); }
  bool empty() const { return data_.empty(); }

  T& operator[](size_t i) { return data_[i]; }
  const T& operator[](size_t i) const { return data_[i]; }

  auto begin() { return data_.begin(); }
  auto end() { return data_.end(); }
  auto begin() const { return data_.begin(); }
  auto end() const { return data_.end(); }

  base::span<T> as_span() { return base::span<T>(data_.data(), data_.size()); }
  base::span<const T> as_span() const { return base::span<const T>(data_.data(), data_.size()); }

 private:
  std::vector<T> data_;
};

}  // namespace base

#endif  // BASE_CONTAINERS_HEAP_ARRAY_H_
