// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "components/zucchini/reloc_macho.h"

#include <algorithm>
#include <cstring>

namespace zucchini {

namespace {

uint64_t ReadUleb128Helper(const uint8_t** ptr, const uint8_t* end) {
  uint64_t result = 0;
  int shift = 0;
  while (*ptr < end) {
    uint8_t byte = **ptr;
    (*ptr)++;
    result |= static_cast<uint64_t>(byte & 0x7F) << shift;
    if ((byte & 0x80) == 0) {
      return result;
    }
    shift += 7;
    if (shift >= 64) {
      return 0;
    }
  }
  return 0;
}

}  // namespace

/******** RelocReaderMachO ********/

RelocReaderMachO::RelocReaderMachO(ConstBufferView image,
                                   offset_t lo,
                                   offset_t hi,
                                   const std::deque<offset_t>& locations,
                                   const AddressTranslator& translator,
                                   uint64_t base_vmaddr,
                                   bool is_chained_fixup)
    : image_(image),
      hi_(hi),
      target_rva_to_offset_(translator),
      base_vmaddr_(base_vmaddr),
      is_chained_fixup_(is_chained_fixup) {
  cur_it_ = std::lower_bound(locations.begin(), locations.end(), lo);
  end_it_ = std::lower_bound(locations.begin(), locations.end(), hi_);
}

RelocReaderMachO::~RelocReaderMachO() = default;

std::optional<Reference> RelocReaderMachO::GetNext() {
  while (cur_it_ != end_it_) {
    offset_t location = *cur_it_++;
    if (location + sizeof(uint64_t) > image_.size() || location + sizeof(uint64_t) > hi_) {
      continue;
    }

    uint64_t val = image_.read<uint64_t>(location);
    rva_t target_rva = kInvalidRva;

    if (is_chained_fixup_) {
      // Dyld chained fixup: bit 63 indicates bind (1) or rebase (0)
      bool is_bind = (val >> 63) & 1;
      if (is_bind) {
        continue;
      }
      uint64_t target_val = val & 0xFFFFFFFFFULL;
      uint64_t high8 = (val >> 36) & 0xFF;
      uint64_t target_addr = (high8 << 56) | target_val;
      if (target_addr >= base_vmaddr_) {
        target_rva = static_cast<rva_t>(target_addr - base_vmaddr_);
      } else {
        target_rva = static_cast<rva_t>(target_addr);
      }
    } else {
      if (val >= base_vmaddr_) {
        target_rva = static_cast<rva_t>(val - base_vmaddr_);
      } else {
        target_rva = static_cast<rva_t>(val);
      }
    }

    if (target_rva == kInvalidRva) {
      continue;
    }

    offset_t target = target_rva_to_offset_.Convert(target_rva);
    if (target == kInvalidOffset || target >= image_.size()) {
      continue;
    }

    return Reference{location, target};
  }
  return std::nullopt;
}

/******** RelocWriterMachO ********/

RelocWriterMachO::RelocWriterMachO(MutableBufferView image,
                                   const AddressTranslator& translator,
                                   uint64_t base_vmaddr,
                                   bool is_chained_fixup)
    : image_(image),
      target_offset_to_rva_(translator),
      base_vmaddr_(base_vmaddr),
      is_chained_fixup_(is_chained_fixup) {}

RelocWriterMachO::~RelocWriterMachO() = default;

void RelocWriterMachO::PutNext(Reference ref) {
  if (ref.location + sizeof(uint64_t) > image_.size()) {
    return;
  }

  rva_t target_rva = target_offset_to_rva_.Convert(ref.target);
  if (target_rva == kInvalidRva) {
    return;
  }

  uint64_t target_addr = base_vmaddr_ + target_rva;

  if (is_chained_fixup_) {
    uint64_t val = image_.read<uint64_t>(ref.location);
    uint64_t target_bits = target_addr & 0xFFFFFFFFFULL;
    uint64_t high8 = (target_addr >> 56) & 0xFF;
    val = (val & 0xFFFFF00000000000ULL) | (high8 << 36) | target_bits;
    image_.write<uint64_t>(ref.location, val);
  } else {
    image_.write<uint64_t>(ref.location, target_addr);
  }
}

/******** Parsing Helper Functions ********/

bool ParseDyldRebaseInfo(ConstBufferView image,
                         offset_t rebase_off,
                         offset_t rebase_size,
                         const std::vector<macho::segment_command_64>& segments,
                         std::deque<offset_t>* out_locations) {
  if (rebase_off + rebase_size > image.size() || rebase_size == 0) {
    return false;
  }

  const uint8_t* ptr = image.begin() + rebase_off;
  const uint8_t* end = ptr + rebase_size;

  size_t seg_index = 0;
  uint64_t seg_offset = 0;
  constexpr uint32_t kPointerSize = 8;

  while (ptr < end) {
    uint8_t byte = *ptr++;
    uint8_t opcode = byte & macho::REBASE_OPCODE_MASK;
    uint8_t immediate = byte & macho::REBASE_IMMEDIATE_MASK;

    if (opcode == macho::REBASE_OPCODE_DONE) {
      break;
    }

    switch (opcode) {
      case macho::REBASE_OPCODE_SET_TYPE_IMM:
        break;
      case macho::REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB: {
        seg_index = immediate;
        seg_offset = ReadUleb128Helper(&ptr, end);
        break;
      }
      case macho::REBASE_OPCODE_ADD_ADDR_ULEB: {
        seg_offset += ReadUleb128Helper(&ptr, end);
        break;
      }
      case macho::REBASE_OPCODE_ADD_ADDR_IMM_SCALED: {
        seg_offset += immediate * kPointerSize;
        break;
      }
      case macho::REBASE_OPCODE_DO_REBASE_IMM_TIMES: {
        if (seg_index < segments.size()) {
          uint64_t seg_fileoff = segments[seg_index].fileoff;
          for (uint32_t i = 0; i < immediate; ++i) {
            uint64_t loc = seg_fileoff + seg_offset;
            if (loc + kPointerSize <= image.size()) {
              out_locations->push_back(static_cast<offset_t>(loc));
            }
            seg_offset += kPointerSize;
          }
        }
        break;
      }
      case macho::REBASE_OPCODE_DO_REBASE_ADD_ADDR_ULEB: {
        if (seg_index < segments.size()) {
          uint64_t loc = segments[seg_index].fileoff + seg_offset;
          if (loc + kPointerSize <= image.size()) {
            out_locations->push_back(static_cast<offset_t>(loc));
          }
          seg_offset += kPointerSize + ReadUleb128Helper(&ptr, end);
        }
        break;
      }
      case macho::REBASE_OPCODE_DO_REBASE_ULEB_TIMES_SKIPPING_ULEB: {
        uint64_t count = ReadUleb128Helper(&ptr, end);
        uint64_t skip = ReadUleb128Helper(&ptr, end);
        if (seg_index < segments.size()) {
          uint64_t seg_fileoff = segments[seg_index].fileoff;
          for (uint64_t i = 0; i < count; ++i) {
            uint64_t loc = seg_fileoff + seg_offset;
            if (loc + kPointerSize <= image.size()) {
              out_locations->push_back(static_cast<offset_t>(loc));
            }
            seg_offset += kPointerSize + skip;
          }
        }
        break;
      }
      default:
        break;
    }
  }

  return !out_locations->empty();
}

bool ParseDyldChainedFixups(ConstBufferView image,
                            offset_t fixup_off,
                            offset_t fixup_size,
                            const std::vector<macho::segment_command_64>& segments,
                            std::deque<offset_t>* out_locations) {
  if (fixup_off + fixup_size > image.size() || fixup_size < sizeof(macho::dyld_chained_fixups_header)) {
    return false;
  }

  auto header = image.read<macho::dyld_chained_fixups_header>(fixup_off);
  if (header.starts_offset >= fixup_size) {
    return false;
  }

  offset_t starts_pos = fixup_off + header.starts_offset;
  if (starts_pos + sizeof(uint32_t) > image.size()) {
    return false;
  }

  uint32_t seg_count = image.read<uint32_t>(starts_pos);
  if (seg_count > segments.size() || seg_count > 64) {
    seg_count = static_cast<uint32_t>(std::min<size_t>(segments.size(), 64));
  }

  for (uint32_t i = 0; i < seg_count; ++i) {
    offset_t info_off_pos = starts_pos + sizeof(uint32_t) + i * sizeof(uint32_t);
    if (info_off_pos + sizeof(uint32_t) > image.size()) break;

    uint32_t seg_info_offset = image.read<uint32_t>(info_off_pos);
    if (seg_info_offset == 0) continue;

    offset_t seg_pos = starts_pos + seg_info_offset;
    if (seg_pos + sizeof(macho::dyld_chained_starts_in_segment) > image.size()) continue;

    auto seg_info = image.read<macho::dyld_chained_starts_in_segment>(seg_pos);
    uint32_t page_size = seg_info.page_size;
    if (page_size == 0 || page_size > 0x10000) {
      page_size = 4096;
    }

    uint16_t page_count = seg_info.page_count;
    offset_t page_starts_pos = seg_pos + offsetof(macho::dyld_chained_starts_in_segment, page_start);

    for (uint16_t p = 0; p < page_count; ++p) {
      offset_t p_pos = page_starts_pos + p * sizeof(uint16_t);
      if (p_pos + sizeof(uint16_t) > image.size()) break;

      uint16_t page_start = image.read<uint16_t>(p_pos);
      if (page_start == macho::DYLD_CHAINED_PTR_START_NONE) continue;
      if ((page_start & macho::DYLD_CHAINED_PTR_START_MULTI) != 0) continue;

      uint64_t chain_loc = seg_info.segment_offset + (static_cast<uint64_t>(p) * page_size) + page_start;
      size_t max_chain_depth = 65536;

      while (chain_loc + sizeof(uint64_t) <= image.size() && max_chain_depth-- > 0) {
        out_locations->push_back(static_cast<offset_t>(chain_loc));
        uint64_t val = image.read<uint64_t>(static_cast<offset_t>(chain_loc));
        uint64_t next_stride = (val >> 51) & 0xFFF;
        if (next_stride == 0) {
          break;
        }
        chain_loc += next_stride * 4;
      }
    }
  }

  return !out_locations->empty();
}

bool ParseSectionRelocations(ConstBufferView image,
                             const std::vector<macho::section_64>& sections,
                             std::deque<offset_t>* out_locations) {
  for (const auto& sect : sections) {
    if (sect.nreloc == 0 || sect.reloff == 0) continue;
    if (sect.reloff + sect.nreloc * sizeof(macho::relocation_info) > image.size()) continue;

    for (uint32_t i = 0; i < sect.nreloc; ++i) {
      offset_t r_pos = sect.reloff + i * sizeof(macho::relocation_info);
      auto rel = image.read<macho::relocation_info>(r_pos);
      offset_t loc = sect.offset + rel.r_address;
      if (loc + sizeof(uint64_t) <= image.size()) {
        out_locations->push_back(loc);
      }
    }
  }
  return !out_locations->empty();
}

}  // namespace zucchini
