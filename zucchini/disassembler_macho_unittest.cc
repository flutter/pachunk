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

#include "base/functional/bind.h"
#include "components/zucchini/buffer_view.h"
#include "components/zucchini/disassembler.h"
#include "components/zucchini/disassembler_macho.h"
#include "components/zucchini/element_detection.h"
#include "components/zucchini/image_utils.h"
#include "components/zucchini/type_macho.h"
#include "components/zucchini/zucchini_api.h"
#include "components/zucchini/zucchini_apply.h"
#include "components/zucchini/zucchini_gen.h"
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

void TestFatBinaryHeaderParsing() {
  printf("Testing Mach-O Universal Fat Binary Header Parsing...\n");

  // 1. Synthetic Big-Endian 32-bit FAT binary header
  uint8_t fat32_be[] = {
      0xCA, 0xFE, 0xBA, 0xBE,  // magic: FAT_MAGIC (BE)
      0x00, 0x00, 0x00, 0x02,  // nfat_arch: 2
      // Slice 0: cputype = x86_64 (0x01000007), cpusubtype = 3, offset = 0x1000, size = 0x4000, align = 12
      0x01, 0x00, 0x00, 0x07,
      0x00, 0x00, 0x00, 0x03,
      0x00, 0x00, 0x10, 0x00,
      0x00, 0x00, 0x40, 0x00,
      0x00, 0x00, 0x00, 0x0C,
      // Slice 1: cputype = arm64 (0x0100000C), cpusubtype = 0, offset = 0x5000, size = 0x3000, align = 12
      0x01, 0x00, 0x00, 0x0C,
      0x00, 0x00, 0x00, 0x00,
      0x00, 0x00, 0x50, 0x00,
      0x00, 0x00, 0x30, 0x00,
      0x00, 0x00, 0x00, 0x0C,
  };

  // Pad to cover slice 1 end (0x5000 + 0x3000 = 0x8000)
  std::vector<uint8_t> fat_buf(fat32_be, fat32_be + sizeof(fat32_be));
  fat_buf.resize(0x8000, 0x90);

  zucchini::ConstBufferView view(fat_buf.data(), fat_buf.size());
  assert(zucchini::macho::IsFatBinary(view));

  std::vector<zucchini::macho::FatSlice> slices;
  bool ok = zucchini::macho::ParseFatHeader(view, &slices);
  assert(ok);
  assert(slices.size() == 2);
  assert(slices[0].cputype == zucchini::macho::kCpuTypeX86_64);
  assert(slices[0].offset == 0x1000);
  assert(slices[0].size == 0x4000);
  assert(slices[1].cputype == zucchini::macho::kCpuTypeArm64);
  assert(slices[1].offset == 0x5000);
  assert(slices[1].size == 0x3000);

  // 2. Corrupt FAT binary: invalid magic
  uint8_t corrupt_magic[] = {0x11, 0x22, 0x33, 0x44, 0x00, 0x00, 0x00, 0x01};
  assert(!zucchini::macho::IsFatBinary(zucchini::ConstBufferView(corrupt_magic, sizeof(corrupt_magic))));
  assert(!zucchini::macho::ParseFatHeader(zucchini::ConstBufferView(corrupt_magic, sizeof(corrupt_magic)), &slices));

  // 3. Truncated FAT binary
  uint8_t truncated_fat[] = {0xCA, 0xFE, 0xBA, 0xBE};
  assert(!zucchini::macho::ParseFatHeader(zucchini::ConstBufferView(truncated_fat, sizeof(truncated_fat)), &slices));

  // 4. Over-bound slice offset
  fat_buf.resize(0x2000); // Shrunk so slice 1 is out of bounds
  assert(!zucchini::macho::ParseFatHeader(zucchini::ConstBufferView(fat_buf.data(), fat_buf.size()), &slices));

  printf("  -> FAT header parsing tests PASSED!\n");
}

void TestMachODetectionAndDisassembler() {
  printf("Testing Mach-O 64-bit QuickDetect and Disassembler Initialization...\n");

  // Create synthetic Mach-O 64-bit header for x86_64
  zucchini::macho::mach_header_64 hdr_x64 = {};
  hdr_x64.magic = zucchini::macho::kMhMagic64;
  hdr_x64.cputype = zucchini::macho::kCpuTypeX86_64;
  hdr_x64.ncmds = 0;
  hdr_x64.sizeofcmds = 0;

  std::vector<uint8_t> x64_buf(reinterpret_cast<uint8_t*>(&hdr_x64),
                               reinterpret_cast<uint8_t*>(&hdr_x64) + sizeof(hdr_x64));
  x64_buf.resize(1024, 0);

  zucchini::ConstBufferView x64_view(x64_buf.data(), x64_buf.size());
  assert(zucchini::DisassemblerMachOX64::QuickDetect(x64_view));
  assert(!zucchini::DisassemblerMachOArm64::QuickDetect(x64_view));

  // Create synthetic Mach-O 64-bit header for arm64
  zucchini::macho::mach_header_64 hdr_arm64 = {};
  hdr_arm64.magic = zucchini::macho::kMhMagic64;
  hdr_arm64.cputype = zucchini::macho::kCpuTypeArm64;
  hdr_arm64.ncmds = 0;
  hdr_arm64.sizeofcmds = 0;

  std::vector<uint8_t> arm64_buf(reinterpret_cast<uint8_t*>(&hdr_arm64),
                                 reinterpret_cast<uint8_t*>(&hdr_arm64) + sizeof(hdr_arm64));
  arm64_buf.resize(1024, 0);

  zucchini::ConstBufferView arm64_view(arm64_buf.data(), arm64_buf.size());
  assert(zucchini::DisassemblerMachOArm64::QuickDetect(arm64_view));
  assert(!zucchini::DisassemblerMachOX64::QuickDetect(arm64_view));

  // Big-endian Mach-O 64-bit header
  uint8_t be_buf[1024] = {0};
  be_buf[0] = 0xFE; be_buf[1] = 0xED; be_buf[2] = 0xFA; be_buf[3] = 0xCF; // MH_CIGAM_64 on little-endian host
  be_buf[4] = 0x01; be_buf[5] = 0x00; be_buf[6] = 0x00; be_buf[7] = 0x07; // CPU_TYPE_X86_64 (BE)
  zucchini::ConstBufferView be_view(be_buf, sizeof(be_buf));
  assert(zucchini::DisassemblerMachOX64::QuickDetect(be_view));
  assert(!zucchini::DisassemblerMachOArm64::QuickDetect(be_view));

  // Verify element detection
  auto disasm_x64 = zucchini::MakeDisassemblerWithoutFallback(x64_view);
  assert(disasm_x64 != nullptr);
  assert(disasm_x64->GetExeType() == zucchini::kExeTypeMachOX64);

  auto disasm_arm64 = zucchini::MakeDisassemblerWithoutFallback(arm64_view);
  assert(disasm_arm64 != nullptr);
  assert(disasm_arm64->GetExeType() == zucchini::kExeTypeMachOArm64);

  // Test ElementFinder on FAT binary with multiple slices
  uint8_t fat_multi[0x6000] = {0};
  fat_multi[0] = 0xCA; fat_multi[1] = 0xFE; fat_multi[2] = 0xBA; fat_multi[3] = 0xBE;
  fat_multi[7] = 2; // nfat = 2
  // Slice 0: x86_64 at 0x1000, size 0x2000
  fat_multi[8] = 0x01; fat_multi[11] = 0x07;
  fat_multi[18] = 0x10;
  fat_multi[22] = 0x20;
  std::memcpy(fat_multi + 0x1000, &hdr_x64, sizeof(hdr_x64));
  // Slice 1: arm64 at 0x3000, size 0x2000
  fat_multi[28] = 0x01; fat_multi[31] = 0x0C;
  fat_multi[38] = 0x30;
  fat_multi[42] = 0x20;
  std::memcpy(fat_multi + 0x3000, &hdr_arm64, sizeof(hdr_arm64));

  zucchini::ConstBufferView fat_view(fat_multi, sizeof(fat_multi));
  zucchini::ElementFinder finder(fat_view, base::BindRepeating(zucchini::DetectElementFromDisassembler), 0);
  auto el0 = finder.GetNext();
  assert(el0.has_value());
  assert(el0->offset == 0x1000);
  assert(el0->exe_type == zucchini::kExeTypeMachOX64);
  auto el1 = finder.GetNext();
  assert(el1.has_value());
  assert(el1->offset == 0x3000);
  assert(el1->exe_type == zucchini::kExeTypeMachOArm64);
  auto el2 = finder.GetNext();
  assert(!el2.has_value());

  printf("  -> QuickDetect and Disassembler Initialization tests PASSED!\n");
}

void TestRealMachORoundtrip(const std::string& path) {
  printf("Testing real Mach-O / Universal Fat Binary split & merge roundtrip on: %s...\n", path.c_str());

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

  // Merge back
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
  printf("  -> 100%% BIT-EXACT MATCH!\n");

  free(skeleton);
  free(refs);
  free(merged);
}

void TestMachOPatchGenerationAndApply() {
  printf("Testing Mach-O Patch Generation and In-Process Patch Application...\n");

  const std::string old_path = "3.44.8/bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/dart";
  const std::string new_path = "3.44.9/bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/dart";

  std::vector<uint8_t> old_data, new_data;
  if (!ReadFile(old_path, &old_data) || !ReadFile(new_path, &new_data)) {
    printf("  (Files not accessible, skipping patch gen test)\n");
    return;
  }

  uint8_t* patch_data = nullptr;
  size_t patch_size = 0;
  int gen_status = zucchini_gen(old_data.data(), old_data.size(),
                                new_data.data(), new_data.size(),
                                &patch_data, &patch_size);
  assert(gen_status == 0);
  assert(patch_data != nullptr);
  assert(patch_size > 0);
  printf("  Generated Zucchini patch: %zu bytes (vs new binary %zu bytes, ratio: %.2f%%)\n",
         patch_size, new_data.size(), (double)patch_size / new_data.size() * 100.0);

  uint8_t* applied_data = nullptr;
  size_t applied_size = 0;
  int apply_status = zucchini_apply(old_data.data(), old_data.size(),
                                    patch_data, patch_size,
                                    &applied_data, &applied_size);
  assert(apply_status == 0);
  assert(applied_data != nullptr);
  assert(applied_size == new_data.size());

  assert(std::memcmp(new_data.data(), applied_data, new_data.size()) == 0);
  printf("  -> Zucchini patch applied with 100%% BIT-EXACT MATCH!\n");

  free(patch_data);
  free(applied_data);
}

void TestMachOArm64AdrpAndSymtabExtraction() {
  printf("Testing Mach-O ARM64 ADRP/LDR and LC_SYMTAB n_value extraction...\n");

  std::vector<uint8_t> macho_buf(0x4000, 0);
  zucchini::macho::mach_header_64 hdr = {};
  hdr.magic = zucchini::macho::kMhMagic64;
  hdr.cputype = zucchini::macho::kCpuTypeArm64;
  hdr.cpusubtype = 0;
  hdr.filetype = 0x06;  // MH_DYLIB
  hdr.ncmds = 2;        // LC_SEGMENT_64 + LC_SYMTAB
  hdr.sizeofcmds = sizeof(zucchini::macho::segment_command_64) +
                   2 * sizeof(zucchini::macho::section_64) +
                   sizeof(zucchini::macho::symtab_command);
  std::memcpy(macho_buf.data(), &hdr, sizeof(hdr));

  size_t cmd_off = sizeof(hdr);
  zucchini::macho::segment_command_64 seg = {};
  seg.cmd = zucchini::macho::LC_SEGMENT_64;
  seg.cmdsize = sizeof(seg) + 2 * sizeof(zucchini::macho::section_64);
  std::strncpy(seg.segname, "__TEXT", sizeof(seg.segname));
  seg.vmaddr = 0x1000;
  seg.vmsize = 0x2000;
  seg.fileoff = 0x1000;
  seg.filesize = 0x2000;
  seg.nsects = 2;
  std::memcpy(macho_buf.data() + cmd_off, &seg, sizeof(seg));
  cmd_off += sizeof(seg);

  zucchini::macho::section_64 sec_text = {};
  std::strncpy(sec_text.sectname, "__text", sizeof(sec_text.sectname));
  std::strncpy(sec_text.segname, "__TEXT", sizeof(sec_text.segname));
  sec_text.addr = 0x1000;
  sec_text.size = 0x1000;
  sec_text.offset = 0x1000;
  sec_text.flags = 0x80000000u;  // S_ATTR_PURE_INSTRUCTIONS
  std::memcpy(macho_buf.data() + cmd_off, &sec_text, sizeof(sec_text));
  cmd_off += sizeof(sec_text);

  zucchini::macho::section_64 sec_const = {};
  std::strncpy(sec_const.sectname, "__const", sizeof(sec_const.sectname));
  std::strncpy(sec_const.segname, "__TEXT", sizeof(sec_const.segname));
  sec_const.addr = 0x2000;
  sec_const.size = 0x1000;
  sec_const.offset = 0x2000;
  std::memcpy(macho_buf.data() + cmd_off, &sec_const, sizeof(sec_const));
  cmd_off += sizeof(sec_const);

  zucchini::macho::symtab_command symcmd = {};
  symcmd.cmd = zucchini::macho::LC_SYMTAB;
  symcmd.cmdsize = sizeof(symcmd);
  symcmd.symoff = 0x3000;
  symcmd.nsyms = 2;
  symcmd.stroff = 0x3100;
  symcmd.strsize = 32;
  std::memcpy(macho_buf.data() + cmd_off, &symcmd, sizeof(symcmd));

  // Add ADRP X16, 0x2000 (+1 page => 0xB0000010) at 0x1000
  uint32_t insn_adrp = 0xB0000010u;
  std::memcpy(macho_buf.data() + 0x1000, &insn_adrp, 4);

  // Add nlist_64 entries at 0x3000:
  // Entry 0: N_UNDF (n_type = 0, n_value = 0)
  // Entry 1: N_SECT (n_type = 0x0e, n_sect = 1, n_value = 0x1000)
  zucchini::macho::nlist_64 sym1 = {};
  sym1.n_strx = 1;
  sym1.n_type = 0x0e;  // N_SECT
  sym1.n_sect = 1;
  sym1.n_desc = 0;
  sym1.n_value = 0x0000000000001000ULL;
  std::memcpy(macho_buf.data() + 0x3000 + sizeof(zucchini::macho::nlist_64),
              &sym1, sizeof(sym1));

  std::vector<uint8_t> skeleton, refs;
  assert(zucchini::SplitBinary(
             zucchini::ConstBufferView(macho_buf.data(), macho_buf.size()),
             &skeleton, &refs) == zucchini::status::kStatusSuccess);

  // Verify ADRP X16 has opcode/register preserved and imm21 masked
  uint32_t skel_adrp = 0;
  std::memcpy(&skel_adrp, skeleton.data() + 0x1000, 4);
  assert(skel_adrp == 0x90000010u);

  // Verify nlist_64[1].n_value at 0x3000 + 16 + 8 is zeroed in skeleton while n_type is preserved
  assert(skeleton[0x3000 + 16 + 4] == 0x0e);
  for (size_t i = 0; i < 8; ++i) {
    assert(skeleton[0x3000 + 16 + 8 + i] == 0);
  }

  std::vector<uint8_t> merged;
  assert(zucchini::MergeBinary(
             zucchini::ConstBufferView(skeleton.data(), skeleton.size()),
             zucchini::ConstBufferView(refs.data(), refs.size()),
             &merged) == zucchini::status::kStatusSuccess);
  assert(merged == macho_buf);
  printf("  -> Mach-O ARM64 ADRP & LC_SYMTAB extraction test PASSED!\n");
}

}  // namespace

int main(int argc, char* argv[]) {
  printf("=== Starting Mach-O & Universal Fat Binary Disassembler Unit Tests ===\n");

  TestFatBinaryHeaderParsing();
  TestMachODetectionAndDisassembler();
  TestMachOArm64AdrpAndSymtabExtraction();

  // Test real Mach-O and Universal Fat Binaries in repository
  std::vector<std::string> real_test_files = {
      "3.44.8/bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64/FlutterMacOS.framework/Versions/A/FlutterMacOS",
      "3.44.9/bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64/FlutterMacOS.framework/Versions/A/FlutterMacOS",
      "3.44.8/bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/dart",
      "3.44.9/bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/dart",
      "3.44.8/bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/dartvm",
      "3.44.9/bin/cache/artifacts/engine/darwin-x64/dart-sdk/bin/dartvm",
      "3.44.8/bin/cache/artifacts/engine/darwin-x64/flutter_tester",
      "3.44.9/bin/cache/artifacts/engine/darwin-x64/flutter_tester",
      "3.44.8/bin/cache/artifacts/openssl/libssl.3.dylib",
      "3.44.8/bin/cache/artifacts/openssl/libcrypto.3.dylib",
      "3.44.8/bin/cache/artifacts/libimobiledevice/libimobiledevice-1.0.6.dylib",
  };

  for (const auto& file_path : real_test_files) {
    TestRealMachORoundtrip(file_path);
  }

  TestMachOPatchGenerationAndApply();

  printf("=== All Mach-O & Universal Fat Binary Unit Tests PASSED! ===\n");
  return 0;
}
