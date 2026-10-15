// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef LIBDEFLATE_H_235446
#define LIBDEFLATE_H_235446

#if defined (__cplusplus)
extern "C" {
#endif

#include <stddef.h>   /* size_t */
#include <stdint.h>   /* uint32_t, int32_t, etc. */

#ifndef LIBDEFLATE_VISIBILITY
#  if defined(__GNUC__) && (__GNUC__ >= 4)
#    define LIBDEFLATE_VISIBILITY __attribute__ ((visibility ("default")))
#  elif defined(_MSC_VER)
#    define LIBDEFLATE_VISIBILITY __declspec(dllexport)
#  else
#    define LIBDEFLATE_VISIBILITY
#  endif
#endif

#define LIBDEFLATE_API LIBDEFLATE_VISIBILITY

#define LIBDEFLATE_VERSION_MAJOR 1
#define LIBDEFLATE_VERSION_MINOR 23
#define LIBDEFLATE_VERSION_STRING "1.23"

/* Compressor Allocation & Management */
LIBDEFLATE_API void* libdeflate_alloc_compressor(int compression_level);
LIBDEFLATE_API void libdeflate_free_compressor(void* compressor);

/* Raw Deflate Compression */
LIBDEFLATE_API size_t libdeflate_deflate_compress(
    void* compressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability);

LIBDEFLATE_API size_t libdeflate_deflate_compress_bound(
    void* compressor,
    size_t in_nbytes);

/* Decompressor Allocation & Management */
LIBDEFLATE_API void* libdeflate_alloc_decompressor(void);
LIBDEFLATE_API void libdeflate_free_decompressor(void* decompressor);

/* Raw Deflate Decompression */
LIBDEFLATE_API int32_t libdeflate_deflate_decompress(
    void* decompressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability,
    size_t* actual_out_nbytes_ret);

/* Zlib Compression & Decompression */
LIBDEFLATE_API size_t libdeflate_zlib_compress(
    void* compressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability);

LIBDEFLATE_API size_t libdeflate_zlib_compress_bound(
    void* compressor,
    size_t in_nbytes);

LIBDEFLATE_API int32_t libdeflate_zlib_decompress(
    void* decompressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability,
    size_t* actual_out_nbytes_ret);

/* Gzip Compression & Decompression */
LIBDEFLATE_API size_t libdeflate_gzip_compress(
    void* compressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability);

LIBDEFLATE_API size_t libdeflate_gzip_compress_bound(
    void* compressor,
    size_t in_nbytes);

LIBDEFLATE_API int32_t libdeflate_gzip_decompress(
    void* decompressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability,
    size_t* actual_out_nbytes_ret);

/* Hardware-Accelerated SIMD Checksums */
LIBDEFLATE_API uint32_t libdeflate_crc32(
    uint32_t crc,
    const void* buffer,
    size_t len);

LIBDEFLATE_API uint32_t libdeflate_adler32(
    uint32_t adler,
    const void* buffer,
    size_t len);

#if defined (__cplusplus)
}
#endif

#endif /* LIBDEFLATE_H_235446 */
