// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_TYPE_MACHO_H_
#define COMPONENTS_ZUCCHINI_TYPE_MACHO_H_

#include <stdint.h>

#include <vector>

#include "components/zucchini/buffer_view.h"

namespace zucchini {
namespace macho {

#pragma pack(push, 1)

constexpr uint32_t kFatMagic = 0xCAFEBABE;
constexpr uint32_t kFatCigam = 0xBEBAFECA;
constexpr uint32_t kFatMagic64 = 0xCAFEBABF;
constexpr uint32_t kFatCigam64 = 0xBFBAFECA;

constexpr uint32_t kMhMagic64 = 0xFEEDFACF;
constexpr uint32_t kMhCigam64 = 0xCFFAEDFE;
constexpr uint32_t kMhMagic = 0xFEEDFACE;
constexpr uint32_t kMhCigam = 0xCEFAEDFE;

constexpr uint32_t kCpuArchAbi64 = 0x01000000;
constexpr uint32_t kCpuTypeI386 = 7;
constexpr uint32_t kCpuTypeX86_64 = kCpuTypeI386 | kCpuArchAbi64;
constexpr uint32_t kCpuTypeArm = 12;
constexpr uint32_t kCpuTypeArm64 = kCpuTypeArm | kCpuArchAbi64;
constexpr uint32_t kCpuTypeArm64_32 = 0x02000000 | kCpuTypeArm;

constexpr uint32_t LC_SEGMENT = 0x01;
constexpr uint32_t LC_SYMTAB = 0x02;
constexpr uint32_t LC_DYSYMTAB = 0x0B;
constexpr uint32_t LC_SEGMENT_64 = 0x19;
constexpr uint32_t LC_DYLD_INFO = 0x22;
constexpr uint32_t LC_DYLD_INFO_ONLY = 0x80000022;
constexpr uint32_t LC_DYLD_CHAINED_FIXUPS = 0x80000034;
constexpr uint32_t LC_DYLD_EXPORTS_TRIE = 0x80000033;
constexpr uint32_t LC_FUNCTION_STARTS = 0x26;
constexpr uint32_t LC_DATA_IN_CODE = 0x29;

struct fat_header {
  uint32_t magic;
  uint32_t nfat_arch;
};

struct fat_arch {
  uint32_t cputype;
  uint32_t cpusubtype;
  uint32_t offset;
  uint32_t size;
  uint32_t align;
};

struct fat_arch_64 {
  uint32_t cputype;
  uint32_t cpusubtype;
  uint64_t offset;
  uint64_t size;
  uint32_t align;
  uint32_t reserved;
};

struct mach_header_64 {
  uint32_t magic;
  uint32_t cputype;
  uint32_t cpusubtype;
  uint32_t filetype;
  uint32_t ncmds;
  uint32_t sizeofcmds;
  uint32_t flags;
  uint32_t reserved;
};

struct load_command {
  uint32_t cmd;
  uint32_t cmdsize;
};

struct segment_command_64 {
  uint32_t cmd;
  uint32_t cmdsize;
  char segname[16];
  uint64_t vmaddr;
  uint64_t vmsize;
  uint64_t fileoff;
  uint64_t filesize;
  uint32_t maxprot;
  uint32_t initprot;
  uint32_t nsects;
  uint32_t flags;
};

struct section_64 {
  char sectname[16];
  char segname[16];
  uint64_t addr;
  uint64_t size;
  uint32_t offset;
  uint32_t align;
  uint32_t reloff;
  uint32_t nreloc;
  uint32_t flags;
  uint32_t reserved1;
  uint32_t reserved2;
  uint32_t reserved3;
};

struct dyld_info_command {
  uint32_t cmd;
  uint32_t cmdsize;
  uint32_t rebase_off;
  uint32_t rebase_size;
  uint32_t bind_off;
  uint32_t bind_size;
  uint32_t weak_bind_off;
  uint32_t weak_bind_size;
  uint32_t lazy_bind_off;
  uint32_t lazy_bind_size;
  uint32_t export_off;
  uint32_t export_size;
};

struct linkedit_data_command {
  uint32_t cmd;
  uint32_t cmdsize;
  uint32_t dataoff;
  uint32_t datasize;
};

struct symtab_command {
  uint32_t cmd;
  uint32_t cmdsize;
  uint32_t symoff;
  uint32_t nsyms;
  uint32_t stroff;
  uint32_t strsize;
};

struct nlist_64 {
  uint32_t n_strx;
  uint8_t n_type;
  uint8_t n_sect;
  int16_t n_desc;
  uint64_t n_value;
};

struct dysymtab_command {
  uint32_t cmd;
  uint32_t cmdsize;
  uint32_t ilocalsym;
  uint32_t nlocalsym;
  uint32_t iextdefsym;
  uint32_t nextdefsym;
  uint32_t iundefsym;
  uint32_t nundefsym;
  uint32_t tocoff;
  uint32_t ntoc;
  uint32_t modtaboff;
  uint32_t nmodtab;
  uint32_t extrefsymoff;
  uint32_t nextrefsyms;
  uint32_t indirectsymoff;
  uint32_t nindirectsyms;
  uint32_t extreloff;
  uint32_t nextrel;
  uint32_t locreloff;
  uint32_t nlocrel;
};

struct relocation_info {
  int32_t r_address;
  uint32_t r_symbolnum : 24,
           r_pcrel : 1,
           r_length : 2,
           r_extern : 1,
           r_type : 4;
};

struct dyld_chained_fixups_header {
  uint32_t fixups_version;
  uint32_t starts_offset;
  uint32_t imports_offset;
  uint32_t symbols_offset;
  uint32_t imports_count;
  uint32_t imports_format;
  uint32_t symbols_format;
};

struct dyld_chained_starts_in_image {
  uint32_t seg_count;
  uint32_t seg_info_offset[1];
};

struct dyld_chained_starts_in_segment {
  uint32_t size;
  uint16_t page_size;
  uint16_t pointer_format;
  uint64_t segment_offset;
  uint32_t max_valid_pointer;
  uint16_t page_count;
  uint16_t page_start[1];
};

constexpr uint16_t DYLD_CHAINED_PTR_START_NONE = 0xFFFF;
constexpr uint16_t DYLD_CHAINED_PTR_START_MULTI = 0x8000;

// Rebase opcodes
constexpr uint8_t REBASE_OPCODE_MASK = 0xF0;
constexpr uint8_t REBASE_IMMEDIATE_MASK = 0x0F;
constexpr uint8_t REBASE_OPCODE_DONE = 0x00;
constexpr uint8_t REBASE_OPCODE_SET_TYPE_IMM = 0x10;
constexpr uint8_t REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB = 0x20;
constexpr uint8_t REBASE_OPCODE_ADD_ADDR_ULEB = 0x30;
constexpr uint8_t REBASE_OPCODE_ADD_ADDR_IMM_SCALED = 0x40;
constexpr uint8_t REBASE_OPCODE_DO_REBASE_IMM_TIMES = 0x50;
constexpr uint8_t REBASE_OPCODE_DO_REBASE_ADD_ADDR_ULEB = 0x60;
constexpr uint8_t REBASE_OPCODE_DO_REBASE_ULEB_TIMES_SKIPPING_ULEB = 0x70;

constexpr uint8_t REBASE_TYPE_POINTER = 1;
constexpr uint8_t REBASE_TYPE_TEXT_ABSOLUTE32 = 2;
constexpr uint8_t REBASE_TYPE_TEXT_PCREL32 = 3;

#pragma pack(pop)

struct FatSlice {
  uint32_t cputype = 0;
  uint32_t cpusubtype = 0;
  uint64_t offset = 0;
  uint64_t size = 0;
  uint32_t align = 0;
};

inline uint32_t ReadBe32(const uint8_t* p) {
  return (static_cast<uint32_t>(p[0]) << 24) |
         (static_cast<uint32_t>(p[1]) << 16) |
         (static_cast<uint32_t>(p[2]) << 8)  |
         static_cast<uint32_t>(p[3]);
}

inline uint32_t ReadLe32(const uint8_t* p) {
  return static_cast<uint32_t>(p[0]) |
         (static_cast<uint32_t>(p[1]) << 8)  |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

inline uint64_t ReadBe64(const uint8_t* p) {
  return (static_cast<uint64_t>(ReadBe32(p)) << 32) | ReadBe32(p + 4);
}

inline uint64_t ReadLe64(const uint8_t* p) {
  return static_cast<uint64_t>(ReadLe32(p)) | (static_cast<uint64_t>(ReadLe32(p + 4)) << 32);
}

inline bool IsFatBinary(ConstBufferView image) {
  if (image.size() < sizeof(fat_header)) return false;
  const uint8_t* p = image.begin();
  if (p[0] == 0xCA && p[1] == 0xFE && p[2] == 0xBA && (p[3] == 0xBE || p[3] == 0xBF)) {
    return true;
  }
  if ((p[0] == 0xBE || p[0] == 0xBF) && p[1] == 0xBA && p[2] == 0xFE && p[3] == 0xCA) {
    return true;
  }
  return false;
}

inline bool ParseFatHeader(ConstBufferView image, std::vector<FatSlice>* slices) {
  if (!slices || image.size() < sizeof(fat_header)) return false;
  slices->clear();
  const uint8_t* p = image.begin();

  bool is_big_endian = false;
  bool is_64 = false;

  if (p[0] == 0xCA && p[1] == 0xFE && p[2] == 0xBA && p[3] == 0xBE) {
    is_big_endian = true;
    is_64 = false;
  } else if (p[0] == 0xCA && p[1] == 0xFE && p[2] == 0xBA && p[3] == 0xBF) {
    is_big_endian = true;
    is_64 = true;
  } else if (p[0] == 0xBE && p[1] == 0xBA && p[2] == 0xFE && p[3] == 0xCA) {
    is_big_endian = false;
    is_64 = false;
  } else if (p[0] == 0xBF && p[1] == 0xBA && p[2] == 0xFE && p[3] == 0xCA) {
    is_big_endian = false;
    is_64 = true;
  } else {
    return false;
  }

  uint32_t nfat = is_big_endian ? ReadBe32(p + 4) : ReadLe32(p + 4);
  if (nfat == 0 || nfat > 32) {
    return false;
  }

  size_t cur_offset = sizeof(fat_header);
  for (uint32_t i = 0; i < nfat; ++i) {
    FatSlice slice;
    if (is_64) {
      if (cur_offset + sizeof(fat_arch_64) > image.size()) return false;
      const uint8_t* arch_ptr = image.begin() + cur_offset;
      cur_offset += sizeof(fat_arch_64);
      if (is_big_endian) {
        slice.cputype = ReadBe32(arch_ptr);
        slice.cpusubtype = ReadBe32(arch_ptr + 4);
        slice.offset = ReadBe64(arch_ptr + 8);
        slice.size = ReadBe64(arch_ptr + 16);
        slice.align = ReadBe32(arch_ptr + 24);
      } else {
        slice.cputype = ReadLe32(arch_ptr);
        slice.cpusubtype = ReadLe32(arch_ptr + 4);
        slice.offset = ReadLe64(arch_ptr + 8);
        slice.size = ReadLe64(arch_ptr + 16);
        slice.align = ReadLe32(arch_ptr + 24);
      }
    } else {
      if (cur_offset + sizeof(fat_arch) > image.size()) return false;
      const uint8_t* arch_ptr = image.begin() + cur_offset;
      cur_offset += sizeof(fat_arch);
      if (is_big_endian) {
        slice.cputype = ReadBe32(arch_ptr);
        slice.cpusubtype = ReadBe32(arch_ptr + 4);
        slice.offset = ReadBe32(arch_ptr + 8);
        slice.size = ReadBe32(arch_ptr + 12);
        slice.align = ReadBe32(arch_ptr + 16);
      } else {
        slice.cputype = ReadLe32(arch_ptr);
        slice.cpusubtype = ReadLe32(arch_ptr + 4);
        slice.offset = ReadLe32(arch_ptr + 8);
        slice.size = ReadLe32(arch_ptr + 12);
        slice.align = ReadLe32(arch_ptr + 16);
      }
    }
    if (slice.offset + slice.size > image.size() || slice.size == 0) {
      return false;
    }
    slices->push_back(slice);
  }
  return !slices->empty();
}

}  // namespace macho
}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_TYPE_MACHO_H_
