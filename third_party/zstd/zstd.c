// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "zstd.h"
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

// Function pointer signatures matching libzstd ABI
typedef unsigned (*fn_ZSTD_versionNumber)(void);
typedef const char* (*fn_ZSTD_versionString)(void);
typedef size_t (*fn_ZSTD_compress)(void*, size_t, const void*, size_t, int);
typedef size_t (*fn_ZSTD_decompress)(void*, size_t, const void*, size_t);
typedef unsigned long long (*fn_ZSTD_getFrameContentSize)(const void*, size_t);
typedef size_t (*fn_ZSTD_compressBound)(size_t);
typedef unsigned (*fn_ZSTD_isError)(size_t);
typedef const char* (*fn_ZSTD_getErrorName)(size_t);
typedef int (*fn_ZSTD_minCLevel)(void);
typedef int (*fn_ZSTD_maxCLevel)(void);
typedef int (*fn_ZSTD_defaultCLevel)(void);

typedef ZSTD_CCtx* (*fn_ZSTD_createCCtx)(void);
typedef size_t (*fn_ZSTD_freeCCtx)(ZSTD_CCtx*);
typedef ZSTD_DCtx* (*fn_ZSTD_createDCtx)(void);
typedef size_t (*fn_ZSTD_freeDCtx)(ZSTD_DCtx*);

typedef ZSTD_CDict* (*fn_ZSTD_createCDict)(const void*, size_t, int);
typedef size_t (*fn_ZSTD_freeCDict)(ZSTD_CDict*);
typedef size_t (*fn_ZSTD_compress_usingCDict)(ZSTD_CCtx*, void*, size_t, const void*, size_t, const ZSTD_CDict*);

typedef ZSTD_DDict* (*fn_ZSTD_createDDict)(const void*, size_t);
typedef size_t (*fn_ZSTD_freeDDict)(ZSTD_DDict*);
typedef size_t (*fn_ZSTD_decompress_usingDDict)(ZSTD_DCtx*, void*, size_t, const void*, size_t, const ZSTD_DDict*);

typedef size_t (*fn_ZDICT_trainFromBuffer)(void*, size_t, const void*, const size_t*, unsigned);
typedef size_t (*fn_ZDICT_trainFromBuffer_cover)(void*, size_t, const void*, const size_t*, unsigned, ZDICT_cover_params_t);
typedef size_t (*fn_ZDICT_trainFromBuffer_fastCover)(void*, size_t, const void*, const size_t*, unsigned, ZDICT_fastCover_params_t);
typedef unsigned (*fn_ZDICT_isError)(size_t);
typedef const char* (*fn_ZDICT_getErrorName)(size_t);

static lib_handle_t g_zstd_handle = NULL;
static int g_zstd_initialized = 0;

static fn_ZSTD_versionNumber p_ZSTD_versionNumber = NULL;
static fn_ZSTD_versionString p_ZSTD_versionString = NULL;
static fn_ZSTD_compress p_ZSTD_compress = NULL;
static fn_ZSTD_decompress p_ZSTD_decompress = NULL;
static fn_ZSTD_getFrameContentSize p_ZSTD_getFrameContentSize = NULL;
static fn_ZSTD_compressBound p_ZSTD_compressBound = NULL;
static fn_ZSTD_isError p_ZSTD_isError = NULL;
static fn_ZSTD_getErrorName p_ZSTD_getErrorName = NULL;
static fn_ZSTD_minCLevel p_ZSTD_minCLevel = NULL;
static fn_ZSTD_maxCLevel p_ZSTD_maxCLevel = NULL;
static fn_ZSTD_defaultCLevel p_ZSTD_defaultCLevel = NULL;

static fn_ZSTD_createCCtx p_ZSTD_createCCtx = NULL;
static fn_ZSTD_freeCCtx p_ZSTD_freeCCtx = NULL;
static fn_ZSTD_createDCtx p_ZSTD_createDCtx = NULL;
static fn_ZSTD_freeDCtx p_ZSTD_freeDCtx = NULL;

static fn_ZSTD_createCDict p_ZSTD_createCDict = NULL;
static fn_ZSTD_freeCDict p_ZSTD_freeCDict = NULL;
static fn_ZSTD_compress_usingCDict p_ZSTD_compress_usingCDict = NULL;

static fn_ZSTD_createDDict p_ZSTD_createDDict = NULL;
static fn_ZSTD_freeDDict p_ZSTD_freeDDict = NULL;
static fn_ZSTD_decompress_usingDDict p_ZSTD_decompress_usingDDict = NULL;

static fn_ZDICT_trainFromBuffer p_ZDICT_trainFromBuffer = NULL;
static fn_ZDICT_trainFromBuffer_cover p_ZDICT_trainFromBuffer_cover = NULL;
static fn_ZDICT_trainFromBuffer_fastCover p_ZDICT_trainFromBuffer_fastCover = NULL;
static fn_ZDICT_isError p_ZDICT_isError = NULL;
static fn_ZDICT_getErrorName p_ZDICT_getErrorName = NULL;

static void init_zstd_backend(void) {
  if (g_zstd_initialized) return;
  g_zstd_initialized = 1;

#if defined(_WIN32)
  const char* candidates[] = {
    "zstd.dll", "libzstd.dll", NULL
  };
#elif defined(__APPLE__)
  const char* candidates[] = {
    "libzstd.dylib", "libzstd.1.dylib",
    "/opt/homebrew/lib/libzstd.dylib",
    "/usr/local/lib/libzstd.dylib", NULL
  };
#else
  const char* candidates[] = {
    "libzstd.so.1", "libzstd.so",
    "/usr/lib/x86_64-linux-gnu/libzstd.so.1",
    "/usr/lib/x86_64-linux-gnu/libzstd.so",
    "/usr/lib/aarch64-linux-gnu/libzstd.so.1",
    "/usr/lib/aarch64-linux-gnu/libzstd.so",
    "/usr/lib64/libzstd.so.1",
    "/usr/lib64/libzstd.so",
    "/usr/lib/libzstd.so.1",
    "/usr/lib/libzstd.so", NULL
  };
#endif

  for (int i = 0; candidates[i] != NULL; ++i) {
    g_zstd_handle = LOAD_LIB(candidates[i]);
    if (g_zstd_handle) break;
  }

  if (g_zstd_handle) {
    p_ZSTD_versionNumber = (fn_ZSTD_versionNumber)LOAD_SYM(g_zstd_handle, "ZSTD_versionNumber");
    p_ZSTD_versionString = (fn_ZSTD_versionString)LOAD_SYM(g_zstd_handle, "ZSTD_versionString");
    p_ZSTD_compress = (fn_ZSTD_compress)LOAD_SYM(g_zstd_handle, "ZSTD_compress");
    p_ZSTD_decompress = (fn_ZSTD_decompress)LOAD_SYM(g_zstd_handle, "ZSTD_decompress");
    p_ZSTD_getFrameContentSize = (fn_ZSTD_getFrameContentSize)LOAD_SYM(g_zstd_handle, "ZSTD_getFrameContentSize");
    p_ZSTD_compressBound = (fn_ZSTD_compressBound)LOAD_SYM(g_zstd_handle, "ZSTD_compressBound");
    p_ZSTD_isError = (fn_ZSTD_isError)LOAD_SYM(g_zstd_handle, "ZSTD_isError");
    p_ZSTD_getErrorName = (fn_ZSTD_getErrorName)LOAD_SYM(g_zstd_handle, "ZSTD_getErrorName");
    p_ZSTD_minCLevel = (fn_ZSTD_minCLevel)LOAD_SYM(g_zstd_handle, "ZSTD_minCLevel");
    p_ZSTD_maxCLevel = (fn_ZSTD_maxCLevel)LOAD_SYM(g_zstd_handle, "ZSTD_maxCLevel");
    p_ZSTD_defaultCLevel = (fn_ZSTD_defaultCLevel)LOAD_SYM(g_zstd_handle, "ZSTD_defaultCLevel");

    p_ZSTD_createCCtx = (fn_ZSTD_createCCtx)LOAD_SYM(g_zstd_handle, "ZSTD_createCCtx");
    p_ZSTD_freeCCtx = (fn_ZSTD_freeCCtx)LOAD_SYM(g_zstd_handle, "ZSTD_freeCCtx");
    p_ZSTD_createDCtx = (fn_ZSTD_createDCtx)LOAD_SYM(g_zstd_handle, "ZSTD_createDCtx");
    p_ZSTD_freeDCtx = (fn_ZSTD_freeDCtx)LOAD_SYM(g_zstd_handle, "ZSTD_freeDCtx");

    p_ZSTD_createCDict = (fn_ZSTD_createCDict)LOAD_SYM(g_zstd_handle, "ZSTD_createCDict");
    p_ZSTD_freeCDict = (fn_ZSTD_freeCDict)LOAD_SYM(g_zstd_handle, "ZSTD_freeCDict");
    p_ZSTD_compress_usingCDict = (fn_ZSTD_compress_usingCDict)LOAD_SYM(g_zstd_handle, "ZSTD_compress_usingCDict");

    p_ZSTD_createDDict = (fn_ZSTD_createDDict)LOAD_SYM(g_zstd_handle, "ZSTD_createDDict");
    p_ZSTD_freeDDict = (fn_ZSTD_freeDDict)LOAD_SYM(g_zstd_handle, "ZSTD_freeDDict");
    p_ZSTD_decompress_usingDDict = (fn_ZSTD_decompress_usingDDict)LOAD_SYM(g_zstd_handle, "ZSTD_decompress_usingDDict");

    p_ZDICT_trainFromBuffer = (fn_ZDICT_trainFromBuffer)LOAD_SYM(g_zstd_handle, "ZDICT_trainFromBuffer");
    p_ZDICT_trainFromBuffer_cover = (fn_ZDICT_trainFromBuffer_cover)LOAD_SYM(g_zstd_handle, "ZDICT_trainFromBuffer_cover");
    p_ZDICT_trainFromBuffer_fastCover = (fn_ZDICT_trainFromBuffer_fastCover)LOAD_SYM(g_zstd_handle, "ZDICT_trainFromBuffer_fastCover");
    p_ZDICT_isError = (fn_ZDICT_isError)LOAD_SYM(g_zstd_handle, "ZDICT_isError");
    p_ZDICT_getErrorName = (fn_ZDICT_getErrorName)LOAD_SYM(g_zstd_handle, "ZDICT_getErrorName");
  }
}

unsigned ZSTD_versionNumber(void) {
  init_zstd_backend();
  return p_ZSTD_versionNumber ? p_ZSTD_versionNumber() : ZSTD_VERSION_NUMBER;
}

const char* ZSTD_versionString(void) {
  init_zstd_backend();
  return p_ZSTD_versionString ? p_ZSTD_versionString() : "1.5.7";
}

size_t ZSTD_compress(void* dst, size_t dstCapacity, const void* src, size_t srcSize, int compressionLevel) {
  init_zstd_backend();
  if (p_ZSTD_compress) {
    return p_ZSTD_compress(dst, dstCapacity, src, srcSize, compressionLevel);
  }
  return (size_t)-1;
}

size_t ZSTD_decompress(void* dst, size_t dstCapacity, const void* src, size_t compressedSize) {
  init_zstd_backend();
  if (p_ZSTD_decompress) {
    return p_ZSTD_decompress(dst, dstCapacity, src, compressedSize);
  }
  return (size_t)-1;
}

unsigned long long ZSTD_getFrameContentSize(const void *src, size_t srcSize) {
  init_zstd_backend();
  if (p_ZSTD_getFrameContentSize) {
    return p_ZSTD_getFrameContentSize(src, srcSize);
  }
  return ZSTD_CONTENTSIZE_UNKNOWN;
}

size_t ZSTD_compressBound(size_t srcSize) {
  init_zstd_backend();
  if (p_ZSTD_compressBound) {
    return p_ZSTD_compressBound(srcSize);
  }
  return srcSize + (srcSize >> 8) + (((srcSize) < (128 << 10)) ? (((128 << 10) - (srcSize)) >> 11) /* margin, <= 64 */ : 0);
}

unsigned ZSTD_isError(size_t code) {
  init_zstd_backend();
  if (p_ZSTD_isError) {
    return p_ZSTD_isError(code);
  }
  return (code > (size_t)-100);
}

const char* ZSTD_getErrorName(size_t code) {
  init_zstd_backend();
  if (p_ZSTD_getErrorName) {
    return p_ZSTD_getErrorName(code);
  }
  return ZSTD_isError(code) ? "Unknown Zstd Error" : "No error";
}

int ZSTD_minCLevel(void) {
  init_zstd_backend();
  return p_ZSTD_minCLevel ? p_ZSTD_minCLevel() : 1;
}

int ZSTD_maxCLevel(void) {
  init_zstd_backend();
  return p_ZSTD_maxCLevel ? p_ZSTD_maxCLevel() : 22;
}

int ZSTD_defaultCLevel(void) {
  init_zstd_backend();
  return p_ZSTD_defaultCLevel ? p_ZSTD_defaultCLevel() : 3;
}

ZSTD_CCtx* ZSTD_createCCtx(void) {
  init_zstd_backend();
  return p_ZSTD_createCCtx ? p_ZSTD_createCCtx() : NULL;
}

size_t ZSTD_freeCCtx(ZSTD_CCtx* cctx) {
  init_zstd_backend();
  return p_ZSTD_freeCCtx ? p_ZSTD_freeCCtx(cctx) : 0;
}

ZSTD_DCtx* ZSTD_createDCtx(void) {
  init_zstd_backend();
  return p_ZSTD_createDCtx ? p_ZSTD_createDCtx() : NULL;
}

size_t ZSTD_freeDCtx(ZSTD_DCtx* dctx) {
  init_zstd_backend();
  return p_ZSTD_freeDCtx ? p_ZSTD_freeDCtx(dctx) : 0;
}

ZSTD_CDict* ZSTD_createCDict(const void* dictBuffer, size_t dictSize, int compressionLevel) {
  init_zstd_backend();
  return p_ZSTD_createCDict ? p_ZSTD_createCDict(dictBuffer, dictSize, compressionLevel) : NULL;
}

size_t ZSTD_freeCDict(ZSTD_CDict* CDict) {
  init_zstd_backend();
  return p_ZSTD_freeCDict ? p_ZSTD_freeCDict(CDict) : 0;
}

size_t ZSTD_compress_usingCDict(ZSTD_CCtx* cctx, void* dst, size_t dstCapacity, const void* src, size_t srcSize, const ZSTD_CDict* cdict) {
  init_zstd_backend();
  if (p_ZSTD_compress_usingCDict) {
    return p_ZSTD_compress_usingCDict(cctx, dst, dstCapacity, src, srcSize, cdict);
  }
  return (size_t)-1;
}

typedef struct ZSTD_DDict_s {
  void* inner;
} ZSTD_DDict;

ZSTD_DDict* ZSTD_createDDict(const void* dictBuffer, size_t dictSize) {
  init_zstd_backend();
  return p_ZSTD_createDDict ? p_ZSTD_createDDict(dictBuffer, dictSize) : NULL;
}

size_t ZSTD_freeDDict(ZSTD_DDict* ddict) {
  init_zstd_backend();
  return p_ZSTD_freeDDict ? p_ZSTD_freeDDict(ddict) : 0;
}

size_t ZSTD_decompress_usingDDict(ZSTD_DCtx* dctx, void* dst, size_t dstCapacity, const void* src, size_t srcSize, const ZSTD_DDict* ddict) {
  init_zstd_backend();
  if (p_ZSTD_decompress_usingDDict) {
    return p_ZSTD_decompress_usingDDict(dctx, dst, dstCapacity, src, srcSize, ddict);
  }
  return (size_t)-1;
}

size_t ZDICT_trainFromBuffer(void* dictBuffer, size_t dictBufferCapacity, const void* samplesBuffer, const size_t* samplesSizes, unsigned nbSamples) {
  init_zstd_backend();
  if (p_ZDICT_trainFromBuffer) {
    return p_ZDICT_trainFromBuffer(dictBuffer, dictBufferCapacity, samplesBuffer, samplesSizes, nbSamples);
  }
  return (size_t)-1;
}

size_t ZDICT_trainFromBuffer_cover(void* dictBuffer, size_t dictBufferCapacity, const void* samplesBuffer, const size_t* samplesSizes, unsigned nbSamples, ZDICT_cover_params_t parameters) {
  init_zstd_backend();
  if (p_ZDICT_trainFromBuffer_cover) {
    return p_ZDICT_trainFromBuffer_cover(dictBuffer, dictBufferCapacity, samplesBuffer, samplesSizes, nbSamples, parameters);
  }
  return (size_t)-1;
}

size_t ZDICT_trainFromBuffer_fastCover(void* dictBuffer, size_t dictBufferCapacity, const void* samplesBuffer, const size_t* samplesSizes, unsigned nbSamples, ZDICT_fastCover_params_t parameters) {
  init_zstd_backend();
  if (p_ZDICT_trainFromBuffer_fastCover) {
    return p_ZDICT_trainFromBuffer_fastCover(dictBuffer, dictBufferCapacity, samplesBuffer, samplesSizes, nbSamples, parameters);
  }
  return (size_t)-1;
}

unsigned ZDICT_isError(size_t code) {
  init_zstd_backend();
  if (p_ZDICT_isError) {
    return p_ZDICT_isError(code);
  }
  return (code > (size_t)-100);
}

const char* ZDICT_getErrorName(size_t code) {
  init_zstd_backend();
  if (p_ZDICT_getErrorName) {
    return p_ZDICT_getErrorName(code);
  }
  return ZDICT_isError(code) ? "Unknown Zdict Error" : "No error";
}

