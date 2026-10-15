// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef BASE_MEMORY_RAW_PTR_H_
#define BASE_MEMORY_RAW_PTR_H_

struct DanglingUntriaged {};
struct CtnExperimental {};
struct AllowPtrArithmetic {};

namespace base {
template <typename T, typename Tag = void>
using raw_ptr = T*;
}  // namespace base

using base::raw_ptr;

#endif  // BASE_MEMORY_RAW_PTR_H_
