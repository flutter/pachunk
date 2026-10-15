// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_TYPE_PDB_H_
#define COMPONENTS_ZUCCHINI_TYPE_PDB_H_

#include <stddef.h>
#include <stdint.h>

namespace zucchini {
namespace pdb {

#pragma pack(push, 1)

// MSF 7.0 magic string: "Microsoft C/C++ MSF 7.00\r\n\x1aDS\0\0\0" (32 bytes)
constexpr char kMsfMagic[32] = {
    'M', 'i', 'c', 'r', 'o', 's', 'o', 'f', 't', ' ', 'C', '/',
    'C', '+', '+', ' ', 'M', 'S', 'F', ' ', '7', '.', '0', '0',
    '\r', '\n', 0x1a, 'D', 'S', 0x00, 0x00, 0x00};

constexpr uint32_t kPdbVersionVC70 = 20000404;   // 0x01312E40
constexpr uint32_t kDbiVersionV70 = 19990903;    // 0x01310977
constexpr uint32_t kTpiVersionV80 = 20040203;    // 0x0131B4D7

struct SuperBlock {
  char magic[32];
  uint32_t block_size;
  uint32_t free_block_map_block;
  uint32_t num_blocks;
  uint32_t num_directory_bytes;
  uint32_t reserved;
  uint32_t block_map_addr;
};
static_assert(sizeof(SuperBlock) == 56, "SuperBlock size must be 56 bytes");

struct PdbInfoHeader {
  uint32_t version;    // VC70 (20000404)
  uint32_t signature;  // Timestamp
  uint32_t age;
  uint8_t guid[16];
};
static_assert(sizeof(PdbInfoHeader) == 28, "PdbInfoHeader size must be 28 bytes");

struct DbiHeader {
  int32_t version_signature;
  uint32_t version_header;
  uint32_t age;
  uint16_t global_symbol_stream_index;
  uint16_t build_number;
  uint16_t public_symbol_stream_index;
  uint16_t pspc_version;
  uint16_t sym_record_stream;
  uint16_t pspc_version2;
  uint32_t module_info_size;
  uint32_t seccon_size;
  uint32_t secmap_size;
  uint32_t fileinfo_size;
  uint32_t ts_map_size;
  uint32_t mfc_index;
  uint32_t dbg_header_size;
  uint32_t ec_substream_size;
  uint16_t flags;
  uint16_t machine;
  uint32_t reserved;
};
static_assert(sizeof(DbiHeader) == 64, "DbiHeader size must be 64 bytes");

struct TpiHeader {
  uint32_t version;
  uint32_t header_size;
  uint32_t type_index_begin;
  uint32_t type_index_end;
  uint32_t type_record_bytes;
  uint16_t hash_stream_index;
  uint16_t hash_aux_stream_index;
  uint32_t hash_key_size;
  uint32_t num_hash_buckets;
  int32_t hash_value_buffer_offset;
  uint32_t hash_value_buffer_length;
  int32_t index_offset_buffer_offset;
  uint32_t index_offset_buffer_length;
  int32_t hash_adj_buffer_offset;
  uint32_t hash_adj_buffer_length;
};
static_assert(sizeof(TpiHeader) == 56, "TpiHeader size must be 56 bytes");

struct CvSymbolHeader {
  uint16_t length;
  uint16_t kind;
};
static_assert(sizeof(CvSymbolHeader) == 4, "CvSymbolHeader size must be 4 bytes");

enum SymbolKind : uint16_t {
  kSymData32 = 0x110D,
  kSymLocalData32 = 0x110C,
  kSymPub32 = 0x110E,
  kSymProc32 = 0x1110,
  kSymLocalProc32 = 0x110F,
  kSymProcRef = 0x1125,
  kSymLocalProcRef = 0x1127,
  kSymInlineSite = 0x114D,
};

#pragma pack(pop)

}  // namespace pdb
}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_TYPE_PDB_H_
