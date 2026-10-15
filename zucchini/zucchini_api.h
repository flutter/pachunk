// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ZUCCHINI_API_H_
#define ZUCCHINI_API_H_

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32)
#define ZUCCHINI_EXPORT __declspec(dllexport)
#else
#define ZUCCHINI_EXPORT __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

// Generates a Zucchini patch from |old_data| to |new_data|.
// On success, allocates memory for |*patch_out|, sets |*patch_size|, and returns 0 (kStatusSuccess).
// The caller is responsible for freeing |*patch_out| using free().
// On failure, returns a non-zero status code.
ZUCCHINI_EXPORT int zucchini_gen(const uint8_t* old_data,
                                 size_t old_size,
                                 const uint8_t* new_data,
                                 size_t new_size,
                                 uint8_t** patch_out,
                                 size_t* patch_size);

// Applies a Zucchini patch |patch_data| to |old_data| to generate the new file in |*new_out|.
// On success, allocates memory for |*new_out|, sets |*new_size|, and returns 0 (kStatusSuccess).
// The caller is responsible for freeing |*new_out| using free().
// On failure, returns a non-zero status code.
ZUCCHINI_EXPORT int zucchini_apply(const uint8_t* old_data,
                                   size_t old_size,
                                   const uint8_t* patch_data,
                                   size_t patch_size,
                                   uint8_t** new_out,
                                   size_t* new_size);

// Deconstructs |input_data| into a normalized skeleton binary |*skeleton_out| (with pointer locations zeroed)
// and serialized reference metadata |*refs_out|.
// On success, allocates memory for |*skeleton_out| and |*refs_out|, sets |*skeleton_size| and |*refs_size|, and returns 0 (kStatusSuccess).
// The caller is responsible for freeing |*skeleton_out| and |*refs_out| using free().
// On failure, returns a non-zero status code.
ZUCCHINI_EXPORT int zucchini_split(const uint8_t* input_data,
                                   size_t input_size,
                                   uint8_t** skeleton_out,
                                   size_t* skeleton_size,
                                   uint8_t** refs_out,
                                   size_t* refs_size);

// Reconstructs the original binary in |*output_out| by applying reference metadata |refs_data|
// to skeleton binary |skeleton_data|.
// On success, allocates memory for |*output_out|, sets |*output_size|, and returns 0 (kStatusSuccess).
// The caller is responsible for freeing |*output_out| using free().
// On failure, returns a non-zero status code.
ZUCCHINI_EXPORT int zucchini_merge(const uint8_t* skeleton_data,
                                   size_t skeleton_size,
                                   const uint8_t* refs_data,
                                   size_t refs_size,
                                   uint8_t** output_out,
                                   size_t* output_size);

// Deconstructs |data| of |size| bytes IN PLACE into a normalized skeleton binary
// (mutating |data|) and allocates serialized reference metadata in |*refs_out|.
// The caller is responsible for freeing |*refs_out| using free().
ZUCCHINI_EXPORT int zucchini_split_in_place(uint8_t* data,
                                            size_t size,
                                            uint8_t** refs_out,
                                            size_t* refs_size);

// Reconstructs the original binary IN PLACE by applying reference metadata
// |refs_data| directly into |skeleton_data| of |skeleton_size| bytes.
ZUCCHINI_EXPORT int zucchini_merge_in_place(uint8_t* skeleton_data,
                                            size_t skeleton_size,
                                            const uint8_t* refs_data,
                                            size_t refs_size);

// Releases a buffer previously returned through an output parameter of any
// function in this API (e.g. |*patch_out|, |*refs_out|) using the same C
// runtime heap that allocated it. Passing nullptr is a no-op. Callers in other
// runtimes (e.g. Dart FFI on Windows) must use this instead of their own free.
ZUCCHINI_EXPORT void zucchini_free(uint8_t* buffer);

#ifdef __cplusplus
}
#endif

#endif  // ZUCCHINI_API_H_
