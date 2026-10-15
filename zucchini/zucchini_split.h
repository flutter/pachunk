// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_ZUCCHINI_SPLIT_H_
#define COMPONENTS_ZUCCHINI_ZUCCHINI_SPLIT_H_

#include <stddef.h>
#include <stdint.h>

#include <vector>

#include "components/zucchini/buffer_view.h"
#include "components/zucchini/image_utils.h"
#include "components/zucchini/zucchini.h"

namespace zucchini {

struct ReferenceEntry {
  offset_t offset = 0;
  offset_t width = 0;
  std::vector<uint8_t> raw_bytes;
};

inline bool operator==(const ReferenceEntry& a, const ReferenceEntry& b) {
  return a.offset == b.offset && a.width == b.width && a.raw_bytes == b.raw_bytes;
}

// Splits |image| into a normalized skeleton binary |skeleton| (with pointer locations zeroed)
// and serialized reference metadata |serialized_refs|.
// Returns status::kStatusSuccess on success, or an error status code.
status::Code SplitBinary(ConstBufferView image,
                         std::vector<uint8_t>* skeleton,
                         std::vector<uint8_t>* serialized_refs);

// Splits |image| in place into a normalized skeleton binary (mutating |image|
// by zeroing/masking pointer locations) and serialized reference metadata
// |serialized_refs|.
status::Code SplitBinaryInPlace(MutableBufferView image,
                                std::vector<uint8_t>* serialized_refs);

// Merges |skeleton| and serialized reference metadata |serialized_refs| into |output|.
// Returns status::kStatusSuccess on success, or an error status code.
status::Code MergeBinary(ConstBufferView skeleton,
                         ConstBufferView serialized_refs,
                         std::vector<uint8_t>* output);

// Merges |skeleton| in place with serialized reference metadata |serialized_refs|.
status::Code MergeBinaryInPlace(MutableBufferView skeleton,
                                ConstBufferView serialized_refs);

// Serializes reference entries and pool type flag into wire format bytes.
std::vector<uint8_t> SerializeRefs(uint8_t pool_type,
                                   const std::vector<ReferenceEntry>& refs);

// Deserializes wire format bytes into pool type flag and reference entries.
bool DeserializeRefs(ConstBufferView buffer,
                     uint8_t* out_pool_type,
                     std::vector<ReferenceEntry>* out_refs);

}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_ZUCCHINI_SPLIT_H_
