// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "libdeflate.h"
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32) || defined(__WIN32__) || defined(WIN32)
#  include <windows.h>
   typedef HMODULE lib_handle_t;
#  define LOAD_LIB(name) LoadLibraryA(name)
#  define LOAD_SYM(handle, sym) GetProcAddress(handle, sym)
#  define CLOSE_LIB(handle) FreeLibrary(handle)
#else
#  include <dlfcn.h>
   typedef void* lib_handle_t;
#  define LOAD_LIB(name) dlopen(name, RTLD_LAZY | RTLD_LOCAL)
#  define LOAD_SYM(handle, sym) dlsym(handle, sym)
#  define CLOSE_LIB(handle) dlclose(handle)
#endif

// Function pointer signatures matching libdeflate ABI
typedef void* (*fn_libdeflate_alloc_compressor)(int);
typedef void (*fn_libdeflate_free_compressor)(void*);
typedef size_t (*fn_libdeflate_deflate_compress)(void*, const void*, size_t, void*, size_t);
typedef size_t (*fn_libdeflate_deflate_compress_bound)(void*, size_t);

typedef void* (*fn_libdeflate_alloc_decompressor)(void);
typedef void (*fn_libdeflate_free_decompressor)(void*);
typedef int32_t (*fn_libdeflate_deflate_decompress)(void*, const void*, size_t, void*, size_t, size_t*);

typedef size_t (*fn_libdeflate_zlib_compress)(void*, const void*, size_t, void*, size_t);
typedef size_t (*fn_libdeflate_zlib_compress_bound)(void*, size_t);
typedef int32_t (*fn_libdeflate_zlib_decompress)(void*, const void*, size_t, void*, size_t, size_t*);

typedef size_t (*fn_libdeflate_gzip_compress)(void*, const void*, size_t, void*, size_t);
typedef size_t (*fn_libdeflate_gzip_compress_bound)(void*, size_t);
typedef int32_t (*fn_libdeflate_gzip_decompress)(void*, const void*, size_t, void*, size_t, size_t*);

typedef uint32_t (*fn_libdeflate_crc32)(uint32_t, const void*, size_t);
typedef uint32_t (*fn_libdeflate_adler32)(uint32_t, const void*, size_t);

static lib_handle_t g_libdeflate_handle = NULL;
static int g_libdeflate_initialized = 0;

static fn_libdeflate_alloc_compressor p_libdeflate_alloc_compressor = NULL;
static fn_libdeflate_free_compressor p_libdeflate_free_compressor = NULL;
static fn_libdeflate_deflate_compress p_libdeflate_deflate_compress = NULL;
static fn_libdeflate_deflate_compress_bound p_libdeflate_deflate_compress_bound = NULL;

static fn_libdeflate_alloc_decompressor p_libdeflate_alloc_decompressor = NULL;
static fn_libdeflate_free_decompressor p_libdeflate_free_decompressor = NULL;
static fn_libdeflate_deflate_decompress p_libdeflate_deflate_decompress = NULL;

static fn_libdeflate_zlib_compress p_libdeflate_zlib_compress = NULL;
static fn_libdeflate_zlib_compress_bound p_libdeflate_zlib_compress_bound = NULL;
static fn_libdeflate_zlib_decompress p_libdeflate_zlib_decompress = NULL;

static fn_libdeflate_gzip_compress p_libdeflate_gzip_compress = NULL;
static fn_libdeflate_gzip_compress_bound p_libdeflate_gzip_compress_bound = NULL;
static fn_libdeflate_gzip_decompress p_libdeflate_gzip_decompress = NULL;

static fn_libdeflate_crc32 p_libdeflate_crc32 = NULL;
static fn_libdeflate_adler32 p_libdeflate_adler32 = NULL;

static void init_libdeflate_backend(void) {
  if (g_libdeflate_initialized) return;
  g_libdeflate_initialized = 1;

#if defined(_WIN32)
  const char* candidates[] = {
    "libdeflate.dll", "deflate.dll", NULL
  };
#elif defined(__APPLE__)
  const char* candidates[] = {
    "libdeflate.dylib", "libdeflate.0.dylib",
    "/opt/homebrew/lib/libdeflate.dylib",
    "/usr/local/lib/libdeflate.dylib", NULL
  };
#else
  const char* candidates[] = {
    "libdeflate.so.0", "libdeflate.so",
    "/usr/lib/x86_64-linux-gnu/libdeflate.so.0",
    "/usr/lib/x86_64-linux-gnu/libdeflate.so",
    "/usr/lib/aarch64-linux-gnu/libdeflate.so.0",
    "/usr/lib/aarch64-linux-gnu/libdeflate.so",
    "/usr/lib64/libdeflate.so.0",
    "/usr/lib64/libdeflate.so",
    "/usr/lib/libdeflate.so.0",
    "/usr/lib/libdeflate.so", NULL
  };
#endif

  for (int i = 0; candidates[i] != NULL; ++i) {
    g_libdeflate_handle = LOAD_LIB(candidates[i]);
    if (g_libdeflate_handle) break;
  }

  if (g_libdeflate_handle) {
    p_libdeflate_alloc_compressor = (fn_libdeflate_alloc_compressor)LOAD_SYM(g_libdeflate_handle, "libdeflate_alloc_compressor");
    p_libdeflate_free_compressor = (fn_libdeflate_free_compressor)LOAD_SYM(g_libdeflate_handle, "libdeflate_free_compressor");
    p_libdeflate_deflate_compress = (fn_libdeflate_deflate_compress)LOAD_SYM(g_libdeflate_handle, "libdeflate_deflate_compress");
    p_libdeflate_deflate_compress_bound = (fn_libdeflate_deflate_compress_bound)LOAD_SYM(g_libdeflate_handle, "libdeflate_deflate_compress_bound");

    p_libdeflate_alloc_decompressor = (fn_libdeflate_alloc_decompressor)LOAD_SYM(g_libdeflate_handle, "libdeflate_alloc_decompressor");
    p_libdeflate_free_decompressor = (fn_libdeflate_free_decompressor)LOAD_SYM(g_libdeflate_handle, "libdeflate_free_decompressor");
    p_libdeflate_deflate_decompress = (fn_libdeflate_deflate_decompress)LOAD_SYM(g_libdeflate_handle, "libdeflate_deflate_decompress");

    p_libdeflate_zlib_compress = (fn_libdeflate_zlib_compress)LOAD_SYM(g_libdeflate_handle, "libdeflate_zlib_compress");
    p_libdeflate_zlib_compress_bound = (fn_libdeflate_zlib_compress_bound)LOAD_SYM(g_libdeflate_handle, "libdeflate_zlib_compress_bound");
    p_libdeflate_zlib_decompress = (fn_libdeflate_zlib_decompress)LOAD_SYM(g_libdeflate_handle, "libdeflate_zlib_decompress");

    p_libdeflate_gzip_compress = (fn_libdeflate_gzip_compress)LOAD_SYM(g_libdeflate_handle, "libdeflate_gzip_compress");
    p_libdeflate_gzip_compress_bound = (fn_libdeflate_gzip_compress_bound)LOAD_SYM(g_libdeflate_handle, "libdeflate_gzip_compress_bound");
    p_libdeflate_gzip_decompress = (fn_libdeflate_gzip_decompress)LOAD_SYM(g_libdeflate_handle, "libdeflate_gzip_decompress");

    p_libdeflate_crc32 = (fn_libdeflate_crc32)LOAD_SYM(g_libdeflate_handle, "libdeflate_crc32");
    p_libdeflate_adler32 = (fn_libdeflate_adler32)LOAD_SYM(g_libdeflate_handle, "libdeflate_adler32");
  }
}

void* libdeflate_alloc_compressor(int compression_level) {
  init_libdeflate_backend();
  return p_libdeflate_alloc_compressor ? p_libdeflate_alloc_compressor(compression_level) : (void*)0x1;
}

void libdeflate_free_compressor(void* compressor) {
  init_libdeflate_backend();
  if (p_libdeflate_free_compressor && compressor != (void*)0x1) {
    p_libdeflate_free_compressor(compressor);
  }
}

size_t libdeflate_deflate_compress(
    void* compressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability) {
  init_libdeflate_backend();
  if (p_libdeflate_deflate_compress) {
    return p_libdeflate_deflate_compress(compressor, in, in_nbytes, out, out_nbytes_availability);
  }
  return 0;
}

size_t libdeflate_deflate_compress_bound(
    void* compressor,
    size_t in_nbytes) {
  init_libdeflate_backend();
  if (p_libdeflate_deflate_compress_bound) {
    return p_libdeflate_deflate_compress_bound(compressor, in_nbytes);
  }
  return in_nbytes + (in_nbytes >> 8) + 64;
}

void* libdeflate_alloc_decompressor(void) {
  init_libdeflate_backend();
  return p_libdeflate_alloc_decompressor ? p_libdeflate_alloc_decompressor() : (void*)0x2;
}

void libdeflate_free_decompressor(void* decompressor) {
  init_libdeflate_backend();
  if (p_libdeflate_free_decompressor && decompressor != (void*)0x2) {
    p_libdeflate_free_decompressor(decompressor);
  }
}

int32_t libdeflate_deflate_decompress(
    void* decompressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability,
    size_t* actual_out_nbytes_ret) {
  init_libdeflate_backend();
  if (p_libdeflate_deflate_decompress) {
    return p_libdeflate_deflate_decompress(decompressor, in, in_nbytes, out, out_nbytes_availability, actual_out_nbytes_ret);
  }
  return -1;
}

size_t libdeflate_zlib_compress(
    void* compressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability) {
  init_libdeflate_backend();
  if (p_libdeflate_zlib_compress) {
    return p_libdeflate_zlib_compress(compressor, in, in_nbytes, out, out_nbytes_availability);
  }
  return 0;
}

size_t libdeflate_zlib_compress_bound(
    void* compressor,
    size_t in_nbytes) {
  init_libdeflate_backend();
  if (p_libdeflate_zlib_compress_bound) {
    return p_libdeflate_zlib_compress_bound(compressor, in_nbytes);
  }
  return in_nbytes + (in_nbytes >> 8) + 64;
}

int32_t libdeflate_zlib_decompress(
    void* decompressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability,
    size_t* actual_out_nbytes_ret) {
  init_libdeflate_backend();
  if (p_libdeflate_zlib_decompress) {
    return p_libdeflate_zlib_decompress(decompressor, in, in_nbytes, out, out_nbytes_availability, actual_out_nbytes_ret);
  }
  return -1;
}

size_t libdeflate_gzip_compress(
    void* compressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability) {
  init_libdeflate_backend();
  if (p_libdeflate_gzip_compress) {
    return p_libdeflate_gzip_compress(compressor, in, in_nbytes, out, out_nbytes_availability);
  }
  return 0;
}

size_t libdeflate_gzip_compress_bound(
    void* compressor,
    size_t in_nbytes) {
  init_libdeflate_backend();
  if (p_libdeflate_gzip_compress_bound) {
    return p_libdeflate_gzip_compress_bound(compressor, in_nbytes);
  }
  return in_nbytes + (in_nbytes >> 8) + 64;
}

int32_t libdeflate_gzip_decompress(
    void* decompressor,
    const void* in,
    size_t in_nbytes,
    void* out,
    size_t out_nbytes_availability,
    size_t* actual_out_nbytes_ret) {
  init_libdeflate_backend();
  if (p_libdeflate_gzip_decompress) {
    return p_libdeflate_gzip_decompress(decompressor, in, in_nbytes, out, out_nbytes_availability, actual_out_nbytes_ret);
  }
  return -1;
}

uint32_t libdeflate_crc32(
    uint32_t crc,
    const void* buffer,
    size_t len) {
  init_libdeflate_backend();
  if (p_libdeflate_crc32) {
    return p_libdeflate_crc32(crc, buffer, len);
  }
  return 0;
}

uint32_t libdeflate_adler32(
    uint32_t adler,
    const void* buffer,
    size_t len) {
  init_libdeflate_backend();
  if (p_libdeflate_adler32) {
    return p_libdeflate_adler32(adler, buffer, len);
  }
  return 1;
}
