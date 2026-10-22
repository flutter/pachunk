// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_WASM_ZUCCHINI_H_
#define COMPONENTS_ZUCCHINI_WASM_ZUCCHINI_H_

#include <stdint.h>

#include <vector>

#include "components/zucchini/buffer_view.h"
#include "components/zucchini/zucchini.h"

namespace zucchini {

// Returns true if |image| begins with the 8-byte W3C WebAssembly binary header
// ("\0asm\x01\0\0\0").
bool IsWasmBinary(ConstBufferView image);

// Returns true if |serialized_refs| begins with the Content-Addressed Wasm /
// WasmGC Zucchini magic header ("CAWZ\x01").
bool IsWasmRefs(ConstBufferView serialized_refs);

// Splits a W3C WebAssembly module (both WasmGC `dart2wasm` and non-GC linear
// memory C++/Emscripten/Rust modules) into an index-invariant normalized
// |skeleton| and compact content-addressed |serialized_refs|.
status::Code SplitWasmBinary(ConstBufferView image,
                             std::vector<uint8_t>* skeleton,
                             std::vector<uint8_t>* serialized_refs);

// Reconstructs the exact original WebAssembly binary byte-for-byte from
// |skeleton| and |serialized_refs|.
status::Code MergeWasmBinary(ConstBufferView skeleton,
                             ConstBufferView serialized_refs,
                             std::vector<uint8_t>* output);

}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_WASM_ZUCCHINI_H_
