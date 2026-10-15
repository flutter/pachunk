// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ZSTD_H_235446
#define ZSTD_H_235446

#if defined (__cplusplus)
extern "C" {
#endif

#include <stddef.h>   /* size_t */
#include <stdint.h>   /* uint32_t, etc. */

#ifndef ZSTDLIB_VISIBILITY
#  if defined(__GNUC__) && (__GNUC__ >= 4)
#    define ZSTDLIB_VISIBILITY __attribute__ ((visibility ("default")))
#  elif defined(_MSC_VER)
#    define ZSTDLIB_VISIBILITY __declspec(dllexport)
#  else
#    define ZSTDLIB_VISIBILITY
#  endif
#endif

#define ZSTDLIB_API ZSTDLIB_VISIBILITY

#define ZSTD_VERSION_MAJOR    1
#define ZSTD_VERSION_MINOR    5
#define ZSTD_VERSION_RELEASE  7
#define ZSTD_VERSION_NUMBER  (ZSTD_VERSION_MAJOR * 100 * 100 + ZSTD_VERSION_MINOR * 100 + ZSTD_VERSION_RELEASE)

#define ZSTD_CONTENTSIZE_UNKNOWN (0ULL - 1)
#define ZSTD_CONTENTSIZE_ERROR   (0ULL - 2)

ZSTDLIB_API unsigned ZSTD_versionNumber(void);
ZSTDLIB_API const char* ZSTD_versionString(void);

ZSTDLIB_API size_t ZSTD_compress(void* dst, size_t dstCapacity,
                                const void* src, size_t srcSize,
                                int compressionLevel);

ZSTDLIB_API size_t ZSTD_decompress(void* dst, size_t dstCapacity,
                                  const void* src, size_t compressedSize);

ZSTDLIB_API unsigned long long ZSTD_getFrameContentSize(const void *src, size_t srcSize);

ZSTDLIB_API size_t ZSTD_compressBound(size_t srcSize);
ZSTDLIB_API unsigned ZSTD_isError(size_t code);
ZSTDLIB_API const char* ZSTD_getErrorName(size_t code);
ZSTDLIB_API int ZSTD_minCLevel(void);
ZSTDLIB_API int ZSTD_maxCLevel(void);
ZSTDLIB_API int ZSTD_defaultCLevel(void);

/* Context Management */
typedef struct ZSTD_CCtx_s ZSTD_CCtx;
ZSTDLIB_API ZSTD_CCtx* ZSTD_createCCtx(void);
ZSTDLIB_API size_t ZSTD_freeCCtx(ZSTD_CCtx* cctx);

typedef struct ZSTD_DCtx_s ZSTD_DCtx;
ZSTDLIB_API ZSTD_DCtx* ZSTD_createDCtx(void);
ZSTDLIB_API size_t ZSTD_freeDCtx(ZSTD_DCtx* dctx);

/* Dictionary API */
typedef struct ZSTD_CDict_s ZSTD_CDict;
ZSTDLIB_API ZSTD_CDict* ZSTD_createCDict(const void* dictBuffer, size_t dictSize, int compressionLevel);
ZSTDLIB_API size_t ZSTD_freeCDict(ZSTD_CDict* CDict);
ZSTDLIB_API size_t ZSTD_compress_usingCDict(ZSTD_CCtx* cctx,
                                           void* dst, size_t dstCapacity,
                                           const void* src, size_t srcSize,
                                           const ZSTD_CDict* cdict);

typedef struct ZSTD_DDict_s ZSTD_DDict;
ZSTDLIB_API ZSTD_DDict* ZSTD_createDDict(const void* dictBuffer, size_t dictSize);
ZSTDLIB_API size_t ZSTD_freeDDict(ZSTD_DDict* ddict);
ZSTDLIB_API size_t ZSTD_decompress_usingDDict(ZSTD_DCtx* dctx,
                                             void* dst, size_t dstCapacity,
                                             const void* src, size_t srcSize,
                                             const ZSTD_DDict* ddict);

/* Dictionary Training API */
typedef struct {
    int compressionLevel;        /* 0: default; <= 0: default; > 0: level */
    unsigned notificationLevel;  /* 0: default; 1: info; 2: debug */
    unsigned dictID;             /* 0: default; > 0: dictID */
} ZDICT_params_t;

typedef struct {
    unsigned k;                  /* Segment size : constraint: 0 < k : Reasonable range [16, 2048+] */
    unsigned d;                  /* d <= k : Reasonable range [6, 16] */
    unsigned steps;              /* Number of steps : 0 means default (40) */
    unsigned nbThreads;          /* Number of threads : 0 or 1 means single-thread */
    double splitPoint;           /* Percentage of samples used for training: 0.0 means default (0.75) */
    unsigned shrinkDict;         /* Train dictionaries to shrink in size. 0: default */
    unsigned shrinkDictMaxRegression;
    ZDICT_params_t zParams;
} ZDICT_cover_params_t;

typedef struct {
    unsigned k;                  /* Segment size : constraint: 0 < k : Reasonable range [16, 2048+] */
    unsigned d;                  /* d <= k : Reasonable range [6, 16] */
    unsigned f;                  /* log of size of frequency array : 0 or 1 means default(20) */
    unsigned steps;              /* Number of steps : 0 means default (40) */
    unsigned nbThreads;          /* Number of threads : 0 or 1 means single-thread */
    double splitPoint;           /* Percentage of samples used for training: 0.0 means default (0.75) */
    unsigned accel;              /* Acceleration level: 0 or 1 means default(1), higher is faster */
    unsigned shrinkDict;         /* Train dictionaries to shrink in size. 0: default */
    unsigned shrinkDictMaxRegression;
    ZDICT_params_t zParams;
} ZDICT_fastCover_params_t;

ZSTDLIB_API size_t ZDICT_trainFromBuffer(void* dictBuffer, size_t dictBufferCapacity,
                                        const void* samplesBuffer,
                                        const size_t* samplesSizes, unsigned nbSamples);

ZSTDLIB_API size_t ZDICT_trainFromBuffer_cover(void* dictBuffer, size_t dictBufferCapacity,
                                              const void* samplesBuffer,
                                              const size_t* samplesSizes, unsigned nbSamples,
                                              ZDICT_cover_params_t parameters);

ZSTDLIB_API size_t ZDICT_trainFromBuffer_fastCover(void* dictBuffer, size_t dictBufferCapacity,
                                                  const void* samplesBuffer,
                                                  const size_t* samplesSizes, unsigned nbSamples,
                                                  ZDICT_fastCover_params_t parameters);

ZSTDLIB_API unsigned ZDICT_isError(size_t code);
ZSTDLIB_API const char* ZDICT_getErrorName(size_t code);

#if defined (__cplusplus)
}
#endif

#endif /* ZSTD_H_235446 */
