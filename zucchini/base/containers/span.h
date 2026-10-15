// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_CONTAINERS_SPAN_H_
#define BASE_CONTAINERS_SPAN_H_

#include <span>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string_view>
#include <type_traits>

namespace base {

template <typename T, size_t Extent = std::dynamic_extent>
class span : public std::span<T, Extent> {
 public:
  using Base = std::span<T, Extent>;
  using Base::Base;
  using const_pointer = const T*;
  using const_reference = const T&;

  constexpr span() noexcept : Base() {}
  constexpr span(T* ptr, size_t count) : Base(ptr, count) {}
  constexpr span(T* first, T* last) : Base(first, last) {}
  template <size_t N>
  constexpr span(T (&arr)[N]) noexcept : Base(arr) {}
  template <typename Container, typename = std::enable_if_t<!std::is_base_of_v<span, Container>>>
  constexpr span(Container& c) : Base(c) {}
  template <typename Container, typename = std::enable_if_t<!std::is_base_of_v<span, Container>>>
  constexpr span(const Container& c) : Base(c) {}
  constexpr span(const Base& other) noexcept : Base(other) {}

  constexpr span<T> subspan(size_t offset, size_t count = std::dynamic_extent) const {
    return span<T>(Base::subspan(offset, count));
  }
  constexpr span<T> first(size_t count) const {
    return span<T>(Base::first(count));
  }
  constexpr span<T> last(size_t count) const {
    return span<T>(Base::last(count));
  }

  void copy_from_nonoverlapping(span<const T> src) {
    std::memcpy(this->data(), src.data(), src.size_bytes());
  }

  void copy_prefix_from(span<const T> src) {
    std::memcpy(this->data(), src.data(), src.size_bytes());
  }
};

template <typename T, size_t N>
span(T (&)[N]) -> span<T, N>;

template <typename Container>
span(Container&) -> span<typename Container::value_type>;

template <typename Container>
span(const Container&) -> span<const typename Container::value_type>;

template <size_t N>
constexpr span<const char, N - 1> span_from_cstring(const char (&str)[N]) {
  return span<const char, N - 1>(str, N - 1);
}

template <typename Container>
constexpr std::string_view as_string_view(const Container& c) {
  return std::string_view(reinterpret_cast<const char*>(c.data()), c.size());
}

template <typename T, size_t N>
auto as_bytes(span<T, N> s) {
  return span<const uint8_t>(reinterpret_cast<const uint8_t*>(s.data()), s.size_bytes());
}

template <typename T, size_t N>
auto as_writable_bytes(span<T, N> s) {
  return span<uint8_t>(reinterpret_cast<uint8_t*>(s.data()), s.size_bytes());
}

template <typename T>
span<const uint8_t, sizeof(T)> byte_span_from_ref(const T& val) {
  return span<const uint8_t, sizeof(T)>(reinterpret_cast<const uint8_t*>(&val), sizeof(T));
}

template <typename T>
span<uint8_t, sizeof(T)> byte_span_from_ref(T& val) {
  return span<uint8_t, sizeof(T)>(reinterpret_cast<uint8_t*>(&val), sizeof(T));
}

template <typename T>
constexpr auto to_address(T&& p) noexcept {
  return std::to_address(std::forward<T>(p));
}

}  // namespace base

#endif  // BASE_CONTAINERS_SPAN_H_
