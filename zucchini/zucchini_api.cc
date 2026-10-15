// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "zucchini_api.h"

#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <optional>

#include "components/zucchini/buffer_sink.h"
#include "components/zucchini/buffer_view.h"
#include "components/zucchini/patch_reader.h"
#include "components/zucchini/patch_writer.h"
#include "components/zucchini/zucchini.h"
#include "components/zucchini/zucchini_apply.h"
#include "components/zucchini/zucchini_gen.h"

#include "components/zucchini/zucchini_split.h"

extern "C" {

int zucchini_gen(const uint8_t* old_data,
                 size_t old_size,
                 const uint8_t* new_data,
                 size_t new_size,
                 uint8_t** patch_out,
                 size_t* patch_size) {
  if (!patch_out || !patch_size) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }
  *patch_out = nullptr;
  *patch_size = 0;
  if (old_size > std::numeric_limits<uint32_t>::max() ||
      new_size > std::numeric_limits<uint32_t>::max() ||
      (!old_data && old_size > 0) || (!new_data && new_size > 0)) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }

  zucchini::ConstBufferView old_image(old_data, old_size);
  zucchini::ConstBufferView new_image(new_data, new_size);

  zucchini::EnsemblePatchWriter patch_writer(old_image, new_image);
  zucchini::status::Code status =
      zucchini::GenerateBuffer(old_image, new_image, &patch_writer);
  if (status != zucchini::status::kStatusSuccess) {
    return static_cast<int>(status);
  }

  size_t serialized_size = patch_writer.SerializedSize();
  uint8_t* out_buf = static_cast<uint8_t*>(malloc(serialized_size));
  if (!out_buf && serialized_size > 0) {
    return static_cast<int>(zucchini::status::kStatusFatal);
  }

  zucchini::BufferSink sink(out_buf, serialized_size);
  if (!patch_writer.SerializeInto(&sink)) {
    free(out_buf);
    return static_cast<int>(zucchini::status::kStatusPatchWriteError);
  }

  *patch_out = out_buf;
  *patch_size = serialized_size;
  return static_cast<int>(zucchini::status::kStatusSuccess);
}

int zucchini_apply(const uint8_t* old_data,
                   size_t old_size,
                   const uint8_t* patch_data,
                   size_t patch_size,
                   uint8_t** new_out,
                   size_t* new_size) {
  if (!new_out || !new_size) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }
  *new_out = nullptr;
  *new_size = 0;
  if (old_size > std::numeric_limits<uint32_t>::max() ||
      patch_size > std::numeric_limits<uint32_t>::max() ||
      (!old_data && old_size > 0) || (!patch_data && patch_size > 0)) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }

  zucchini::ConstBufferView old_image(old_data, old_size);
  zucchini::ConstBufferView patch(patch_data, patch_size);

  std::optional<zucchini::EnsemblePatchReader> patch_reader =
      zucchini::EnsemblePatchReader::Create(patch);
  if (!patch_reader.has_value()) {
    return static_cast<int>(zucchini::status::kStatusPatchReadError);
  }

  size_t new_size_val = patch_reader->header().new_size;
  uint8_t* out_buf = static_cast<uint8_t*>(malloc(new_size_val));
  if (!out_buf && new_size_val > 0) {
    return static_cast<int>(zucchini::status::kStatusFatal);
  }

  zucchini::MutableBufferView new_image(out_buf, new_size_val);
  zucchini::status::Code status =
      zucchini::ApplyBuffer(old_image, *patch_reader, new_image);
  if (status != zucchini::status::kStatusSuccess) {
    free(out_buf);
    return static_cast<int>(status);
  }

  *new_out = out_buf;
  *new_size = new_size_val;
  return static_cast<int>(zucchini::status::kStatusSuccess);
}

int zucchini_split(const uint8_t* input_data,
                   size_t input_size,
                   uint8_t** skeleton_out,
                   size_t* skeleton_size,
                   uint8_t** refs_out,
                   size_t* refs_size) {
  if (!skeleton_out || !skeleton_size || !refs_out || !refs_size) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }
  *skeleton_out = nullptr;
  *skeleton_size = 0;
  *refs_out = nullptr;
  *refs_size = 0;
  if (input_size > std::numeric_limits<uint32_t>::max() ||
      (!input_data && input_size > 0)) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }

  zucchini::ConstBufferView image(input_data, input_size);
  std::vector<uint8_t> skeleton;
  std::vector<uint8_t> refs;

  zucchini::status::Code status = zucchini::SplitBinary(image, &skeleton, &refs);
  if (status != zucchini::status::kStatusSuccess) {
    return static_cast<int>(status);
  }

  uint8_t* skel_buf = nullptr;
  if (!skeleton.empty()) {
    skel_buf = static_cast<uint8_t*>(malloc(skeleton.size()));
    if (!skel_buf) {
      return static_cast<int>(zucchini::status::kStatusFatal);
    }
    std::memcpy(skel_buf, skeleton.data(), skeleton.size());
  }

  uint8_t* refs_buf = nullptr;
  if (!refs.empty()) {
    refs_buf = static_cast<uint8_t*>(malloc(refs.size()));
    if (!refs_buf) {
      free(skel_buf);
      return static_cast<int>(zucchini::status::kStatusFatal);
    }
    std::memcpy(refs_buf, refs.data(), refs.size());
  }

  *skeleton_out = skel_buf;
  *skeleton_size = skeleton.size();
  *refs_out = refs_buf;
  *refs_size = refs.size();
  return static_cast<int>(zucchini::status::kStatusSuccess);
}

int zucchini_merge(const uint8_t* skeleton_data,
                   size_t skeleton_size,
                   const uint8_t* refs_data,
                   size_t refs_size,
                   uint8_t** output_out,
                   size_t* output_size) {
  if (!output_out || !output_size) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }
  *output_out = nullptr;
  *output_size = 0;
  if (skeleton_size > std::numeric_limits<uint32_t>::max() ||
      refs_size > std::numeric_limits<uint32_t>::max() ||
      (!skeleton_data && skeleton_size > 0) || (!refs_data && refs_size > 0)) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }

  zucchini::ConstBufferView skeleton(skeleton_data, skeleton_size);
  zucchini::ConstBufferView refs(refs_data, refs_size);
  std::vector<uint8_t> output;

  zucchini::status::Code status = zucchini::MergeBinary(skeleton, refs, &output);
  if (status != zucchini::status::kStatusSuccess) {
    return static_cast<int>(status);
  }

  uint8_t* out_buf = nullptr;
  if (!output.empty()) {
    out_buf = static_cast<uint8_t*>(malloc(output.size()));
    if (!out_buf) {
      return static_cast<int>(zucchini::status::kStatusFatal);
    }
    std::memcpy(out_buf, output.data(), output.size());
  }

  *output_out = out_buf;
  *output_size = output.size();
  return static_cast<int>(zucchini::status::kStatusSuccess);
}

int zucchini_split_in_place(uint8_t* data,
                            size_t size,
                            uint8_t** refs_out,
                            size_t* refs_size) {
  if (!data || !refs_out || !refs_size) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }
  *refs_out = nullptr;
  *refs_size = 0;
  if (size > std::numeric_limits<uint32_t>::max()) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }

  zucchini::MutableBufferView image(data, size);
  std::vector<uint8_t> refs;

  zucchini::status::Code status = zucchini::SplitBinaryInPlace(image, &refs);
  if (status != zucchini::status::kStatusSuccess) {
    return static_cast<int>(status);
  }

  uint8_t* refs_buf = nullptr;
  if (!refs.empty()) {
    refs_buf = static_cast<uint8_t*>(malloc(refs.size()));
    if (!refs_buf) {
      return static_cast<int>(zucchini::status::kStatusFatal);
    }
    std::memcpy(refs_buf, refs.data(), refs.size());
  }

  *refs_out = refs_buf;
  *refs_size = refs.size();
  return static_cast<int>(zucchini::status::kStatusSuccess);
}

int zucchini_merge_in_place(uint8_t* skeleton_data,
                            size_t skeleton_size,
                            const uint8_t* refs_data,
                            size_t refs_size) {
  if (!skeleton_data || (!refs_data && refs_size > 0) ||
      skeleton_size > std::numeric_limits<uint32_t>::max() ||
      refs_size > std::numeric_limits<uint32_t>::max()) {
    return static_cast<int>(zucchini::status::kStatusInvalidParam);
  }
  zucchini::MutableBufferView skeleton(skeleton_data, skeleton_size);
  zucchini::ConstBufferView refs(refs_data, refs_size);
  zucchini::status::Code status = zucchini::MergeBinaryInPlace(skeleton, refs);
  return static_cast<int>(status);
}

void zucchini_free(uint8_t* buffer) {
  free(buffer);
}

}  // extern "C"
