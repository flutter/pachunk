// Copyright 2017 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_BUFFER_VIEW_H_
#define COMPONENTS_ZUCCHINI_BUFFER_VIEW_H_

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include <algorithm>
#include <array>
#include <bit>
#include <span>
#include <type_traits>

#include "base/check.h"
#include "base/check_op.h"
#include "base/compiler_specific.h"
#include "base/containers/span.h"
#include "base/numerics/safe_conversions.h"
#include "components/zucchini/algorithm.h"

namespace zucchini {

// Describes a region within a buffer, with starting offset and size.
struct BufferRegion {
  size_t lo() const { return offset; }
  size_t hi() const { return offset + size; }

  bool FitsIn(size_t container_size) const {
    return offset <= container_size && container_size - offset >= size;
  }

  size_t InclusiveClamp(size_t v) const {
    return zucchini::InclusiveClamp(v, lo(), hi());
  }

  size_t offset;
  size_t size;

  bool operator==(const BufferRegion& other) const {
    return offset == other.offset && size == other.size;
  }
};

namespace internal {

template <class ElementType>
class BufferViewBase {
 public:
  using element_type = ElementType;
  using value_type = std::remove_cv_t<ElementType>;
  using pointer = ElementType*;
  using const_pointer = const ElementType*;
  using reference = ElementType&;
  using const_reference = const ElementType&;
  using size_type = std::size_t;
  using difference_type = std::ptrdiff_t;
  using iterator = ElementType*;
  using const_iterator = const ElementType*;

  static BufferViewBase FromRange(pointer first, pointer last) {
    DCHECK_GE(last, first);
    BufferViewBase ret;
    ret.first_ = first;
    ret.last_ = last;
    return ret;
  }

  constexpr BufferViewBase() noexcept : first_(nullptr), last_(nullptr) {}

  constexpr BufferViewBase(pointer first, size_type count)
      : first_(first), last_(first + count) {
    DCHECK_GE(last_, first_);
  }

  constexpr explicit BufferViewBase(std::span<ElementType> span) noexcept
      : first_(span.data()), last_(span.data() + span.size()) {}

  template <class U, typename = std::enable_if_t<std::is_convertible_v<U*, ElementType*>>>
  constexpr BufferViewBase(const BufferViewBase<U>& other)
      : first_(other.begin()), last_(other.end()) {}

  BufferViewBase(const BufferViewBase&) = default;
  BufferViewBase& operator=(const BufferViewBase&) = default;

  iterator begin() const { return first_; }
  iterator end() const { return last_; }
  const_iterator cbegin() const { return first_; }
  const_iterator cend() const { return last_; }

  constexpr size_type size() const noexcept { return last_ - first_; }
  constexpr size_type size_bytes() const noexcept { return size() * sizeof(ElementType); }
  [[nodiscard]] constexpr bool empty() const noexcept { return first_ == last_; }

  bool covers(const BufferRegion& region) const {
    return region.FitsIn(size());
  }

  bool covers_array(size_type offset, size_type num, size_type elt_size) const {
    DCHECK_GT(elt_size, 0U);
    return offset <= size() && (size() - offset) / elt_size >= num;
  }

  constexpr reference operator[](size_type index) const {
    DCHECK_LT(index, size());
    return first_[index];
  }

  BufferViewBase operator[](BufferRegion region) const {
    DCHECK_LE(region.offset, size());
    DCHECK_LE(region.size, size() - region.offset);
    return BufferViewBase(first_ + region.offset, region.size);
  }

  template <class T>
  T read(size_type pos) const {
    static_assert(std::is_trivially_copyable_v<T>,
                  "Read type must be trivially copyable.");
    DCHECK_LE(pos + sizeof(T), size());
    std::array<uint8_t, sizeof(T)> bytes;
    std::memcpy(bytes.data(), first_ + pos, sizeof(T));
    return std::bit_cast<T>(bytes);
  }

  template <class T>
  void write(size_type pos, const T& value) {
    DCHECK_LE(pos + sizeof(T), size());
    std::memcpy(first_ + pos, &value, sizeof(T));
  }

  template <class T>
  bool can_access(size_type pos) const {
    return pos < size() && size() - pos >= sizeof(T);
  }

  BufferRegion local_region() const { return BufferRegion{0, size()}; }

  base::span<const element_type> as_span() const {
    return base::span<const element_type>(first_, size());
  }

  constexpr std::span<ElementType> to_std_span() const noexcept {
    return std::span<ElementType>(first_, size());
  }

  constexpr operator std::span<ElementType>() const noexcept {
    return to_std_span();
  }

  bool equals(const BufferViewBase& other) const {
    return size() == other.size() && std::equal(begin(), end(), other.begin());
  }

  void shrink(size_type new_size) {
    DCHECK_LE(new_size, size());
    last_ = first_ + new_size;
  }

  void remove_prefix(size_type n) {
    DCHECK_LE(n, size());
    first_ += n;
  }

  void seek(pointer it) {
    DCHECK_GE(it, first_);
    DCHECK_LE(it, last_);
    first_ = it;
  }

  bool AlignOn(const BufferViewBase& origin, size_type alignment) {
    static_assert(sizeof(element_type) == 1u);
    DCHECK_GT(alignment, 0u);
    DCHECK_LE(origin.begin(), begin());
    DCHECK_LE(end(), origin.end());

    const size_type offset = static_cast<size_type>(first_ - origin.first_);
    const size_type aligned_size = AlignCeil(offset, alignment);
    if (aligned_size - offset > size_bytes()) {
      return false;
    }
    first_ += (aligned_size - offset);
    return true;
  }

 private:
  template <typename T>
  friend class BufferViewBase;

  pointer first_ = nullptr;
  pointer last_ = nullptr;
};

}  // namespace internal

using ConstBufferView = internal::BufferViewBase<const uint8_t>;
using MutableBufferView = internal::BufferViewBase<uint8_t>;

}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_BUFFER_VIEW_H_
