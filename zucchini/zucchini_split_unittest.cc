// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "components/zucchini/zucchini_split.h"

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
#include "components/zucchini/type_elf.h"
#include "components/zucchini/zucchini_api.h"

namespace {

std::string ResolvePath(const std::string& rel_path) {
  const char* srcdir = std::getenv("TEST_SRCDIR");
  const char* workspace = std::getenv("TEST_WORKSPACE");
  std::vector<std::string> prefixes = {"", "samples/"};
  for (const auto& prefix : prefixes) {
    std::string candidate = prefix + rel_path;
    if (srcdir) {
      std::string ws = workspace ? workspace : "_main";
      std::string full_candidate = std::string(srcdir) + "/" + ws + "/" + candidate;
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

void TestNullAndInvalidParams() {
  printf("Testing null and invalid params...\n");

  uint8_t dummy = 0;
  size_t size = 0;
  uint8_t* out1 = nullptr;
  uint8_t* out2 = nullptr;

  // Split with null pointers
  assert(zucchini_split(nullptr, 0, nullptr, nullptr, nullptr, nullptr) != 0);
  assert(zucchini_split(&dummy, 1, &out1, &size, nullptr, &size) != 0);
  assert(zucchini_split(&dummy, 1, nullptr, &size, &out2, &size) != 0);
  assert(zucchini_split(&dummy, 1, &out1, nullptr, &out2, &size) != 0);
  assert(zucchini_split(&dummy, 1, &out1, &size, &out2, nullptr) != 0);

  // Merge with null pointers
  assert(zucchini_merge(nullptr, 0, nullptr, 0, nullptr, nullptr) != 0);
  assert(zucchini_merge(&dummy, 1, &dummy, 1, nullptr, &size) != 0);
  assert(zucchini_merge(&dummy, 1, &dummy, 1, &out1, nullptr) != 0);
}

void TestUnsupportedFormatFallback() {
  printf("Testing unsupported format fallback...\n");

  const uint8_t text_data[] = "This is plain text data, not a PE or ELF executable.";
  size_t text_len = sizeof(text_data);

  uint8_t* skeleton = nullptr;
  size_t skeleton_size = 0;
  uint8_t* refs = nullptr;
  size_t refs_size = 0;

  int status = zucchini_split(text_data, text_len, &skeleton, &skeleton_size, &refs, &refs_size);
  // Must return non-zero (specifically kStatusInvalidOldImage == 6) so build runner falls back
  assert(status != 0);
  assert(skeleton == nullptr);
  assert(refs == nullptr);
}

void TestSerializationAndDeserialization() {
  printf("Testing SerializeRefs and DeserializeRefs...\n");

  std::vector<zucchini::ReferenceEntry> orig_refs;
  orig_refs.push_back({10, 4, {0x11, 0x22, 0x33, 0x44}});
  orig_refs.push_back({25, 4, {0x55, 0x66, 0x77, 0x88}});
  orig_refs.push_back({1000, 8, {0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08}});

  uint8_t orig_pool_type = 1; // PE
  std::vector<uint8_t> serialized = zucchini::SerializeRefs(orig_pool_type, orig_refs);
  assert(!serialized.empty());

  uint8_t decoded_pool_type = 0;
  std::vector<zucchini::ReferenceEntry> decoded_refs;
  bool ok = zucchini::DeserializeRefs(
      zucchini::ConstBufferView(serialized.data(), serialized.size()),
      &decoded_pool_type, &decoded_refs);
  assert(ok);
  assert(decoded_pool_type == orig_pool_type);
  assert(decoded_refs.size() == orig_refs.size());
  for (size_t i = 0; i < orig_refs.size(); ++i) {
    assert(decoded_refs[i].offset == orig_refs[i].offset);
    assert(decoded_refs[i].width == orig_refs[i].width);
    assert(decoded_refs[i].raw_bytes == orig_refs[i].raw_bytes);
  }
}

void TestCorruptMetadata() {
  printf("Testing corrupt metadata handling...\n");

  // 1. Truncated magic header
  const uint8_t short_data[] = {'Z', 'R', 'E'};
  uint8_t pool = 0;
  std::vector<zucchini::ReferenceEntry> refs;
  assert(!zucchini::DeserializeRefs(zucchini::ConstBufferView(short_data, sizeof(short_data)), &pool, &refs));

  // 2. Wrong magic
  const uint8_t wrong_magic[] = {'W', 'R', 'O', 'N', 'G', '1', 0x01, 0x00};
  assert(!zucchini::DeserializeRefs(zucchini::ConstBufferView(wrong_magic, sizeof(wrong_magic)), &pool, &refs));

  // 3. Truncated raw bytes
  std::vector<zucchini::ReferenceEntry> orig_refs;
  orig_refs.push_back({10, 4, {0x11, 0x22, 0x33, 0x44}});
  std::vector<uint8_t> serialized = zucchini::SerializeRefs(1, orig_refs);
  // Truncate 2 bytes from the end
  serialized.resize(serialized.size() - 2);
  assert(!zucchini::DeserializeRefs(zucchini::ConstBufferView(serialized.data(), serialized.size()), &pool, &refs));

  // 4. Merge with offset out of bounds of skeleton
  orig_refs.clear();
  orig_refs.push_back({100, 4, {0x11, 0x22, 0x33, 0x44}});
  serialized = zucchini::SerializeRefs(1, orig_refs);
  const uint8_t small_skeleton[10] = {0};
  uint8_t* output = nullptr;
  size_t output_size = 0;
  int status = zucchini_merge(small_skeleton, sizeof(small_skeleton),
                              serialized.data(), serialized.size(),
                              &output, &output_size);
  assert(status != 0);
  assert(output == nullptr);

  // 5. Huge entry count in metadata (must gracefully fail without bad_alloc)
  const uint8_t huge_count_header[] = {
      'Z', 'R', 'E', 'F', 'S', 0x01,  // Magic
      0x01,                            // Pool type
      0xFF, 0xFF, 0xFF, 0xFF, 0x7F,    // Massive entry count (ULEB128)
      0x01, 0x04,                      // Delta, width
  };
  assert(!zucchini::DeserializeRefs(
      zucchini::ConstBufferView(huge_count_header, sizeof(huge_count_header)),
      &pool, &refs));

  // 6. Integer overflow offset
  const uint8_t overflow_offset_data[] = {
      'Z', 'R', 'E', 'F', 'S', 0x01,  // Magic
      0x01,                            // Pool type
      0x01,                            // Count: 1
      0xFF, 0xFF, 0xFF, 0xFF, 0x7F,    // Huge delta
      0x04,                            // Width: 4
      0x00, 0x00, 0x00, 0x00           // Raw
  };
  assert(!zucchini::DeserializeRefs(
      zucchini::ConstBufferView(overflow_offset_data, sizeof(overflow_offset_data)),
      &pool, &refs));
}

void TestRealBinaryRoundtrip(const std::string& file_path) {
  printf("Testing real binary roundtrip on %s...\n", file_path.c_str());

  std::vector<uint8_t> orig_data;
  if (!ReadFile(file_path, &orig_data)) {
    printf("  (File %s not accessible, skipping)\n", file_path.c_str());
    return;
  }

  uint8_t* skeleton = nullptr;
  size_t skeleton_size = 0;
  uint8_t* refs = nullptr;
  size_t refs_size = 0;

  int status = zucchini_split(orig_data.data(), orig_data.size(),
                              &skeleton, &skeleton_size, &refs, &refs_size);
  if (status != 0) {
    printf("  -> zucchini_split failed on %s with status %d (orig_size = %zu)\n",
           file_path.c_str(), status, orig_data.size());
  }
  assert(status == 0);
  assert(skeleton != nullptr);
  assert(skeleton_size == orig_data.size());
  assert(refs != nullptr);
  assert(refs_size > 0);

  printf("  Original size: %zu bytes\n", orig_data.size());
  printf("  Skeleton size: %zu bytes\n", skeleton_size);
  printf("  Refs size:     %zu bytes (%.2f%% of original)\n",
         refs_size, (double)refs_size / orig_data.size() * 100.0);

  // Reconstruct via merge
  uint8_t* merged = nullptr;
  size_t merged_size = 0;
  int merge_status = zucchini_merge(skeleton, skeleton_size,
                                    refs, refs_size,
                                    &merged, &merged_size);
  assert(merge_status == 0);
  assert(merged != nullptr);
  assert(merged_size == orig_data.size());

  // Verify 100% byte-for-byte equivalence
  assert(std::memcmp(orig_data.data(), merged, orig_data.size()) == 0);
  printf("  -> Roundtrip byte-for-byte PERFECT MATCH!\n");

  free(skeleton);
  free(refs);
  free(merged);
}

void TestElfDwarfSplitAndMerge() {
  printf("Testing ELF DWARF fine-grained debug & symtab split and merge...\n");

  std::vector<uint8_t> elf_data;
  // Build a synthetic unstripped ELF64 binary with valid DWARF and .symtab
  zucchini::elf::Elf64_Ehdr ehdr = {};
  ehdr.e_ident[zucchini::elf::EI_MAG0] = 0x7F;
  ehdr.e_ident[zucchini::elf::EI_MAG1] = 'E';
  ehdr.e_ident[zucchini::elf::EI_MAG2] = 'L';
  ehdr.e_ident[zucchini::elf::EI_MAG3] = 'F';
  ehdr.e_ident[zucchini::elf::EI_CLASS] = zucchini::elf::ELFCLASS64;
  ehdr.e_ident[zucchini::elf::EI_DATA] = 1;  // 2LSB
  ehdr.e_ident[zucchini::elf::EI_VERSION] = 1;
  ehdr.e_type = zucchini::elf::ET_DYN;
  ehdr.e_machine = zucchini::elf::EM_X86_64;
  ehdr.e_version = 1;
  ehdr.e_ehsize = sizeof(zucchini::elf::Elf64_Ehdr);
  ehdr.e_shentsize = sizeof(zucchini::elf::Elf64_Shdr);
  ehdr.e_shnum = 8;
  ehdr.e_shstrndx = 7;

  const char shstrtab[] =
      "\0.text\0.debug_abbrev\0.debug_info\0.debug_line\0.debug_str\0.symtab\0.shstrtab\0";
  const size_t shstrtab_size = sizeof(shstrtab);
  size_t off_text_name = 1;
  size_t off_debug_abbrev_name = off_text_name + strlen(".text") + 1;
  size_t off_debug_info_name = off_debug_abbrev_name + strlen(".debug_abbrev") + 1;
  size_t off_debug_line_name = off_debug_info_name + strlen(".debug_info") + 1;
  size_t off_debug_str_name = off_debug_line_name + strlen(".debug_line") + 1;
  size_t off_symtab_name = off_debug_str_name + strlen(".debug_str") + 1;
  size_t off_shstrtab_name = off_symtab_name + strlen(".symtab") + 1;

  // 1. .text section
  std::vector<uint8_t> text_bytes(256, 0x90);  // NOPs

  // 2. .debug_abbrev section:
  // Code 1: DW_TAG_subprogram (0x2E), children=0,
  //   (DW_AT_low_pc=0x11, DW_FORM_addr=0x01),
  //   (DW_AT_high_pc=0x12, DW_FORM_data4=0x06),
  //   (DW_AT_location=0x02, DW_FORM_exprloc=0x18), (0, 0)
  std::vector<uint8_t> debug_abbrev_bytes = {
      0x01,        // code 1
      0x2E,        // DW_TAG_subprogram
      0x00,        // no children
      0x11, 0x01,  // DW_AT_low_pc, DW_FORM_addr (8B address -> extracted)
      0x12, 0x06,  // DW_AT_high_pc, DW_FORM_data4 (4B size -> preserved in skeleton)
      0x02, 0x18,  // DW_AT_location, DW_FORM_exprloc (DW_OP_addr + 8B -> address extracted)
      0x00, 0x00,  // end attrs
      0x00,        // end abbrev table
  };

  // 3. .debug_info section (DWARF v4 CU):
  std::vector<uint8_t> debug_info_bytes;
  uint32_t info_unit_len = 0;
  uint16_t info_ver = 4;
  uint32_t info_abbrev_off = 0;
  uint8_t info_addr_sz = 8;
  debug_info_bytes.insert(debug_info_bytes.end(),
                          reinterpret_cast<uint8_t*>(&info_unit_len),
                          reinterpret_cast<uint8_t*>(&info_unit_len) + 4);
  debug_info_bytes.insert(debug_info_bytes.end(),
                          reinterpret_cast<uint8_t*>(&info_ver),
                          reinterpret_cast<uint8_t*>(&info_ver) + 2);
  debug_info_bytes.insert(debug_info_bytes.end(),
                          reinterpret_cast<uint8_t*>(&info_abbrev_off),
                          reinterpret_cast<uint8_t*>(&info_abbrev_off) + 4);
  debug_info_bytes.push_back(info_addr_sz);
  // DIE code 1
  debug_info_bytes.push_back(0x01);
  size_t die_low_pc_rel = debug_info_bytes.size();
  uint64_t low_pc = 0x0000000001b59680ULL;
  debug_info_bytes.insert(debug_info_bytes.end(),
                          reinterpret_cast<uint8_t*>(&low_pc),
                          reinterpret_cast<uint8_t*>(&low_pc) + 8);
  size_t die_high_pc_rel = debug_info_bytes.size();
  uint32_t high_pc_len = 0x00001234U;
  debug_info_bytes.insert(debug_info_bytes.end(),
                          reinterpret_cast<uint8_t*>(&high_pc_len),
                          reinterpret_cast<uint8_t*>(&high_pc_len) + 4);
  // DW_FORM_exprloc: length 9, DW_OP_addr (0x03), 8-byte address
  debug_info_bytes.push_back(0x09);
  debug_info_bytes.push_back(0x03);
  size_t die_expr_addr_rel = debug_info_bytes.size();
  uint64_t expr_addr = 0x0000000000195619ULL;
  debug_info_bytes.insert(debug_info_bytes.end(),
                          reinterpret_cast<uint8_t*>(&expr_addr),
                          reinterpret_cast<uint8_t*>(&expr_addr) + 8);
  info_unit_len = static_cast<uint32_t>(debug_info_bytes.size() - 4);
  std::memcpy(debug_info_bytes.data(), &info_unit_len, 4);

  // 4. .debug_line section (DWARF v4 line table with max_ops_per_inst):
  std::vector<uint8_t> debug_line_bytes;
  uint32_t line_unit_len = 0;
  uint16_t line_ver = 4;
  uint8_t line_hdr_rest[] = {
      1,    // min_inst_len
      1,    // max_ops_per_inst (DWARF v4)
      1,    // default_is_stmt
      0xfb, // line_base (-5)
      14,   // line_range
      13,   // opcode_base
      0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1, // std_op_lens[12]
      0,    // empty include_directories
      0     // empty file_names
  };
  uint32_t line_hdr_len = sizeof(line_hdr_rest);
  debug_line_bytes.insert(debug_line_bytes.end(),
                          reinterpret_cast<uint8_t*>(&line_unit_len),
                          reinterpret_cast<uint8_t*>(&line_unit_len) + 4);
  debug_line_bytes.insert(debug_line_bytes.end(),
                          reinterpret_cast<uint8_t*>(&line_ver),
                          reinterpret_cast<uint8_t*>(&line_ver) + 2);
  debug_line_bytes.insert(debug_line_bytes.end(),
                          reinterpret_cast<uint8_t*>(&line_hdr_len),
                          reinterpret_cast<uint8_t*>(&line_hdr_len) + 4);
  debug_line_bytes.insert(debug_line_bytes.end(), line_hdr_rest,
                          line_hdr_rest + sizeof(line_hdr_rest));
  // Extended opcode: 0x00, len=9, DW_LNE_set_address (0x02), 8-byte address
  debug_line_bytes.push_back(0x00);
  debug_line_bytes.push_back(0x09);
  debug_line_bytes.push_back(0x02);
  size_t line_addr_rel = debug_line_bytes.size();
  uint64_t line_addr = 0x0000000001b59680ULL;
  debug_line_bytes.insert(debug_line_bytes.end(),
                          reinterpret_cast<uint8_t*>(&line_addr),
                          reinterpret_cast<uint8_t*>(&line_addr) + 8);
  debug_line_bytes.push_back(0x02);  // DW_LNS_advance_pc
  debug_line_bytes.push_back(0x10);
  line_unit_len = static_cast<uint32_t>(debug_line_bytes.size() - 4);
  std::memcpy(debug_line_bytes.data(), &line_unit_len, 4);

  // 5. .debug_str section (pure strings -> must NOT be zeroed in skeleton)
  std::vector<uint8_t> debug_str_bytes(128, 'A');

  // 6. .symtab section: 2 Elf64_Sym entries (24 bytes each = 48 bytes)
  // Entry 0: NULL symbol (24 zero bytes)
  // Entry 1: defined symbol with st_name=5, st_info=0x12, st_shndx=1, st_value=0x1b59680, st_size=0x40
  std::vector<uint8_t> symtab_bytes(48, 0);
  uint32_t st_name = 5;
  uint8_t st_info = 0x12;
  uint16_t st_shndx = 1;
  uint64_t st_value = 0x0000000001b59680ULL;
  uint64_t st_size = 0x40ULL;
  std::memcpy(symtab_bytes.data() + 24 + 0, &st_name, 4);
  symtab_bytes[24 + 4] = st_info;
  std::memcpy(symtab_bytes.data() + 24 + 6, &st_shndx, 2);
  std::memcpy(symtab_bytes.data() + 24 + 8, &st_value, 8);
  std::memcpy(symtab_bytes.data() + 24 + 16, &st_size, 8);

  size_t cur_offset = sizeof(zucchini::elf::Elf64_Ehdr);
  size_t text_off = cur_offset; cur_offset += text_bytes.size();
  size_t debug_abbrev_off = cur_offset; cur_offset += debug_abbrev_bytes.size();
  size_t debug_info_off = cur_offset; cur_offset += debug_info_bytes.size();
  size_t debug_line_off = cur_offset; cur_offset += debug_line_bytes.size();
  size_t debug_str_off = cur_offset; cur_offset += debug_str_bytes.size();
  size_t symtab_off = cur_offset; cur_offset += symtab_bytes.size();
  size_t shstrtab_off = cur_offset; cur_offset += shstrtab_size;

  ehdr.e_shoff = cur_offset;
  size_t total_size = cur_offset + ehdr.e_shnum * sizeof(zucchini::elf::Elf64_Shdr);

  elf_data.resize(total_size, 0);
  std::memcpy(elf_data.data(), &ehdr, sizeof(ehdr));
  std::memcpy(elf_data.data() + text_off, text_bytes.data(), text_bytes.size());
  std::memcpy(elf_data.data() + debug_abbrev_off, debug_abbrev_bytes.data(), debug_abbrev_bytes.size());
  std::memcpy(elf_data.data() + debug_info_off, debug_info_bytes.data(), debug_info_bytes.size());
  std::memcpy(elf_data.data() + debug_line_off, debug_line_bytes.data(), debug_line_bytes.size());
  std::memcpy(elf_data.data() + debug_str_off, debug_str_bytes.data(), debug_str_bytes.size());
  std::memcpy(elf_data.data() + symtab_off, symtab_bytes.data(), symtab_bytes.size());
  std::memcpy(elf_data.data() + shstrtab_off, shstrtab, shstrtab_size);

  auto* shdrs = reinterpret_cast<zucchini::elf::Elf64_Shdr*>(elf_data.data() + ehdr.e_shoff);
  // 1: .text
  shdrs[1].sh_name = static_cast<zucchini::elf::Elf64_Word>(off_text_name);
  shdrs[1].sh_type = zucchini::elf::SHT_PROGBITS;
  shdrs[1].sh_flags = zucchini::elf::SHF_ALLOC | zucchini::elf::SHF_EXECINSTR;
  shdrs[1].sh_addr = 0x1000;
  shdrs[1].sh_offset = text_off;
  shdrs[1].sh_size = text_bytes.size();
  // 2: .debug_abbrev
  shdrs[2].sh_name = static_cast<zucchini::elf::Elf64_Word>(off_debug_abbrev_name);
  shdrs[2].sh_type = zucchini::elf::SHT_PROGBITS;
  shdrs[2].sh_offset = debug_abbrev_off;
  shdrs[2].sh_size = debug_abbrev_bytes.size();
  // 3: .debug_info
  shdrs[3].sh_name = static_cast<zucchini::elf::Elf64_Word>(off_debug_info_name);
  shdrs[3].sh_type = zucchini::elf::SHT_PROGBITS;
  shdrs[3].sh_offset = debug_info_off;
  shdrs[3].sh_size = debug_info_bytes.size();
  // 4: .debug_line
  shdrs[4].sh_name = static_cast<zucchini::elf::Elf64_Word>(off_debug_line_name);
  shdrs[4].sh_type = zucchini::elf::SHT_PROGBITS;
  shdrs[4].sh_offset = debug_line_off;
  shdrs[4].sh_size = debug_line_bytes.size();
  // 5: .debug_str
  shdrs[5].sh_name = static_cast<zucchini::elf::Elf64_Word>(off_debug_str_name);
  shdrs[5].sh_type = zucchini::elf::SHT_PROGBITS;
  shdrs[5].sh_offset = debug_str_off;
  shdrs[5].sh_size = debug_str_bytes.size();
  // 6: .symtab
  shdrs[6].sh_name = static_cast<zucchini::elf::Elf64_Word>(off_symtab_name);
  shdrs[6].sh_type = zucchini::elf::SHT_SYMTAB;
  shdrs[6].sh_offset = symtab_off;
  shdrs[6].sh_size = symtab_bytes.size();
  shdrs[6].sh_entsize = 24;
  // 7: .shstrtab
  shdrs[7].sh_name = static_cast<zucchini::elf::Elf64_Word>(off_shstrtab_name);
  shdrs[7].sh_type = zucchini::elf::SHT_STRTAB;
  shdrs[7].sh_offset = shstrtab_off;
  shdrs[7].sh_size = shstrtab_size;

  uint8_t* skeleton = nullptr;
  size_t skeleton_size = 0;
  uint8_t* refs = nullptr;
  size_t refs_size = 0;

  int status = zucchini_split(elf_data.data(), elf_data.size(),
                              &skeleton, &skeleton_size, &refs, &refs_size);
  assert(status == 0);
  assert(skeleton != nullptr);
  assert(skeleton_size == elf_data.size());
  assert(refs != nullptr);
  assert(refs_size > 0);

  // 1. Verify that target addresses in .debug_info, .debug_line, and .symtab are zeroed in skeleton
  for (size_t i = 0; i < 8; ++i) {
    assert(skeleton[debug_info_off + die_low_pc_rel + i] == 0);
    assert(skeleton[debug_info_off + die_expr_addr_rel + i] == 0);
    assert(skeleton[debug_line_off + line_addr_rel + i] == 0);
    assert(skeleton[symtab_off + 24 + 8 + i] == 0);
  }

  // 2. Verify that non-address DWARF structure, .debug_str, and non-value .symtab fields are preserved!
  uint32_t skel_high_pc_len = 0;
  std::memcpy(&skel_high_pc_len, skeleton + debug_info_off + die_high_pc_rel, 4);
  assert(skel_high_pc_len == high_pc_len);
  for (size_t i = debug_str_off; i < debug_str_off + debug_str_bytes.size(); ++i) {
    assert(skeleton[i] == 'A');
  }
  uint64_t skel_st_size = 0;
  std::memcpy(&skel_st_size, skeleton + symtab_off + 24 + 16, 8);
  assert(skel_st_size == st_size);

  // 3. Merge and verify 100% roundtrip match
  uint8_t* merged = nullptr;
  size_t merged_size = 0;
  int merge_status = zucchini_merge(skeleton, skeleton_size, refs, refs_size, &merged, &merged_size);
  assert(merge_status == 0);
  assert(merged != nullptr);
  assert(merged_size == elf_data.size());
  assert(std::memcmp(elf_data.data(), merged, elf_data.size()) == 0);
  printf("  -> ELF DWARF Fine-Grained Split & Merge 100%% PERFECT MATCH!\n");

  free(skeleton);
  free(refs);
  free(merged);
}

void TestZrefsV1BackwardCompatibilityAndV2Format() {
  printf("Testing ZREFS v2 SoA + byte-stream-split and v1 backward compatibility...\n");

  // 1. Verify SerializeRefs produces ZREFS\x02
  std::vector<zucchini::ReferenceEntry> entries;
  entries.push_back({16, 4, {0x10, 0x20, 0x00, 0x90}});
  entries.push_back({20, 4, {0x14, 0x20, 0x00, 0x90}});
  entries.push_back({64, 8, {0x00, 0x10, 0x40, 0x00, 0x01, 0x00, 0x00, 0x00}});
  entries.push_back({72, 8, {0x08, 0x10, 0x40, 0x00, 0x01, 0x00, 0x00, 0x00}});

  std::vector<uint8_t> v2_bytes = zucchini::SerializeRefs(2, entries);
  assert(v2_bytes.size() >= 6);
  assert(std::memcmp(v2_bytes.data(), "ZREFS\x02", 6) == 0);

  uint8_t pool_type = 0;
  std::vector<zucchini::ReferenceEntry> decoded;
  assert(zucchini::DeserializeRefs(
      zucchini::ConstBufferView(v2_bytes.data(), v2_bytes.size()),
      &pool_type, &decoded));
  assert(pool_type == 2);
  assert(decoded.size() == entries.size());
  for (size_t i = 0; i < entries.size(); ++i) {
    assert(decoded[i].offset == entries[i].offset);
    assert(decoded[i].width == entries[i].width);
    assert(decoded[i].raw_bytes == entries[i].raw_bytes);
  }

  // 2. Verify legacy ZREFS\x01 format still deserializes and merges cleanly
  const uint8_t v1_payload[] = {
      'Z', 'R', 'E', 'F', 'S', 0x01,  // V1 magic
      0x02,                            // Pool type: ELF
      0x02,                            // Entry count: 2
      0x04, 0x04,                      // Entry 0: delta=4, width=4
      0x08, 0x04,                      // Entry 1: delta=8 (offset=12), width=4
      0xAA, 0xBB, 0xCC, 0xDD,          // Entry 0 raw bytes
      0x11, 0x22, 0x33, 0x44,          // Entry 1 raw bytes
  };
  assert(zucchini::DeserializeRefs(
      zucchini::ConstBufferView(v1_payload, sizeof(v1_payload)),
      &pool_type, &decoded));
  assert(pool_type == 2);
  assert(decoded.size() == 2);
  assert(decoded[0].offset == 4 && decoded[0].width == 4);
  assert(decoded[1].offset == 12 && decoded[1].width == 4);

  std::vector<uint8_t> skel(20, 0);
  std::vector<uint8_t> merged;
  assert(zucchini::MergeBinary(
             zucchini::ConstBufferView(skel.data(), skel.size()),
             zucchini::ConstBufferView(v1_payload, sizeof(v1_payload)),
             &merged) == zucchini::status::kStatusSuccess);
  assert(merged[4] == 0xAA && merged[7] == 0xDD);
  assert(merged[12] == 0x11 && merged[15] == 0x44);

  // 3. Verify large (100,000 entries) ZREFS\x02 Global SoA round-trip and
  // per-plane contiguity when a new reference is inserted (the real-world
  // point-upgrade scenario where fixed-count block interleaving suffers a
  // domino effect across all subsequent block boundaries).
  const size_t kLargeCount = 100000;
  std::vector<zucchini::ReferenceEntry> large_old(kLargeCount);
  uint32_t cur_off = 16;
  uint32_t prng = 0x2468ACE1u;
  for (size_t i = 0; i < kLargeCount; ++i) {
    prng = prng * 1664525u + 1013904223u;
    uint32_t width = (i % 16 == 15) ? 8 : ((i % 64 == 31) ? 2 : 4);
    large_old[i].offset = cur_off;
    large_old[i].width = width;
    large_old[i].raw_bytes.resize(width);
    for (uint32_t b = 0; b < width; ++b) {
      large_old[i].raw_bytes[b] = static_cast<uint8_t>((prng >> ((b % 4) * 8)) ^ (i + b));
    }
    cur_off += 16;
  }

  std::vector<uint8_t> old_zrefs = zucchini::SerializeRefs(2, large_old);
  std::vector<zucchini::ReferenceEntry> large_decoded;
  assert(zucchini::DeserializeRefs(
      zucchini::ConstBufferView(old_zrefs.data(), old_zrefs.size()),
      &pool_type, &large_decoded));
  assert(large_decoded.size() == kLargeCount);
  for (size_t i = 0; i < kLargeCount; ++i) {
    assert(large_decoded[i].offset == large_old[i].offset);
    assert(large_decoded[i].width == large_old[i].width);
    assert(large_decoded[i].raw_bytes == large_old[i].raw_bytes);
  }

  // Insert 1 new 4-byte reference at index 500 (changing entry_count from
  // 100,000 to 100,001) and shift subsequent offsets by +16.
  // In Global SoA, the 99,500 remaining entries in the widths stream and in
  // each transposed byte plane remain contiguous and byte-for-byte identical,
  // allowing FastCDC to resynchronize at the very next chunk boundary in each plane.
  std::vector<zucchini::ReferenceEntry> large_new;
  large_new.reserve(kLargeCount + 1);
  for (size_t i = 0; i < 500; ++i) {
    large_new.push_back(large_old[i]);
  }
  large_new.push_back({large_old[500].offset, 4, large_old[499].raw_bytes});
  for (size_t i = 500; i < kLargeCount; ++i) {
    auto entry = large_old[i];
    entry.offset += 16;
    large_new.push_back(entry);
  }

  std::vector<uint8_t> new_zrefs = zucchini::SerializeRefs(2, large_new);
  assert(new_zrefs.size() == old_zrefs.size() + 6);  // +1 delta(1B) +1 width(1B) +4 plane bytes
  // Verify the trailing 8-byte planes and 2-byte other stream (over 50 KB at the end)
  // are 100% bit-for-bit identical at the tail of the stream:
  size_t common_suffix = 0;
  size_t min_len = std::min(old_zrefs.size(), new_zrefs.size());
  while (common_suffix < min_len &&
         old_zrefs[old_zrefs.size() - 1 - common_suffix] ==
             new_zrefs[new_zrefs.size() - 1 - common_suffix]) {
    ++common_suffix;
  }
  printf("  -> 100k ZREFS\\x02 Global SoA common suffix after reference insertion: %zu bytes\n",
         common_suffix);
  assert(common_suffix > 50000);
  printf("  -> ZREFS v2 & v1 compatibility tests PASSED!\n");
}

void TestAArch64AdrpLdrAndOpcodePreservingMasking() {
  printf("Testing AArch64 ADRP/ADR/LDR (literal) extraction & opcode-preserving skeleton masking...\n");

  // Build synthetic ELF64 AArch64 binary with .text and .rodata sections
  zucchini::elf::Elf64_Ehdr ehdr = {};
  ehdr.e_ident[zucchini::elf::EI_MAG0] = 0x7F;
  ehdr.e_ident[zucchini::elf::EI_MAG1] = 'E';
  ehdr.e_ident[zucchini::elf::EI_MAG2] = 'L';
  ehdr.e_ident[zucchini::elf::EI_MAG3] = 'F';
  ehdr.e_ident[zucchini::elf::EI_CLASS] = zucchini::elf::ELFCLASS64;
  ehdr.e_ident[zucchini::elf::EI_DATA] = 1;
  ehdr.e_ident[zucchini::elf::EI_VERSION] = 1;
  ehdr.e_type = zucchini::elf::ET_DYN;
  ehdr.e_machine = zucchini::elf::EM_AARCH64;
  ehdr.e_version = 1;
  ehdr.e_ehsize = sizeof(zucchini::elf::Elf64_Ehdr);
  ehdr.e_phentsize = sizeof(zucchini::elf::Elf64_Phdr);
  ehdr.e_phnum = 1;
  ehdr.e_shentsize = sizeof(zucchini::elf::Elf64_Shdr);
  ehdr.e_shnum = 4;
  ehdr.e_shstrndx = 3;

  const char shstrtab[] = "\0.text\0.rodata\0.shstrtab\0";
  const size_t shstrtab_size = sizeof(shstrtab);

  // .text at file offset 0x1000, vaddr 0x1000, size 0x1000
  // .rodata at file offset 0x2000, vaddr 0x2000, size 0x1000
  std::vector<uint8_t> elf_data(0x3400, 0);
  ehdr.e_phoff = sizeof(zucchini::elf::Elf64_Ehdr);
  ehdr.e_shoff = 0x3100;
  std::memcpy(elf_data.data(), &ehdr, sizeof(ehdr));

  auto* phdr = reinterpret_cast<zucchini::elf::Elf64_Phdr*>(elf_data.data() + ehdr.e_phoff);
  phdr->p_type = zucchini::elf::PT_LOAD;
  phdr->p_flags = 5;
  phdr->p_offset = 0;
  phdr->p_vaddr = 0;
  phdr->p_paddr = 0;
  phdr->p_filesz = 0x3000;
  phdr->p_memsz = 0x3000;
  phdr->p_align = 0x1000;

  // Encode instructions at .text (0x1000):
  // 1) 0x1000: ADRP X16, 0x2000 (+1 page => imm21 = 1 => immlo = 1, immhi = 0)
  //    base = 0x90000010, immlo(1)<<29 = 0x20000000 => 0xB0000010
  uint32_t insn_adrp = 0xB0000010u;
  // 2) 0x1004: ADR X5, 0x2004 (disp = +0x1000 = 4096 => imm21 = 4096 => immlo = 0, immhi = 1024)
  //    base = 0x10000005 | (1024 << 5) = 0x10008005
  uint32_t insn_adr = 0x10008005u;
  // 3) 0x1008: LDR X7, [PC, #0x1000] (disp = +0x1000 => imm19 = 1024 => 1024 << 5 = 0x8000)
  //    base = 0x58000007 | 0x8000 = 0x58008007
  uint32_t insn_ldr_lit = 0x58008007u;
  // 4) 0x100C: BL 0x104C (disp = +0x40 => imm26 = 16 => 0x94000010)
  uint32_t insn_bl = 0x94000010u;

  std::memcpy(elf_data.data() + 0x1000, &insn_adrp, 4);
  std::memcpy(elf_data.data() + 0x1004, &insn_adr, 4);
  std::memcpy(elf_data.data() + 0x1008, &insn_ldr_lit, 4);
  std::memcpy(elf_data.data() + 0x100C, &insn_bl, 4);

  std::memcpy(elf_data.data() + 0x3000, shstrtab, shstrtab_size);

  auto* shdrs = reinterpret_cast<zucchini::elf::Elf64_Shdr*>(elf_data.data() + ehdr.e_shoff);
  // 1: .text
  shdrs[1].sh_name = 1;
  shdrs[1].sh_type = zucchini::elf::SHT_PROGBITS;
  shdrs[1].sh_flags = zucchini::elf::SHF_ALLOC | zucchini::elf::SHF_EXECINSTR;
  shdrs[1].sh_addr = 0x1000;
  shdrs[1].sh_offset = 0x1000;
  shdrs[1].sh_size = 0x1000;
  // 2: .rodata
  shdrs[2].sh_name = 7;
  shdrs[2].sh_type = zucchini::elf::SHT_PROGBITS;
  shdrs[2].sh_flags = zucchini::elf::SHF_ALLOC;
  shdrs[2].sh_addr = 0x2000;
  shdrs[2].sh_offset = 0x2000;
  shdrs[2].sh_size = 0x1000;
  // 3: .shstrtab
  shdrs[3].sh_name = 15;
  shdrs[3].sh_type = zucchini::elf::SHT_STRTAB;
  shdrs[3].sh_offset = 0x3000;
  shdrs[3].sh_size = shstrtab_size;

  std::vector<uint8_t> skeleton;
  std::vector<uint8_t> refs;
  assert(zucchini::SplitBinary(
             zucchini::ConstBufferView(elf_data.data(), elf_data.size()),
             &skeleton, &refs) == zucchini::status::kStatusSuccess);

  // Verify opcode and register bits are preserved in skeleton while immediate bits are cleared!
  uint32_t skel_adrp = 0, skel_adr = 0, skel_ldr = 0, skel_bl = 0;
  std::memcpy(&skel_adrp, skeleton.data() + 0x1000, 4);
  std::memcpy(&skel_adr, skeleton.data() + 0x1004, 4);
  std::memcpy(&skel_ldr, skeleton.data() + 0x1008, 4);
  std::memcpy(&skel_bl, skeleton.data() + 0x100C, 4);

  assert(skel_adrp == 0x90000010u);  // ADRP X16 preserved, imm21 cleared
  assert(skel_adr == 0x10000005u);   // ADR X5 preserved, imm21 cleared
  assert(skel_ldr == 0x58000007u);   // LDR X7 preserved, imm19 cleared
  assert(skel_bl == 0x94000000u);    // BL opcode preserved, imm26 cleared

  // Verify roundtrip merge restores exact original instructions
  std::vector<uint8_t> merged;
  assert(zucchini::MergeBinary(
             zucchini::ConstBufferView(skeleton.data(), skeleton.size()),
             zucchini::ConstBufferView(refs.data(), refs.size()),
             &merged) == zucchini::status::kStatusSuccess);
  assert(merged == elf_data);
  printf("  -> AArch64 ADRP/ADR/LDR & opcode-preserving skeleton masking PASSED!\n");
}

void TestElfDynsymRelaRelrEhFrameAndDwarfStrp() {
  printf("Testing ELF .dynsym, .rela.dyn, .relr.dyn, .eh_frame, and DW_FORM_strp extraction...\n");

  zucchini::elf::Elf64_Ehdr ehdr = {};
  ehdr.e_ident[zucchini::elf::EI_MAG0] = 0x7F;
  ehdr.e_ident[zucchini::elf::EI_MAG1] = 'E';
  ehdr.e_ident[zucchini::elf::EI_MAG2] = 'L';
  ehdr.e_ident[zucchini::elf::EI_MAG3] = 'F';
  ehdr.e_ident[zucchini::elf::EI_CLASS] = zucchini::elf::ELFCLASS64;
  ehdr.e_ident[zucchini::elf::EI_DATA] = 1;
  ehdr.e_ident[zucchini::elf::EI_VERSION] = 1;
  ehdr.e_type = zucchini::elf::ET_DYN;
  ehdr.e_machine = zucchini::elf::EM_X86_64;
  ehdr.e_version = 1;
  ehdr.e_ehsize = sizeof(zucchini::elf::Elf64_Ehdr);
  ehdr.e_shentsize = sizeof(zucchini::elf::Elf64_Shdr);
  ehdr.e_shnum = 8;
  ehdr.e_shstrndx = 7;

  const char shstrtab[] =
      "\0.dynsym\0.rela.dyn\0.relr.dyn\0.eh_frame\0.debug_abbrev\0.debug_info\0.shstrtab\0";
  const size_t shstrtab_size = sizeof(shstrtab);

  // 1. .dynsym (SHF_ALLOC): 2 Elf64_Sym entries (48 bytes)
  std::vector<uint8_t> dynsym_bytes(48, 0);
  uint16_t st_shndx = 1;
  uint64_t st_value = 0x00000000002468ACULL;
  std::memcpy(dynsym_bytes.data() + 24 + 6, &st_shndx, 2);
  std::memcpy(dynsym_bytes.data() + 24 + 8, &st_value, 8);

  // 2. .rela.dyn (SHT_RELA, SHF_ALLOC): 1 Elf64_Rela entry (24 bytes)
  std::vector<uint8_t> rela_bytes(24, 0);
  uint64_t r_offset = 0x0000000000301000ULL;
  uint64_t r_info = 0x0000000100000008ULL;
  int64_t r_addend = 0x0000000000123456LL;
  std::memcpy(rela_bytes.data() + 0, &r_offset, 8);
  std::memcpy(rela_bytes.data() + 8, &r_info, 8);
  std::memcpy(rela_bytes.data() + 16, &r_addend, 8);

  // 3. .relr.dyn (SHT_RELR=19, SHF_ALLOC): 1 even base address + 1 odd bitmap
  std::vector<uint8_t> relr_bytes(16, 0);
  uint64_t relr_base = 0x0000000000402000ULL;  // even -> base address (extracted)
  uint64_t relr_bitmap = 0x0000000000000003ULL;  // odd -> bitmap (preserved!)
  std::memcpy(relr_bytes.data() + 0, &relr_base, 8);
  std::memcpy(relr_bytes.data() + 8, &relr_bitmap, 8);

  // 4. .eh_frame (SHF_ALLOC): 1 CIE (len=12, id=0, ver=1, aug="zR\0", code=1, data=0x78, ret=16, auglen=1, fde_enc=0x1b)
  //    followed by 1 FDE (len=16, id=20, initial_location=0x00112233, range=0x40)
  std::vector<uint8_t> eh_frame_bytes = {
      // CIE: length = 16
      16, 0, 0, 0,
      0, 0, 0, 0,       // CIE_id = 0
      1,                // version = 1
      'z', 'R', 0,      // augmentation = "zR"
      1,                // code_align = 1
      0x78,             // data_align = -8
      16,               // return_addr_reg = 16
      1,                // aug_data_len = 1
      0x1b,             // FDE encoding = DW_EH_PE_pcrel | DW_EH_PE_sdata4
      0, 0, 0,          // padding to 16 bytes after length
      // FDE: length = 16
      16, 0, 0, 0,
      24, 0, 0, 0,      // CIE_pointer = 24
      0x33, 0x22, 0x11, 0x00,  // initial_location (4B at offset 28 in eh_frame -> extracted)
      0x40, 0x00, 0x00, 0x00,  // address_range (4B -> preserved)
      0, 0, 0, 0,       // aug_len + nop
  };

  // 5. .debug_abbrev & .debug_info with DW_FORM_strp (0x0e) and DW_FORM_sec_offset (0x17)
  std::vector<uint8_t> abbrev_bytes = {
      0x01, 0x11, 0x00,
      0x03, 0x0e,  // DW_AT_name, DW_FORM_strp (4B -> extracted)
      0x10, 0x17,  // DW_AT_stmt_list, DW_FORM_sec_offset (4B -> extracted)
      0x00, 0x00, 0x00,
  };
  std::vector<uint8_t> info_bytes = {
      16, 0, 0, 0,  // unit_length = 16
      4, 0,         // version = 4
      0, 0, 0, 0,   // abbrev_offset = 0
      8,            // addr_size = 8
      1,            // abbrev code = 1
      0x78, 0x56, 0x34, 0x12,  // DW_FORM_strp (offset 12)
      0xEF, 0xCD, 0xAB, 0x00,  // DW_FORM_sec_offset (offset 16)
  };

  size_t cur = sizeof(zucchini::elf::Elf64_Ehdr);
  size_t dynsym_off = cur; cur += dynsym_bytes.size();
  size_t rela_off = cur; cur += rela_bytes.size();
  size_t relr_off = cur; cur += relr_bytes.size();
  size_t eh_off = cur; cur += eh_frame_bytes.size();
  size_t abbrev_off = cur; cur += abbrev_bytes.size();
  size_t info_off = cur; cur += info_bytes.size();
  size_t shstr_off = cur; cur += shstrtab_size;
  ehdr.e_shoff = cur;

  std::vector<uint8_t> elf_data(cur + 8 * sizeof(zucchini::elf::Elf64_Shdr), 0);
  std::memcpy(elf_data.data(), &ehdr, sizeof(ehdr));
  std::memcpy(elf_data.data() + dynsym_off, dynsym_bytes.data(), dynsym_bytes.size());
  std::memcpy(elf_data.data() + rela_off, rela_bytes.data(), rela_bytes.size());
  std::memcpy(elf_data.data() + relr_off, relr_bytes.data(), relr_bytes.size());
  std::memcpy(elf_data.data() + eh_off, eh_frame_bytes.data(), eh_frame_bytes.size());
  std::memcpy(elf_data.data() + abbrev_off, abbrev_bytes.data(), abbrev_bytes.size());
  std::memcpy(elf_data.data() + info_off, info_bytes.data(), info_bytes.size());
  std::memcpy(elf_data.data() + shstr_off, shstrtab, shstrtab_size);

  auto* shdrs = reinterpret_cast<zucchini::elf::Elf64_Shdr*>(elf_data.data() + ehdr.e_shoff);
  shdrs[1] = {1, zucchini::elf::SHT_DYNSYM, zucchini::elf::SHF_ALLOC, 0, dynsym_off, dynsym_bytes.size(), 0, 0, 8, 24};
  shdrs[2] = {9, zucchini::elf::SHT_RELA, zucchini::elf::SHF_ALLOC, 0, rela_off, rela_bytes.size(), 0, 0, 8, 24};
  shdrs[3] = {19, 19 /* SHT_RELR */, zucchini::elf::SHF_ALLOC, 0, relr_off, relr_bytes.size(), 0, 0, 8, 8};
  shdrs[4] = {29, zucchini::elf::SHT_PROGBITS, zucchini::elf::SHF_ALLOC, 0, eh_off, eh_frame_bytes.size(), 0, 0, 8, 0};
  shdrs[5] = {39, zucchini::elf::SHT_PROGBITS, 0, 0, abbrev_off, abbrev_bytes.size(), 0, 0, 1, 0};
  shdrs[6] = {53, zucchini::elf::SHT_PROGBITS, 0, 0, info_off, info_bytes.size(), 0, 0, 1, 0};
  shdrs[7] = {65, zucchini::elf::SHT_STRTAB, 0, 0, shstr_off, shstrtab_size, 0, 0, 1, 0};

  std::vector<uint8_t> skeleton, refs;
  assert(zucchini::SplitBinary(
             zucchini::ConstBufferView(elf_data.data(), elf_data.size()),
             &skeleton, &refs) == zucchini::status::kStatusSuccess);

  // Check .dynsym st_value zeroed
  for (size_t i = 0; i < 8; ++i) assert(skeleton[dynsym_off + 24 + 8 + i] == 0);
  // Check .rela.dyn r_offset and r_addend zeroed, r_info preserved
  for (size_t i = 0; i < 8; ++i) {
    assert(skeleton[rela_off + i] == 0);
    assert(skeleton[rela_off + 16 + i] == 0);
  }
  assert(skeleton[rela_off + 8] == 0x08);
  // Check .relr.dyn even base zeroed, odd bitmap preserved
  for (size_t i = 0; i < 8; ++i) assert(skeleton[relr_off + i] == 0);
  assert(skeleton[relr_off + 8] == 0x03);
  // Check .eh_frame FDE initial_location zeroed, address_range preserved
  for (size_t i = 0; i < 4; ++i) assert(skeleton[eh_off + 28 + i] == 0);
  assert(skeleton[eh_off + 32] == 0x40);
  // Check .debug_info DW_FORM_strp and DW_FORM_sec_offset zeroed
  for (size_t i = 0; i < 8; ++i) assert(skeleton[info_off + 12 + i] == 0);

  std::vector<uint8_t> merged;
  assert(zucchini::MergeBinary(
             zucchini::ConstBufferView(skeleton.data(), skeleton.size()),
             zucchini::ConstBufferView(refs.data(), refs.size()),
             &merged) == zucchini::status::kStatusSuccess);
  assert(merged == elf_data);
  printf("  -> ELF .dynsym/.rela.dyn/.relr.dyn/.eh_frame/DW_FORM_strp test PASSED!\n");
}

void TestElfEhFrameAbsptrAndEhFrameHdr() {
  printf("Testing ELF64 .eh_frame DW_EH_PE_absptr (0x00) and .eh_frame_hdr extraction...\n");

  zucchini::elf::Elf64_Ehdr ehdr = {};
  ehdr.e_ident[zucchini::elf::EI_MAG0] = 0x7F;
  ehdr.e_ident[zucchini::elf::EI_MAG1] = 'E';
  ehdr.e_ident[zucchini::elf::EI_MAG2] = 'L';
  ehdr.e_ident[zucchini::elf::EI_MAG3] = 'F';
  ehdr.e_ident[zucchini::elf::EI_CLASS] = zucchini::elf::ELFCLASS64;
  ehdr.e_ident[zucchini::elf::EI_DATA] = 1;
  ehdr.e_ident[zucchini::elf::EI_VERSION] = 1;
  ehdr.e_type = zucchini::elf::ET_DYN;
  ehdr.e_machine = zucchini::elf::EM_X86_64;
  ehdr.e_version = 1;
  ehdr.e_ehsize = sizeof(zucchini::elf::Elf64_Ehdr);
  ehdr.e_shentsize = sizeof(zucchini::elf::Elf64_Shdr);
  ehdr.e_shnum = 4;
  ehdr.e_shstrndx = 3;

  const char shstrtab[] = "\0.eh_frame\0.eh_frame_hdr\0.shstrtab\0";
  const size_t shstrtab_size = sizeof(shstrtab);

  // 1. .eh_frame with CIE using DW_EH_PE_absptr (0x00, no 'R' augmentation)
  //    In ELF64, default_addr_size = 8, so FDE initial_location is 8 bytes.
  std::vector<uint8_t> eh_frame_bytes = {
      // CIE: length = 12
      12, 0, 0, 0,
      0, 0, 0, 0,   // CIE_id = 0
      1,            // version = 1
      0,            // augmentation = "" (defaults to DW_EH_PE_absptr = 0x00)
      1,            // code_align = 1
      0x78,         // data_align = -8
      16,           // return_addr_reg = 16
      0, 0, 0,      // padding to 12 bytes after length
      // FDE: length = 20
      20, 0, 0, 0,
      20, 0, 0, 0,  // CIE_pointer = 20 (points back to CIE at offset 0)
      // initial_location (8 bytes at offset 24 in eh_frame -> extracted!)
      0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
      // address_range (8 bytes at offset 32 in eh_frame -> preserved!)
      0x40, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
  };

  // 2. .eh_frame_hdr:
  //    version = 1
  //    eh_frame_ptr_enc = 0x1b (DW_EH_PE_pcrel | DW_EH_PE_sdata4)
  //    fde_count_enc = 0x03 (DW_EH_PE_udata4)
  //    table_enc = 0x3b (DW_EH_PE_datarel | DW_EH_PE_sdata4)
  //    eh_frame_ptr = 0xFFFFFFC0 (4B at offset 4 -> extracted!)
  //    fde_count = 2 (4B at offset 8 -> preserved!)
  //    table[0]: init_loc = 0x00001000, fde_addr = 0x00002010 (8B at offset 12 -> extracted!)
  //    table[1]: init_loc = 0x00001200, fde_addr = 0x00002030 (8B at offset 20 -> extracted!)
  std::vector<uint8_t> eh_frame_hdr_bytes = {
      1, 0x1b, 0x03, 0x3b,
      0xC0, 0xFF, 0xFF, 0xFF,  // eh_frame_ptr (offset 4)
      0x02, 0x00, 0x00, 0x00,  // fde_count = 2 (offset 8)
      0x00, 0x10, 0x00, 0x00,  // table[0].init_loc (offset 12)
      0x10, 0x20, 0x00, 0x00,  // table[0].fde_addr (offset 16)
      0x00, 0x12, 0x00, 0x00,  // table[1].init_loc (offset 20)
      0x30, 0x20, 0x00, 0x00,  // table[1].fde_addr (offset 24)
  };

  size_t cur = sizeof(zucchini::elf::Elf64_Ehdr);
  size_t eh_off = cur; cur += eh_frame_bytes.size();
  size_t eh_hdr_off = cur; cur += eh_frame_hdr_bytes.size();
  size_t shstr_off = cur; cur += shstrtab_size;
  ehdr.e_shoff = cur;

  std::vector<uint8_t> elf_data(cur + 4 * sizeof(zucchini::elf::Elf64_Shdr), 0);
  std::memcpy(elf_data.data(), &ehdr, sizeof(ehdr));
  std::memcpy(elf_data.data() + eh_off, eh_frame_bytes.data(), eh_frame_bytes.size());
  std::memcpy(elf_data.data() + eh_hdr_off, eh_frame_hdr_bytes.data(), eh_frame_hdr_bytes.size());
  std::memcpy(elf_data.data() + shstr_off, shstrtab, shstrtab_size);

  auto* shdrs = reinterpret_cast<zucchini::elf::Elf64_Shdr*>(elf_data.data() + ehdr.e_shoff);
  shdrs[1] = {1, zucchini::elf::SHT_PROGBITS, zucchini::elf::SHF_ALLOC, 0, eh_off, eh_frame_bytes.size(), 0, 0, 8, 0};
  shdrs[2] = {11, zucchini::elf::SHT_PROGBITS, zucchini::elf::SHF_ALLOC, 0, eh_hdr_off, eh_frame_hdr_bytes.size(), 0, 0, 4, 0};
  shdrs[3] = {25, zucchini::elf::SHT_STRTAB, 0, 0, shstr_off, shstrtab_size, 0, 0, 1, 0};

  std::vector<uint8_t> skeleton, refs;
  assert(zucchini::SplitBinary(
             zucchini::ConstBufferView(elf_data.data(), elf_data.size()),
             &skeleton, &refs) == zucchini::status::kStatusSuccess);

  // Verify 8-byte DW_EH_PE_absptr FDE initial_location is zeroed in skeleton
  for (size_t i = 0; i < 8; ++i) {
    assert(skeleton[eh_off + 24 + i] == 0);
  }
  // Verify FDE address_range is preserved
  assert(skeleton[eh_off + 32] == 0x40);
  assert(skeleton[eh_off + 33] == 0x01);

  // Verify .eh_frame_hdr eh_frame_ptr (offset 4..8) and table entries (offset 12..28) are zeroed
  for (size_t i = 0; i < 4; ++i) {
    assert(skeleton[eh_hdr_off + 4 + i] == 0);
  }
  // fde_count (offset 8..12) is preserved
  assert(skeleton[eh_hdr_off + 8] == 0x02);
  for (size_t i = 0; i < 16; ++i) {
    assert(skeleton[eh_hdr_off + 12 + i] == 0);
  }

  std::vector<uint8_t> merged;
  assert(zucchini::MergeBinary(
             zucchini::ConstBufferView(skeleton.data(), skeleton.size()),
             zucchini::ConstBufferView(refs.data(), refs.size()),
             &merged) == zucchini::status::kStatusSuccess);
  assert(merged == elf_data);

  // Also test splitting from an intentionally odd-aligned (offset +1) buffer
  // and .eh_frame_hdr with ULEB128 eh_frame_ptr_enc (0x11), udata2 fde_count_enc (0x02),
  // and DW_EH_PE_datarel | DW_EH_PE_udata8 table_enc (0x34).
  std::vector<uint8_t> eh_frame_hdr_u8 = {
      1, 0x11, 0x02, 0x34,
      0x80, 0x01,  // 2-byte ULEB128 eh_frame_ptr (offset 4..6)
      0x01, 0x00,  // 2-byte udata2 fde_count = 1 (offset 6..8)
      // table[0]: 8-byte init_loc + 8-byte fde_addr (offset 8..24 -> extracted!)
      0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80,
      0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
      0, 0, 0, 0,  // pad to 28 bytes
  };
  assert(eh_frame_hdr_u8.size() == eh_frame_hdr_bytes.size());
  std::vector<uint8_t> unaligned_storage(elf_data.size() + 1, 0xAA);
  std::memcpy(unaligned_storage.data() + 1, elf_data.data(), elf_data.size());
  std::memcpy(unaligned_storage.data() + 1 + eh_hdr_off,
              eh_frame_hdr_u8.data(), eh_frame_hdr_u8.size());

  std::vector<uint8_t> skel2, refs2, merged2;
  assert(zucchini::SplitBinary(
             zucchini::ConstBufferView(unaligned_storage.data() + 1,
                                       elf_data.size()),
             &skel2, &refs2) == zucchini::status::kStatusSuccess);
  for (size_t i = 0; i < 16; ++i) {
    assert(skel2[eh_hdr_off + 8 + i] == 0);
  }
  assert(zucchini::MergeBinary(
             zucchini::ConstBufferView(skel2.data(), skel2.size()),
             zucchini::ConstBufferView(refs2.data(), refs2.size()),
             &merged2) == zucchini::status::kStatusSuccess);
  assert(std::memcmp(merged2.data(), unaligned_storage.data() + 1,
                     elf_data.size()) == 0);
  printf("  -> ELF64 .eh_frame DW_EH_PE_absptr & .eh_frame_hdr test PASSED!\n");
}

void TestCpp20BitAndSpanHelpers() {
  printf("Testing C++20 <bit> and std::span BufferView helpers...\n");

  // <bit> wrappers in algorithm.h
  assert(zucchini::CountTrailingZeroBits<uint32_t>(0U) == 32);
  assert(zucchini::CountTrailingZeroBits<uint32_t>(1U) == 0);
  assert(zucchini::CountTrailingZeroBits<uint32_t>(8U) == 3);
  assert(zucchini::CountLeadingZeroBits<uint32_t>(0U) == 32);
  assert(zucchini::CountLeadingZeroBits<uint32_t>(1U) == 31);
  assert(zucchini::PopCount<uint32_t>(0xF0F00F0FU) == 16);
  assert(!zucchini::HasSingleBit<uint32_t>(0U));
  assert(zucchini::HasSingleBit<uint32_t>(1U));
  assert(zucchini::HasSingleBit<uint32_t>(64U));
  assert(!zucchini::HasSingleBit<uint32_t>(65U));

  // AlignCeil with power-of-two and non-power-of-two
  assert(zucchini::AlignCeil<uint32_t>(0U, 8U) == 0U);
  assert(zucchini::AlignCeil<uint32_t>(1U, 8U) == 8U);
  assert(zucchini::AlignCeil<uint32_t>(8U, 8U) == 8U);
  assert(zucchini::AlignCeil<uint32_t>(9U, 8U) == 16U);
  assert(zucchini::AlignCeil<uint32_t>(10U, 11U) == 11U);
  assert(zucchini::AlignCeil<uint32_t>(12U, 11U) == 22U);

  // BufferView std::span conversion and std::bit_cast read<T>
  const uint8_t raw[8] = {0x78, 0x56, 0x34, 0x12, 0xEF, 0xCD, 0xAB, 0x89};
  std::span<const uint8_t> sp(raw, sizeof(raw));
  zucchini::ConstBufferView view(sp);
  if (view.size() != 8 || view.read<uint32_t>(0) != 0x12345678U ||
      view.read<uint32_t>(4) != 0x89ABCDEFU) {
    std::abort();
  }
  std::span<const uint8_t> back_to_span = view.to_std_span();
  if (back_to_span.data() != raw || back_to_span.size() != 8) {
    std::abort();
  }
  printf("  -> C++20 <bit> and std::span BufferView test PASSED!\n");
}

}  // namespace

int main(int argc, char* argv[]) {
  printf("=== Starting Zucchini Split & Merge Unit Tests ===\n");

  TestNullAndInvalidParams();
  TestUnsupportedFormatFallback();
  TestSerializationAndDeserialization();
  TestCorruptMetadata();
  TestElfDwarfSplitAndMerge();
  TestZrefsV1BackwardCompatibilityAndV2Format();
  TestAArch64AdrpLdrAndOpcodePreservingMasking();
  TestElfDynsymRelaRelrEhFrameAndDwarfStrp();
  TestElfEhFrameAbsptrAndEhFrameHdr();
  TestCpp20BitAndSpanHelpers();

  // Test against available PE executables and DLLs in repo
  std::vector<std::string> test_files = {
      "3.44.8/bin/cache/artifacts/engine/windows-x64/flutter_windows.dll",
      "3.44.8/bin/cache/artifacts/engine/windows-x64-profile/flutter_windows.dll",
      "3.44.8/bin/cache/artifacts/engine/windows-x64-release/flutter_windows.dll",
      "3.44.9/bin/cache/artifacts/engine/windows-x64/flutter_windows.dll",
      "3.44.9/bin/cache/artifacts/engine/windows-x64-profile/flutter_windows.dll",
      "3.44.9/bin/cache/artifacts/engine/windows-x64-release/flutter_windows.dll",
      "3.44.9/bin/cache/artifacts/engine/windows-x64/flutter_tester.exe",
      "3.44.8/bin/cache/artifacts/engine/android-arm-release/windows-x64/gen_snapshot.exe",
  };

  for (const auto& path : test_files) {
    TestRealBinaryRoundtrip(path);
  }

  // Explicit test on stripped binary fallback (stripped binaries fall back to Direct CDC):
  std::vector<std::string> fallback_files = {
      "3.44.8/bin/cache/artifacts/engine/linux-x64/flutter_tester",
      "3.44.8/bin/cache/artifacts/engine/linux-x64/libflutter_linux_gtk.so",
  };
  for (const auto& stripped_file : fallback_files) {
    std::vector<uint8_t> data;
    if (ReadFile(stripped_file, &data)) {
      uint8_t* skel = nullptr;
      size_t skel_sz = 0;
      uint8_t* refs = nullptr;
      size_t refs_sz = 0;
      int st = zucchini_split(data.data(), data.size(), &skel, &skel_sz, &refs, &refs_sz);
      // Stripped binary without section table returns kStatusInvalidOldImage (6) so ingestion falls back to Direct CDC
      printf("  Stripped binary %s correctly returned status %d for fallback\n", stripped_file.c_str(), st);
      assert(st != 0);
      assert(skel == nullptr);
      assert(refs == nullptr);
    }
  }

  printf("=== All Zucchini Split & Merge Unit Tests PASSED! ===\n");
  return 0;
}
