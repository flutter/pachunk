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
#include "components/zucchini/disassembler_dwarf.h"
#include "components/zucchini/element_detection.h"
#include "components/zucchini/image_utils.h"
#include "components/zucchini/type_dwarf.h"
#include "components/zucchini/type_macho.h"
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

std::vector<uint8_t> CreateSyntheticDwarf() {
  std::vector<uint8_t> data;
  data.reserve(4096);

  // 1. Mach-O 64-bit Header
  zucchini::macho::mach_header_64 hdr = {};
  hdr.magic = zucchini::macho::kMhMagic64;
  hdr.cputype = zucchini::macho::kCpuTypeX86_64;
  hdr.cpusubtype = 3;
  hdr.filetype = 0x0A;  // MH_DSYM
  hdr.ncmds = 2;        // LC_UUID and LC_SEGMENT_64
  hdr.sizeofcmds = 24 + sizeof(zucchini::macho::segment_command_64) +
                   5 * sizeof(zucchini::macho::section_64);
  hdr.flags = 0;
  hdr.reserved = 0;

  data.insert(data.end(), reinterpret_cast<const uint8_t*>(&hdr),
              reinterpret_cast<const uint8_t*>(&hdr) + sizeof(hdr));

  // 2. LC_UUID load command (24 bytes)
  uint32_t uuid_cmd = 0x1B;
  uint32_t uuid_cmdsize = 24;
  uint8_t uuid_bytes[16] = {0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
                            0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10};
  data.insert(data.end(), reinterpret_cast<const uint8_t*>(&uuid_cmd),
              reinterpret_cast<const uint8_t*>(&uuid_cmd) + 4);
  data.insert(data.end(), reinterpret_cast<const uint8_t*>(&uuid_cmdsize),
              reinterpret_cast<const uint8_t*>(&uuid_cmdsize) + 4);
  data.insert(data.end(), uuid_bytes, uuid_bytes + 16);

  // Section offsets will be calculated
  size_t seg_cmd_pos = data.size();
  zucchini::macho::segment_command_64 seg = {};
  seg.cmd = zucchini::macho::LC_SEGMENT_64;
  seg.cmdsize = sizeof(zucchini::macho::segment_command_64) +
                5 * sizeof(zucchini::macho::section_64);
  std::strncpy(seg.segname, "__DWARF", sizeof(seg.segname));
  seg.nsects = 5;

  data.insert(data.end(), reinterpret_cast<const uint8_t*>(&seg),
              reinterpret_cast<const uint8_t*>(&seg) + sizeof(seg));

  // Reserve space for 6 section headers
  hdr.sizeofcmds = 24 + sizeof(zucchini::macho::segment_command_64) +
                   6 * sizeof(zucchini::macho::section_64);
  std::memcpy(data.data(), &hdr, sizeof(hdr));
  seg.cmdsize = sizeof(zucchini::macho::segment_command_64) +
                6 * sizeof(zucchini::macho::section_64);
  seg.nsects = 6;
  std::memcpy(data.data() + seg_cmd_pos, &seg, sizeof(seg));

  size_t sect_headers_pos = data.size();
  data.resize(data.size() + 6 * sizeof(zucchini::macho::section_64), 0x00);

  // Helper to append section payload
  auto AppendSection = [&](const char* name, const std::vector<uint8_t>& sec_data,
                           size_t sec_index) {
    size_t sec_offset = data.size();
    data.insert(data.end(), sec_data.begin(), sec_data.end());

    zucchini::macho::section_64 sec_hdr = {};
    std::strncpy(sec_hdr.sectname, name, sizeof(sec_hdr.sectname));
    std::strncpy(sec_hdr.segname, "__DWARF", sizeof(sec_hdr.segname));
    sec_hdr.addr = 0x10000 + sec_offset;
    sec_hdr.size = sec_data.size();
    sec_hdr.offset = static_cast<uint32_t>(sec_offset);

    std::memcpy(data.data() + sect_headers_pos +
                    sec_index * sizeof(zucchini::macho::section_64),
                &sec_hdr, sizeof(sec_hdr));
  };

  // Section 0: __debug_line
  std::vector<uint8_t> line_payload;
  // CU Header: unit_length (4), version (2), header_length (4), min_inst (1), is_stmt (1), line_base (1), line_range (1), opcode_base (1), std_op_lens (12)
  uint32_t line_unit_len = 45;
  uint16_t line_ver = 4;
  uint32_t line_hdr_len = 20;
  uint8_t line_min_inst = 1;
  uint8_t line_is_stmt = 1;
  int8_t line_base = -5;
  uint8_t line_range = 14;
  uint8_t line_opcode_base = 13;
  uint8_t line_std_ops[12] = {0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1};

  line_payload.insert(line_payload.end(), reinterpret_cast<uint8_t*>(&line_unit_len), reinterpret_cast<uint8_t*>(&line_unit_len) + 4);
  line_payload.insert(line_payload.end(), reinterpret_cast<uint8_t*>(&line_ver), reinterpret_cast<uint8_t*>(&line_ver) + 2);
  line_payload.insert(line_payload.end(), reinterpret_cast<uint8_t*>(&line_hdr_len), reinterpret_cast<uint8_t*>(&line_hdr_len) + 4);
  line_payload.push_back(line_min_inst);
  line_payload.push_back(line_is_stmt);
  line_payload.push_back(static_cast<uint8_t>(line_base));
  line_payload.push_back(line_range);
  line_payload.push_back(line_opcode_base);
  line_payload.insert(line_payload.end(), line_std_ops, line_std_ops + 12);
  line_payload.push_back(0); // empty include dirs
  line_payload.push_back(0); // empty file names

  // Line Program Bytecode:
  // Extended opcode 0, len 9, DW_LNE_set_address (0x02), 8-byte address (0x0000000100001234)
  line_payload.push_back(0x00);
  line_payload.push_back(0x09);
  line_payload.push_back(0x02);
  uint64_t base_pc = 0x0000000100001234ULL;
  line_payload.insert(line_payload.end(), reinterpret_cast<uint8_t*>(&base_pc), reinterpret_cast<uint8_t*>(&base_pc) + 8);
  // DW_LNS_advance_pc (2), 0x10
  line_payload.push_back(0x02);
  line_payload.push_back(0x10);
  // DW_LNS_advance_line (3), +1
  line_payload.push_back(0x03);
  line_payload.push_back(0x01);
  // Special opcode 0x14
  line_payload.push_back(0x14);

  // Update line_unit_len to exact size - 4
  line_unit_len = static_cast<uint32_t>(line_payload.size() - 4);
  std::memcpy(line_payload.data(), &line_unit_len, 4);

  AppendSection("__debug_line", line_payload, 0);

  // Section 1: __debug_abbrev
  // Code 1: DW_TAG_subprogram (0x2E), children=0,
  //   (DW_AT_low_pc, DW_FORM_addr),
  //   (DW_AT_high_pc, DW_FORM_addr),
  //   (DW_AT_name=0x03, DW_FORM_strp=0x0e),
  //   (DW_AT_stmt_list=0x10, DW_FORM_sec_offset=0x17),
  //   (DW_AT_location=0x02, DW_FORM_block1=0x0a), (0, 0)
  // Terminating 0
  std::vector<uint8_t> abbrev_payload = {
      0x01,        // code 1
      0x2E,        // DW_TAG_subprogram
      0x00,        // no children
      0x11, 0x01,  // DW_AT_low_pc, DW_FORM_addr
      0x12, 0x01,  // DW_AT_high_pc, DW_FORM_addr
      0x03, 0x0e,  // DW_AT_name, DW_FORM_strp
      0x10, 0x17,  // DW_AT_stmt_list, DW_FORM_sec_offset
      0x02, 0x0a,  // DW_AT_location, DW_FORM_block1
      0x00, 0x00,  // end attrs
      0x00,        // end abbrev table
  };
  AppendSection("__debug_abbrev", abbrev_payload, 1);

  // Section 2: __debug_info
  std::vector<uint8_t> info_payload;
  // CU Header: unit_length (4), version (2), abbrev_offset (4), address_size (1)
  uint32_t info_unit_len = 0;
  uint16_t info_ver = 4;
  uint32_t info_abbrev_off = 0;
  uint8_t info_addr_sz = 8;
  info_payload.insert(info_payload.end(), reinterpret_cast<uint8_t*>(&info_unit_len), reinterpret_cast<uint8_t*>(&info_unit_len) + 4);
  info_payload.insert(info_payload.end(), reinterpret_cast<uint8_t*>(&info_ver), reinterpret_cast<uint8_t*>(&info_ver) + 2);
  info_payload.insert(info_payload.end(), reinterpret_cast<uint8_t*>(&info_abbrev_off), reinterpret_cast<uint8_t*>(&info_abbrev_off) + 4);
  info_payload.push_back(info_addr_sz);

  // DIE: code 1, low_pc (8), high_pc (8), strp (4), sec_offset (4), block1 (1 + 9)
  info_payload.push_back(0x01);
  uint64_t low_pc = 0x0000000100002000ULL;
  uint64_t high_pc = 0x0000000100003500ULL;
  uint32_t strp_off = 0x00001234U;
  uint32_t sec_off = 0x00005678U;
  uint64_t blk_addr = 0x0000000100009ABCULL;
  info_payload.insert(info_payload.end(), reinterpret_cast<uint8_t*>(&low_pc), reinterpret_cast<uint8_t*>(&low_pc) + 8);
  info_payload.insert(info_payload.end(), reinterpret_cast<uint8_t*>(&high_pc), reinterpret_cast<uint8_t*>(&high_pc) + 8);
  info_payload.insert(info_payload.end(), reinterpret_cast<uint8_t*>(&strp_off), reinterpret_cast<uint8_t*>(&strp_off) + 4);
  info_payload.insert(info_payload.end(), reinterpret_cast<uint8_t*>(&sec_off), reinterpret_cast<uint8_t*>(&sec_off) + 4);
  info_payload.push_back(0x09);  // DW_FORM_block1 len = 9
  info_payload.push_back(0x03);  // DW_OP_addr
  info_payload.insert(info_payload.end(), reinterpret_cast<uint8_t*>(&blk_addr), reinterpret_cast<uint8_t*>(&blk_addr) + 8);

  info_unit_len = static_cast<uint32_t>(info_payload.size() - 4);
  std::memcpy(info_payload.data(), &info_unit_len, 4);
  AppendSection("__debug_info", info_payload, 2);

  // Section 3: __debug_ranges
  std::vector<uint8_t> ranges_payload;
  uint64_t r_start = 0x0000000100004000ULL;
  uint64_t r_end = 0x0000000100004800ULL;
  uint64_t r_zero1 = 0;
  uint64_t r_zero2 = 0;
  ranges_payload.insert(ranges_payload.end(), reinterpret_cast<uint8_t*>(&r_start), reinterpret_cast<uint8_t*>(&r_start) + 8);
  ranges_payload.insert(ranges_payload.end(), reinterpret_cast<uint8_t*>(&r_end), reinterpret_cast<uint8_t*>(&r_end) + 8);
  ranges_payload.insert(ranges_payload.end(), reinterpret_cast<uint8_t*>(&r_zero1), reinterpret_cast<uint8_t*>(&r_zero1) + 8);
  ranges_payload.insert(ranges_payload.end(), reinterpret_cast<uint8_t*>(&r_zero2), reinterpret_cast<uint8_t*>(&r_zero2) + 8);
  AppendSection("__debug_ranges", ranges_payload, 3);

  // Section 4: __debug_aranges
  std::vector<uint8_t> aranges_payload;
  uint32_t ar_unit_len = 0;
  uint16_t ar_ver = 2;
  uint32_t ar_info_off = 0;
  uint8_t ar_addr_sz = 8;
  uint8_t ar_seg_sz = 0;
  aranges_payload.insert(aranges_payload.end(), reinterpret_cast<uint8_t*>(&ar_unit_len), reinterpret_cast<uint8_t*>(&ar_unit_len) + 4);
  aranges_payload.insert(aranges_payload.end(), reinterpret_cast<uint8_t*>(&ar_ver), reinterpret_cast<uint8_t*>(&ar_ver) + 2);
  aranges_payload.insert(aranges_payload.end(), reinterpret_cast<uint8_t*>(&ar_info_off), reinterpret_cast<uint8_t*>(&ar_info_off) + 4);
  aranges_payload.push_back(ar_addr_sz);
  aranges_payload.push_back(ar_seg_sz);
  // Pad to 16 bytes (currently 12 bytes, so 4 pad bytes)
  aranges_payload.insert(aranges_payload.end(), 4, 0x00);
  // Tuple 1: addr 0x10000, len 0x5000
  uint64_t ar_addr = 0x0000000100010000ULL;
  uint64_t ar_len = 0x0000000000005000ULL;
  aranges_payload.insert(aranges_payload.end(), reinterpret_cast<uint8_t*>(&ar_addr), reinterpret_cast<uint8_t*>(&ar_addr) + 8);
  aranges_payload.insert(aranges_payload.end(), reinterpret_cast<uint8_t*>(&ar_len), reinterpret_cast<uint8_t*>(&ar_len) + 8);
  // Terminator: 0, 0
  aranges_payload.insert(aranges_payload.end(), 16, 0x00);

  ar_unit_len = static_cast<uint32_t>(aranges_payload.size() - 4);
  std::memcpy(aranges_payload.data(), &ar_unit_len, 4);
  AppendSection("__debug_aranges", aranges_payload, 4);

  // Section 5: __debug_loc
  std::vector<uint8_t> loc_payload;
  uint64_t loc_start = 0x0000000100006000ULL;
  uint64_t loc_end = 0x0000000100006100ULL;
  uint16_t loc_expr_len = 9;
  uint64_t loc_op_addr = 0x0000000100020000ULL;
  loc_payload.insert(loc_payload.end(), reinterpret_cast<uint8_t*>(&loc_start), reinterpret_cast<uint8_t*>(&loc_start) + 8);
  loc_payload.insert(loc_payload.end(), reinterpret_cast<uint8_t*>(&loc_end), reinterpret_cast<uint8_t*>(&loc_end) + 8);
  loc_payload.insert(loc_payload.end(), reinterpret_cast<uint8_t*>(&loc_expr_len), reinterpret_cast<uint8_t*>(&loc_expr_len) + 2);
  loc_payload.push_back(0x03);  // DW_OP_addr
  loc_payload.insert(loc_payload.end(), reinterpret_cast<uint8_t*>(&loc_op_addr), reinterpret_cast<uint8_t*>(&loc_op_addr) + 8);
  loc_payload.insert(loc_payload.end(), 16, 0x00);  // terminator
  AppendSection("__debug_loc", loc_payload, 5);

  // Update segment filesize and vmsize
  auto* seg_ptr = reinterpret_cast<zucchini::macho::segment_command_64*>(
      data.data() + seg_cmd_pos);
  seg_ptr->fileoff = static_cast<uint64_t>(sect_headers_pos + 6 * sizeof(zucchini::macho::section_64));
  seg_ptr->filesize = data.size() - seg_ptr->fileoff;
  seg_ptr->vmsize = seg_ptr->filesize;

  return data;
}

void TestSyntheticDwarfSplitMerge() {
  printf("Testing synthetic Mach-O DWARF detection, split, and merge roundtrip...\n");

  std::vector<uint8_t> dwarf_data = CreateSyntheticDwarf();
  zucchini::ConstBufferView view(dwarf_data.data(), dwarf_data.size());

  assert(zucchini::DisassemblerDwarf::QuickDetect(view));

  auto disasm = zucchini::MakeDisassemblerWithoutFallback(view);
  assert(disasm != nullptr);
  assert(disasm->GetExeType() == zucchini::kExeTypeDsym);

  uint8_t* skeleton = nullptr;
  size_t skeleton_size = 0;
  uint8_t* refs = nullptr;
  size_t refs_size = 0;

  int status = zucchini_split(dwarf_data.data(), dwarf_data.size(),
                              &skeleton, &skeleton_size, &refs, &refs_size);
  assert(status == 0);
  assert(skeleton != nullptr);
  assert(skeleton_size == dwarf_data.size());
  assert(refs != nullptr);
  assert(refs_size > 0);

  // Verify LC_UUID (offset 40) is zeroed in skeleton
  for (size_t i = 40; i < 56; ++i) {
    assert(skeleton[i] == 0x00);
  }

  // Verify __debug_aranges preserves loc_len (0x5000) in skeleton while zeroing loc_addr!
  size_t sect_headers_pos = sizeof(zucchini::macho::mach_header_64) + 24 +
                            sizeof(zucchini::macho::segment_command_64);
  const auto* ar_sec = reinterpret_cast<const zucchini::macho::section_64*>(
      dwarf_data.data() + sect_headers_pos + 4 * sizeof(zucchini::macho::section_64));
  uint64_t skel_ar_addr = 0, skel_ar_len = 0;
  std::memcpy(&skel_ar_addr, skeleton + ar_sec->offset + 16, 8);
  std::memcpy(&skel_ar_len, skeleton + ar_sec->offset + 24, 8);
  assert(skel_ar_addr == 0);
  assert(skel_ar_len == 0x5000ULL);

  // Verify __debug_loc start/end/DW_OP_addr are zeroed in skeleton while expr_len (9) and opcode (0x03) are preserved!
  const auto* loc_sec = reinterpret_cast<const zucchini::macho::section_64*>(
      dwarf_data.data() + sect_headers_pos + 5 * sizeof(zucchini::macho::section_64));
  for (size_t i = 0; i < 16; ++i) {
    assert(skeleton[loc_sec->offset + i] == 0);
  }
  assert(skeleton[loc_sec->offset + 16] == 9);
  assert(skeleton[loc_sec->offset + 18] == 0x03);
  for (size_t i = 0; i < 8; ++i) {
    assert(skeleton[loc_sec->offset + 19 + i] == 0);
  }

  // Reconstruct via merge
  uint8_t* merged = nullptr;
  size_t merged_size = 0;
  int merge_status = zucchini_merge(skeleton, skeleton_size,
                                    refs, refs_size,
                                    &merged, &merged_size);
  assert(merge_status == 0);
  assert(merged != nullptr);
  assert(merged_size == dwarf_data.size());

  // Verify 100% bit-exact match
  assert(std::memcmp(dwarf_data.data(), merged, dwarf_data.size()) == 0);
  printf("  -> Synthetic Mach-O DWARF roundtrip 100%% BIT-EXACT MATCH!\n");

  free(skeleton);
  free(refs);
  free(merged);
}

void TestCorruptDwarfHandling() {
  printf("Testing corrupted Mach-O DWARF input handling...\n");

  // 1. Truncated header
  uint8_t truncated[16] = {0};
  assert(!zucchini::DisassemblerDwarf::QuickDetect(
      zucchini::ConstBufferView(truncated, sizeof(truncated))));

  // 2. Corrupt magic
  std::vector<uint8_t> corrupt = CreateSyntheticDwarf();
  corrupt[0] = 'X';
  assert(!zucchini::DisassemblerDwarf::QuickDetect(
      zucchini::ConstBufferView(corrupt.data(), corrupt.size())));

  // 3. Out of bounds load commands
  corrupt = CreateSyntheticDwarf();
  *reinterpret_cast<uint32_t*>(corrupt.data() + 20) = 0xFFFFFFFF;  // sizeofcmds
  assert(!zucchini::DisassemblerDwarf::QuickDetect(
      zucchini::ConstBufferView(corrupt.data(), corrupt.size())));

  // 4. Overflowing 64-bit ULEB128 length (0xFFFFFFFFFFFFFFFF) in DW_FORM_block
  // (0x09) and DW_FORM_exprloc (0x18) in .debug_info (both direct and via
  // SkipAttribute).
  const uint8_t kMaxUleb128[10] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
                                   0xFF, 0xFF, 0xFF, 0xFF, 0x01};
  size_t sect_headers_pos = sizeof(zucchini::macho::mach_header_64) + 24 +
                            sizeof(zucchini::macho::segment_command_64);
  for (uint8_t form : {uint8_t{0x09}, uint8_t{0x18}}) {
    for (uint8_t attr_name : {uint8_t{0x02}, uint8_t{0x3a}}) {
      corrupt = CreateSyntheticDwarf();
      const auto* abbrev_sec =
          reinterpret_cast<const zucchini::macho::section_64*>(
              corrupt.data() + sect_headers_pos +
              1 * sizeof(zucchini::macho::section_64));
      const auto* info_sec =
          reinterpret_cast<const zucchini::macho::section_64*>(
              corrupt.data() + sect_headers_pos +
              2 * sizeof(zucchini::macho::section_64));
      corrupt[abbrev_sec->offset + 11] = attr_name;
      corrupt[abbrev_sec->offset + 12] = form;
      std::memcpy(corrupt.data() + info_sec->offset + 36, kMaxUleb128,
                  sizeof(kMaxUleb128));

      auto disasm = zucchini::Disassembler::Make<zucchini::DisassemblerDwarf>(
          zucchini::ConstBufferView(corrupt.data(), corrupt.size()));
      assert(disasm != nullptr);
      assert(disasm->GetExeType() == zucchini::kExeTypeDsym);

      uint8_t* skeleton = nullptr;
      size_t skeleton_size = 0;
      uint8_t* refs = nullptr;
      size_t refs_size = 0;
      int split_status =
          zucchini_split(corrupt.data(), corrupt.size(), &skeleton,
                         &skeleton_size, &refs, &refs_size);
      assert(split_status == 0);
      free(skeleton);
      free(refs);
    }
  }

  // 5. Stream of DW_FORM_indirect (0x16) bytes capped at 4 indirections.
  {
    corrupt = CreateSyntheticDwarf();
    const auto* abbrev_sec =
        reinterpret_cast<const zucchini::macho::section_64*>(
            corrupt.data() + sect_headers_pos +
            1 * sizeof(zucchini::macho::section_64));
    const auto* info_sec =
        reinterpret_cast<const zucchini::macho::section_64*>(
            corrupt.data() + sect_headers_pos +
            2 * sizeof(zucchini::macho::section_64));
    corrupt[abbrev_sec->offset + 12] = 0x16;  // DW_FORM_indirect
    std::memset(corrupt.data() + info_sec->offset + 36, 0x16, 10);

    auto disasm = zucchini::Disassembler::Make<zucchini::DisassemblerDwarf>(
        zucchini::ConstBufferView(corrupt.data(), corrupt.size()));
    assert(disasm != nullptr);
    assert(disasm->GetExeType() == zucchini::kExeTypeDsym);

    uint8_t* skeleton = nullptr;
    size_t skeleton_size = 0;
    uint8_t* refs = nullptr;
    size_t refs_size = 0;
    int split_status =
        zucchini_split(corrupt.data(), corrupt.size(), &skeleton,
                       &skeleton_size, &refs, &refs_size);
    assert(split_status == 0);
    free(skeleton);
    free(refs);
  }

  printf("  -> Corrupted DWARF error handling tests PASSED!\n");
}

void TestRealDsymRoundtrip(const std::string& path) {
  printf("Testing real Mach-O DWARF split & merge roundtrip on: %s...\n", path.c_str());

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
  printf("  -> 100%% BIT-EXACT MATCH on real Mach-O DWARF!\n");

  free(skeleton);
  free(refs);
  free(merged);
}

}  // namespace

int main(int argc, char* argv[]) {
  printf("=== Starting Mach-O DWARF Disassembler Unit Tests ===\n");

  TestSyntheticDwarfSplitMerge();
  TestCorruptDwarfHandling();

  std::vector<std::string> real_dsyms = {
      "3.44.8/bin/cache/artifacts/engine/darwin-x64-release/FlutterMacOS.xcframework/macos-arm64_x86_64/dSYMs/FlutterMacOS.framework.dSYM/Contents/Resources/DWARF/FlutterMacOS",
      "3.44.9/bin/cache/artifacts/engine/darwin-x64-release/FlutterMacOS.xcframework/macos-arm64_x86_64/dSYMs/FlutterMacOS.framework.dSYM/Contents/Resources/DWARF/FlutterMacOS",
  };

  for (const auto& path : real_dsyms) {
    TestRealDsymRoundtrip(path);
  }

  printf("=== All Mach-O DWARF Disassembler Unit Tests PASSED! ===\n");
  return 0;
}
