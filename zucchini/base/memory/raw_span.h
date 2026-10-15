// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_MEMORY_RAW_SPAN_H_
#define BASE_MEMORY_RAW_SPAN_H_

#include "base/containers/span.h"

enum DanglingUntriaged_t { DanglingUntriaged };

namespace base {
template <typename T, typename Tag = void, size_t Extent = std::dynamic_extent>
using raw_span = base::span<T, Extent>;
}  // namespace base

#endif  // BASE_MEMORY_RAW_SPAN_H_
