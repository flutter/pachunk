// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#undef NDEBUG
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "components/zucchini/buffer_view.h"
#include "components/zucchini/disassembler.h"
#include "components/zucchini/disassembler_pdb.h"
#include "components/zucchini/element_detection.h"
#include "components/zucchini/image_utils.h"
#include "components/zucchini/type_pdb.h"
#include "components/zucchini/zucchini_api.h"
#include "components/zucchini/zucchini_split.h"

namespace {

std::string ResolvePath(const std::string& rel_path) {
  const char* srcdir = std::getenv("TEST_SRCDIR");
  const char* workspace = std::getenv("TEST_WORKSPACE");
  std::vector<std::string> prefixes = {"", "samples/"};
  for (const auto& prefix : prefixes) {
    std::string candidate = prefix + rel_path;
    if (srcdir) {
      std::string ws = workspace ? workspace : "_main";
      std::string full_candidate =
          std::string(srcdir) + "/" + ws + "/" + candidate;
      std::ifstream test(full_candidate);
      if (test.is_open()) return full_candidate;
    }
    std::ifstream local_test(candidate);
    if (local_test.is_open()) return candidate;
  }
  return rel_path;
}

bool ReadFile(const std::string& path, std::vector<uint8_t>* buffer) {
  std::string resolved = ResolvePath(path);
  std::ifstream file(resolved, std::ios::binary | std::ios::ate);
  if (!file.is_open()) return false;
  std::streamsize size = file.tellg();
  if (size < 0) return false;
  file.seekg(0, std::ios::beg);
  buffer->resize(size);
  if (size > 0 && !file.read(reinterpret_cast<char*>(buffer->data()), size)) {
    return false;
  }
  return true;
}

std::vector<uint8_t> CreateSyntheticPdb() {
  const uint32_t kBlockSize = 4096;
  const uint32_t kNumBlocks = 16;
  std::vector<uint8_t> pdb_data(kNumBlocks * kBlockSize, 0x00);

  // 1. SuperBlock at Block 0
  auto* sb = reinterpret_cast<zucchini::pdb::SuperBlock*>(pdb_data.data());
  std::memcpy(sb->magic, zucchini::pdb::kMsfMagic, sizeof(zucchini::pdb::kMsfMagic));
  sb->block_size = kBlockSize;
  sb->free_block_map_block = 1;
  sb->num_blocks = kNumBlocks;
  sb->reserved = 0;
  sb->block_map_addr = 14;  // Block containing directory block list

  // Stream definitions:
  // Stream 0: Root stream (size 32, block 3)
  // Stream 1: PDB Info (size 48, block 4)
  // Stream 2: TPI (size 64, block 5)
  // Stream 3: DBI (size 128, block 6)
  // Stream 4: SymRecord (size 256, block 7)
  const uint32_t kNumStreams = 5;
  std::vector<uint32_t> stream_sizes = {32, 48, 64, 128, 256};
  std::vector<std::vector<uint32_t>> stream_blocks = {
      {3}, {4}, {5}, {6}, {7}};

  // 2. Stream 1 (PDB Info) at Block 4
  uint8_t* s1_ptr = pdb_data.data() + 4 * kBlockSize;
  auto* s1_hdr = reinterpret_cast<zucchini::pdb::PdbInfoHeader*>(s1_ptr);
  s1_hdr->version = zucchini::pdb::kPdbVersionVC70;
  s1_hdr->signature = 0x5ABCDEF0;
  s1_hdr->age = 1;
  for (uint8_t i = 0; i < 16; ++i) {
    s1_hdr->guid[i] = 0xA0 + i;
  }

  // 3. Stream 3 (DBI) at Block 6
  uint8_t* s3_ptr = pdb_data.data() + 6 * kBlockSize;
  auto* dbi_hdr = reinterpret_cast<zucchini::pdb::DbiHeader*>(s3_ptr);
  dbi_hdr->version_signature = -1;
  dbi_hdr->version_header = zucchini::pdb::kDbiVersionV70;
  dbi_hdr->age = 1;
  dbi_hdr->sym_record_stream = 4;
  dbi_hdr->global_symbol_stream_index = 4;
  dbi_hdr->public_symbol_stream_index = 4;

  // 4. Stream 4 (Symbol Records) at Block 7
  uint8_t* s4_ptr = pdb_data.data() + 7 * kBlockSize;
  size_t s4_off = 0;

  // Record 1: S_PUB32
  auto* pub1 = reinterpret_cast<zucchini::pdb::CvSymbolHeader*>(s4_ptr + s4_off);
  pub1->kind = zucchini::pdb::kSymPub32;
  pub1->length = 14 + 10;  // length excluding length field
  *reinterpret_cast<uint32_t*>(s4_ptr + s4_off + 4) = 0;           // flags
  *reinterpret_cast<uint32_t*>(s4_ptr + s4_off + 8) = 0x00012340;  // RVA offset
  *reinterpret_cast<uint16_t*>(s4_ptr + s4_off + 12) = 1;          // segment
  std::memcpy(s4_ptr + s4_off + 14, "_my_func\0", 9);
  s4_off += pub1->length + 2;

  // Record 2: S_GPROC32
  auto* proc1 = reinterpret_cast<zucchini::pdb::CvSymbolHeader*>(s4_ptr + s4_off);
  proc1->kind = zucchini::pdb::kSymProc32;
  proc1->length = 38 + 12;
  *reinterpret_cast<uint32_t*>(s4_ptr + s4_off + 28) = 0x1005;      // TypeIndex
  *reinterpret_cast<uint32_t*>(s4_ptr + s4_off + 32) = 0x00045670;  // RVA offset
  *reinterpret_cast<uint16_t*>(s4_ptr + s4_off + 36) = 1;           // segment
  std::memcpy(s4_ptr + s4_off + 38, "_proc_global\0", 13);
  s4_off += proc1->length + 2;

  // Record 3: S_GDATA32
  auto* data1 = reinterpret_cast<zucchini::pdb::CvSymbolHeader*>(s4_ptr + s4_off);
  data1->kind = zucchini::pdb::kSymData32;
  data1->length = 14 + 8;
  *reinterpret_cast<uint32_t*>(s4_ptr + s4_off + 4) = 0x1002;      // TypeIndex
  *reinterpret_cast<uint32_t*>(s4_ptr + s4_off + 8) = 0x00088000;  // RVA offset
  *reinterpret_cast<uint16_t*>(s4_ptr + s4_off + 12) = 2;          // segment
  std::memcpy(s4_ptr + s4_off + 14, "g_var\0", 6);
  s4_off += data1->length + 2;

  // 5. Stream Directory at Block 13
  uint8_t* dir_ptr = pdb_data.data() + 13 * kBlockSize;
  *reinterpret_cast<uint32_t*>(dir_ptr) = kNumStreams;
  size_t dir_cur = 4;
  for (uint32_t sz : stream_sizes) {
    *reinterpret_cast<uint32_t*>(dir_ptr + dir_cur) = sz;
    dir_cur += 4;
  }
  for (const auto& blks : stream_blocks) {
    for (uint32_t b : blks) {
      *reinterpret_cast<uint32_t*>(dir_ptr + dir_cur) = b;
      dir_cur += 4;
    }
  }
  sb->num_directory_bytes = static_cast<uint32_t>(dir_cur);

  // 6. Block Map at Block 14 (points to Block 13)
  uint8_t* map_ptr = pdb_data.data() + 14 * kBlockSize;
  *reinterpret_cast<uint32_t*>(map_ptr) = 13;

  return pdb_data;
}

void TestSyntheticPdbSplitMerge() {
  printf("Testing synthetic MSF 7.0 PDB detection, split, and merge roundtrip...\n");

  std::vector<uint8_t> pdb_data = CreateSyntheticPdb();
  zucchini::ConstBufferView view(pdb_data.data(), pdb_data.size());

  assert(zucchini::DisassemblerPdb::QuickDetect(view));

  auto disasm = zucchini::MakeDisassemblerWithoutFallback(view);
  assert(disasm != nullptr);
  assert(disasm->GetExeType() == zucchini::kExeTypePdb);

  uint8_t* skeleton = nullptr;
  size_t skeleton_size = 0;
  uint8_t* refs = nullptr;
  size_t refs_size = 0;

  int status = zucchini_split(pdb_data.data(), pdb_data.size(),
                              &skeleton, &skeleton_size, &refs, &refs_size);
  assert(status == 0);
  assert(skeleton != nullptr);
  assert(skeleton_size == pdb_data.size());
  assert(refs != nullptr);
  assert(refs_size > 0);

  // Verify GUID and Age in Stream 1 (Block 4) are zeroed in skeleton
  const uint8_t* s1_skel = skeleton + 4 * 4096;
  const uint8_t* guid_skel = s1_skel + 12;
  for (int i = 0; i < 16; ++i) {
    assert(guid_skel[i] == 0x00);
  }
  assert(*reinterpret_cast<const uint32_t*>(s1_skel + 8) == 0x00000000);  // Age zeroed
  assert(*reinterpret_cast<const uint32_t*>(s1_skel + 4) == 0x00000000);  // Sig zeroed

  // Reconstruct via merge
  uint8_t* merged = nullptr;
  size_t merged_size = 0;
  int merge_status = zucchini_merge(skeleton, skeleton_size,
                                    refs, refs_size,
                                    &merged, &merged_size);
  assert(merge_status == 0);
  assert(merged != nullptr);
  assert(merged_size == pdb_data.size());

  // Verify 100% bit-exact match
  assert(std::memcmp(pdb_data.data(), merged, pdb_data.size()) == 0);
  printf("  -> Synthetic PDB roundtrip 100%% BIT-EXACT MATCH!\n");

  free(skeleton);
  free(refs);
  free(merged);
}

void TestCorruptPdbHandling() {
  printf("Testing corrupted PDB input handling...\n");

  // 1. Truncated header
  uint8_t truncated[20] = {0};
  assert(!zucchini::DisassemblerPdb::QuickDetect(
      zucchini::ConstBufferView(truncated, sizeof(truncated))));

  // 2. Corrupt magic
  std::vector<uint8_t> corrupt = CreateSyntheticPdb();
  corrupt[0] = 'X';
  assert(!zucchini::DisassemblerPdb::QuickDetect(
      zucchini::ConstBufferView(corrupt.data(), corrupt.size())));

  // 3. Invalid block size
  corrupt = CreateSyntheticPdb();
  *reinterpret_cast<uint32_t*>(corrupt.data() + 32) = 300;  // Not power of 2
  assert(!zucchini::DisassemblerPdb::QuickDetect(
      zucchini::ConstBufferView(corrupt.data(), corrupt.size())));

  // 4. Out of bounds block_map_addr
  corrupt = CreateSyntheticPdb();
  *reinterpret_cast<uint32_t*>(corrupt.data() + 52) = 999999;
  auto disasm = zucchini::Disassembler::Make<zucchini::DisassemblerPdb>(
      zucchini::ConstBufferView(corrupt.data(), corrupt.size()));
  assert(disasm == nullptr);

  printf("  -> Corrupted PDB error handling tests PASSED!\n");
}

void TestRealPdbRoundtrip(const std::string& path) {
  printf("Testing real PDB split & merge roundtrip on: %s...\n", path.c_str());

  std::vector<uint8_t> orig_data;
  if (!ReadFile(path, &orig_data)) {
    printf("  (File %s not accessible, skipping)\n", path.c_str());
    return;
  }

  uint8_t* skeleton = nullptr;
  size_t skeleton_size = 0;
  uint8_t* refs = nullptr;
  size_t refs_size = 0;

  int status = zucchini_split(orig_data.data(), orig_data.size(),
                              &skeleton, &skeleton_size, &refs, &refs_size);
  if (status != 0) {
    printf("  -> zucchini_split returned status %d on %s\n", status, path.c_str());
  }
  assert(status == 0);
  assert(skeleton != nullptr);
  assert(skeleton_size == orig_data.size());
  assert(refs != nullptr);
  assert(refs_size > 0);

  printf("  Original size: %zu bytes | Skeleton: %zu bytes | Refs: %zu bytes (%.2f%%)\n",
         orig_data.size(), skeleton_size, refs_size,
         (double)refs_size / orig_data.size() * 100.0);

  // Reconstruct via merge
  uint8_t* merged = nullptr;
  size_t merged_size = 0;
  int merge_status = zucchini_merge(skeleton, skeleton_size,
                                    refs, refs_size,
                                    &merged, &merged_size);
  assert(merge_status == 0);
  assert(merged != nullptr);
  assert(merged_size == orig_data.size());

  // Verify 100% bit-exact equivalence
  assert(std::memcmp(orig_data.data(), merged, orig_data.size()) == 0);
  printf("  -> 100%% BIT-EXACT MATCH on real PDB!\n");

  free(skeleton);
  free(refs);
  free(merged);
}

void TestPdbBlockBoundaryStraddle() {
  printf("Testing PDB MSF block boundary straddle protection...\n");

  const uint32_t kBlockSize = 4096;
  std::vector<uint8_t> pdb_data = CreateSyntheticPdb();

  // Stream 4 has blocks {7, 9}, while Block 8 belongs to Stream 0 with non-zero data.
  std::fill(pdb_data.begin() + 8 * kBlockSize,
            pdb_data.begin() + 9 * kBlockSize, 0xCC);

  // Place a S_PUB32 record at the end of Block 7 (offset 4086) so its 4-byte
  // RVA offset at +8 starts at block_offset = 4094 (straddling 4096 boundary).
  uint8_t* s4_b0 = pdb_data.data() + 7 * kBlockSize;
  uint8_t* s4_b1 = pdb_data.data() + 9 * kBlockSize;
  std::memset(s4_b0, 0, kBlockSize);
  // Pad with a dummy record of length 4084 (total 4086 bytes: 0..4085)
  *reinterpret_cast<uint16_t*>(s4_b0) = 4084;
  *reinterpret_cast<uint16_t*>(s4_b0 + 2) = 0x0006;  // S_SKIP

  // At offset 4086: S_PUB32 (rec_len = 24, spans into Stream 4's second block at Block 9)
  *reinterpret_cast<uint16_t*>(s4_b0 + 4086) = 22;
  *reinterpret_cast<uint16_t*>(s4_b0 + 4088) = zucchini::pdb::kSymPub32;
  *reinterpret_cast<uint32_t*>(s4_b0 + 4090) = 0;
  // RVA offset (4 bytes) straddles block 7 [4094..4095] and block 9 [0..1]
  s4_b0[4094] = 0x78;
  s4_b0[4095] = 0x56;
  s4_b1[0] = 0x34;
  s4_b1[1] = 0x12;

  // Update Stream Directory at Block 13 so Stream 4 has size 4110 and blocks {7, 9}
  auto* sb = reinterpret_cast<zucchini::pdb::SuperBlock*>(pdb_data.data());
  uint8_t* dir_ptr = pdb_data.data() + 13 * kBlockSize;
  *reinterpret_cast<uint32_t*>(dir_ptr) = 5;
  std::vector<uint32_t> stream_sizes = {32, 48, 64, 128, 4110};
  std::vector<std::vector<uint32_t>> stream_blocks = {
      {3}, {4}, {5}, {6}, {7, 9}};
  size_t dir_cur = 4;
  for (uint32_t sz : stream_sizes) {
    *reinterpret_cast<uint32_t*>(dir_ptr + dir_cur) = sz;
    dir_cur += 4;
  }
  for (const auto& blks : stream_blocks) {
    for (uint32_t b : blks) {
      *reinterpret_cast<uint32_t*>(dir_ptr + dir_cur) = b;
      dir_cur += 4;
    }
  }
  sb->num_directory_bytes = static_cast<uint32_t>(dir_cur);

  uint8_t* skeleton = nullptr;
  size_t skeleton_size = 0;
  uint8_t* refs = nullptr;
  size_t refs_size = 0;
  int status = zucchini_split(pdb_data.data(), pdb_data.size(),
                              &skeleton, &skeleton_size, &refs, &refs_size);
  assert(status == 0);
  // Block 8 (unrelated stream immediately following Block 7) must remain 0xCC!
  assert(skeleton[8 * kBlockSize] == 0xCC);
  assert(skeleton[8 * kBlockSize + 1] == 0xCC);

  free(skeleton);
  free(refs);
  printf("  -> PDB MSF block boundary straddle protection PASSED!\n");
}

}  // namespace

int main(int argc, char* argv[]) {
  printf("=== Starting PDB (MSF 7.0) Disassembler Unit Tests ===\n");

  TestSyntheticPdbSplitMerge();
  TestCorruptPdbHandling();
  TestPdbBlockBoundaryStraddle();

  std::vector<std::string> real_pdbs = {
      "3.44.8/bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb",
      "3.44.8/bin/cache/artifacts/engine/windows-x64-profile/flutter_windows.dll.pdb",
      "3.44.8/bin/cache/artifacts/engine/windows-x64-release/flutter_windows.dll.pdb",
      "3.44.9/bin/cache/artifacts/engine/windows-x64/flutter_windows.dll.pdb",
      "3.44.9/bin/cache/artifacts/engine/windows-x64-profile/flutter_windows.dll.pdb",
      "3.44.9/bin/cache/artifacts/engine/windows-x64-release/flutter_windows.dll.pdb",
  };

  for (const auto& path : real_pdbs) {
    TestRealPdbRoundtrip(path);
  }

  printf("=== All PDB Disassembler Unit Tests PASSED! ===\n");
  return 0;
}
