// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "components/zucchini/disassembler_dwarf.h"

#include <algorithm>
#include <cstring>
#include <map>
#include <memory>
#include <utility>
#include <vector>

namespace zucchini {

namespace {

class DwarfOffsetReferenceReader : public ReferenceReader {
 public:
  DwarfOffsetReferenceReader(const std::vector<offset_t>& locations,
                             offset_t lower,
                             offset_t upper)
      : cur_(std::lower_bound(locations.begin(), locations.end(), lower)),
        end_(std::lower_bound(locations.begin(), locations.end(), upper)) {}

  std::optional<Reference> GetNext() override {
    if (cur_ == end_) {
      return std::nullopt;
    }
    offset_t loc = *cur_++;
    return Reference{loc, 0};
  }

 private:
  std::vector<offset_t>::const_iterator cur_;
  std::vector<offset_t>::const_iterator end_;
};

class DwarfOffsetReferenceWriter : public ReferenceWriter {
 public:
  DwarfOffsetReferenceWriter() = default;
  void PutNext(Reference /*reference*/) override {}
};

inline uint64_t ReadULEB128(const uint8_t** ptr, const uint8_t* end) {
  uint64_t result = 0;
  int shift = 0;
  while (*ptr < end) {
    uint8_t byte = **ptr;
    (*ptr)++;
    result |= static_cast<uint64_t>(byte & 0x7F) << shift;
    if ((byte & 0x80) == 0) {
      break;
    }
    shift += 7;
    if (shift >= 64) break;
  }
  return result;
}

inline int64_t ReadSLEB128(const uint8_t** ptr, const uint8_t* end) {
  int64_t result = 0;
  int shift = 0;
  uint8_t byte = 0;
  while (*ptr < end) {
    byte = **ptr;
    (*ptr)++;
    result |= static_cast<int64_t>(byte & 0x7F) << shift;
    shift += 7;
    if ((byte & 0x80) == 0) {
      if ((byte & 0x40) != 0 && shift < 64) {
        result |= -static_cast<int64_t>(1ULL << shift);
      }
      break;
    }
    if (shift >= 64) break;
  }
  return result;
}

template <typename T>
inline T ReadUnaligned(const void* ptr) {
  T val;
  std::memcpy(&val, ptr, sizeof(T));
  return val;
}

inline bool SkipAttribute(uint64_t form,
                          const uint8_t** ptr,
                          const uint8_t* end,
                          uint8_t address_size) {
  if (*ptr > end) return false;
  int indirect_depth = 0;
  while (form == 0x16 /* DW_FORM_indirect */) {
    if (++indirect_depth > 4 || *ptr >= end) return false;
    form = ReadULEB128(ptr, end);
  }
  switch (form) {
    case 0x01: /* DW_FORM_addr */
      if (address_size > static_cast<size_t>(end - *ptr)) return false;
      *ptr += address_size;
      return true;
    case 0x03: /* DW_FORM_block2 */ {
      if (static_cast<size_t>(end - *ptr) < 2) return false;
      uint16_t len = ReadUnaligned<uint16_t>(*ptr);
      *ptr += 2;
      if (len > static_cast<size_t>(end - *ptr)) return false;
      *ptr += len;
      return true;
    }
    case 0x04: /* DW_FORM_block4 */ {
      if (static_cast<size_t>(end - *ptr) < 4) return false;
      uint32_t len = ReadUnaligned<uint32_t>(*ptr);
      *ptr += 4;
      if (len > static_cast<size_t>(end - *ptr)) return false;
      *ptr += len;
      return true;
    }
    case 0x05: /* DW_FORM_data2 */
    case 0x12: /* DW_FORM_ref2 */
    case 0x26: /* DW_FORM_strx2 */
      if (static_cast<size_t>(end - *ptr) < 2) return false;
      *ptr += 2;
      return true;
    case 0x06: /* DW_FORM_data4 */
    case 0x0e: /* DW_FORM_strp */
    case 0x10: /* DW_FORM_ref_addr */
    case 0x13: /* DW_FORM_ref4 */
    case 0x17: /* DW_FORM_sec_offset */
    case 0x1c: /* DW_FORM_ref_sup4 */
    case 0x1d: /* DW_FORM_strp_sup */
    case 0x1f: /* DW_FORM_line_strp */
    case 0x28: /* DW_FORM_strx4 */
    case 0x2c: /* DW_FORM_addrx4 */
      if (static_cast<size_t>(end - *ptr) < 4) return false;
      *ptr += 4;
      return true;
    case 0x07: /* DW_FORM_data8 */
    case 0x14: /* DW_FORM_ref8 */
    case 0x20: /* DW_FORM_ref_sig8 */
    case 0x24: /* DW_FORM_ref_sup8 */
      if (static_cast<size_t>(end - *ptr) < 8) return false;
      *ptr += 8;
      return true;
    case 0x08: /* DW_FORM_string */
      while (*ptr < end && **ptr != 0) {
        (*ptr)++;
      }
      if (*ptr < end) (*ptr)++;
      return true;
    case 0x09: /* DW_FORM_block */
    case 0x18: /* DW_FORM_exprloc */ {
      uint64_t len = ReadULEB128(ptr, end);
      if (len > static_cast<size_t>(end - *ptr)) return false;
      *ptr += len;
      return true;
    }
    case 0x0a: /* DW_FORM_block1 */ {
      if (*ptr >= end) return false;
      uint8_t len = **ptr;
      (*ptr)++;
      if (len > static_cast<size_t>(end - *ptr)) return false;
      *ptr += len;
      return true;
    }
    case 0x0b: /* DW_FORM_data1 */
    case 0x0c: /* DW_FORM_flag */
    case 0x11: /* DW_FORM_ref1 */
    case 0x25: /* DW_FORM_strx1 */
    case 0x29: /* DW_FORM_addrx1 */
      if (*ptr >= end) return false;
      (*ptr)++;
      return true;
    case 0x27: /* DW_FORM_strx3 */
    case 0x2b: /* DW_FORM_addrx3 */
      if (static_cast<size_t>(end - *ptr) < 3) return false;
      *ptr += 3;
      return true;
    case 0x0d: /* DW_FORM_sdata */
      ReadSLEB128(ptr, end);
      return true;
    case 0x0f: /* DW_FORM_udata */
    case 0x15: /* DW_FORM_ref_udata */
    case 0x1a: /* DW_FORM_strx */
    case 0x1b: /* DW_FORM_addrx */
    case 0x22: /* DW_FORM_loclistx */
    case 0x23: /* DW_FORM_rnglistx */
      ReadULEB128(ptr, end);
      return true;
    case 0x19: /* DW_FORM_flag_present */
    case 0x21: /* DW_FORM_implicit_const */
      return true;
    case 0x1e: /* DW_FORM_data16 */
      if (static_cast<size_t>(end - *ptr) < 16) return false;
      *ptr += 16;
      return true;
    default:
      return false;
  }
}

}  // namespace

DisassemblerDwarf::DisassemblerDwarf() : Disassembler(2) {}

DisassemblerDwarf::~DisassemblerDwarf() = default;

// static
bool DisassemblerDwarf::QuickDetect(ConstBufferView image) {
  if (image.size() < sizeof(macho::mach_header_64)) {
    return false;
  }
  const uint8_t* p = image.begin();
  uint32_t magic = macho::ReadLe32(p);
  bool is_64 = false;
  bool is_match = false;
  if (magic == macho::kMhMagic64 || magic == macho::kMhCigam64) {
    is_64 = true;
    is_match = true;
  } else if (magic == macho::kMhMagic || magic == macho::kMhCigam) {
    is_64 = false;
    is_match = true;
  }
  if (!is_match) {
    return false;
  }

  bool is_be = (magic == macho::kMhCigam64 || magic == macho::kMhCigam);
  uint32_t filetype = is_be ? macho::ReadBe32(p + 12) : macho::ReadLe32(p + 12);
  uint32_t ncmds = is_be ? macho::ReadBe32(p + 16) : macho::ReadLe32(p + 16);
  uint32_t sizeofcmds =
      is_be ? macho::ReadBe32(p + 20) : macho::ReadLe32(p + 20);
  size_t hdr_size = is_64 ? sizeof(macho::mach_header_64) : 28;
  if (hdr_size + sizeofcmds > image.size()) {
    return false;
  }

  if (filetype == 0x0A) {  // MH_DSYM
    return true;
  }

  // Also check if any load command defines segment __DWARF
  size_t cmd_off = hdr_size;
  for (uint32_t i = 0; i < ncmds && cmd_off + 8 <= image.size(); ++i) {
    uint32_t cmd = is_be ? macho::ReadBe32(image.begin() + cmd_off)
                         : macho::ReadLe32(image.begin() + cmd_off);
    uint32_t cmdsz = is_be ? macho::ReadBe32(image.begin() + cmd_off + 4)
                           : macho::ReadLe32(image.begin() + cmd_off + 4);
    if (cmdsz < 8 || cmd_off + cmdsz > image.size()) {
      break;
    }
    if (cmd == macho::LC_SEGMENT_64 && cmdsz >= 24) {
      const char* segname =
          reinterpret_cast<const char*>(image.begin() + cmd_off + 8);
      if (std::strncmp(segname, "__DWARF", 7) == 0) {
        return true;
      }
    }
    cmd_off += cmdsz;
  }

  return false;
}

ExecutableType DisassemblerDwarf::GetExeType() const {
  return kExeTypeDsym;
}

std::string DisassemblerDwarf::GetExeTypeString() const {
  return "Mach-O DWARF Symbol Bundle (.dSYM / DWARF)";
}

std::vector<ReferenceGroup> DisassemblerDwarf::MakeReferenceGroups() const {
  return {
      ReferenceGroup(
          ReferenceTypeTraits(16, TypeTag(kTypeUuid128), PoolTag(kPoolUuid)),
          &DisassemblerDwarf::MakeReadUuid128, &DisassemblerDwarf::MakeWriteRefs),
      ReferenceGroup(
          ReferenceTypeTraits(8, TypeTag(kTypeDwarfAddr64),
                              PoolTag(kPoolDwarfAddr64)),
          &DisassemblerDwarf::MakeReadAddr64, &DisassemblerDwarf::MakeWriteRefs),
      ReferenceGroup(
          ReferenceTypeTraits(4, TypeTag(kTypeDwarfAddr32),
                              PoolTag(kPoolDwarfAddr32)),
          &DisassemblerDwarf::MakeReadAddr32, &DisassemblerDwarf::MakeWriteRefs),
  };
}

std::unique_ptr<ReferenceReader> DisassemblerDwarf::MakeReadUuid128(offset_t lo,
                                                                   offset_t hi) {
  return std::make_unique<DwarfOffsetReferenceReader>(refs_16_, lo, hi);
}

std::unique_ptr<ReferenceReader> DisassemblerDwarf::MakeReadAddr64(offset_t lo,
                                                                  offset_t hi) {
  return std::make_unique<DwarfOffsetReferenceReader>(refs_8_, lo, hi);
}

std::unique_ptr<ReferenceReader> DisassemblerDwarf::MakeReadAddr32(offset_t lo,
                                                                  offset_t hi) {
  return std::make_unique<DwarfOffsetReferenceReader>(refs_4_, lo, hi);
}

std::unique_ptr<ReferenceWriter> DisassemblerDwarf::MakeWriteRefs(
    MutableBufferView /*image*/) {
  return std::make_unique<DwarfOffsetReferenceWriter>();
}

void DisassemblerDwarf::ParseDebugLine(ConstBufferView section) {
  const uint8_t* sec_begin = section.begin();
  size_t off = 0;
  while (section.size() - off >= 10) {
    uint32_t unit_len = ReadUnaligned<uint32_t>(sec_begin + off);
    if (unit_len == 0 || unit_len == 0xFFFFFFFF) break;
    if (unit_len > section.size() - off - 4) break;
    size_t cu_end_off = off + 4 + unit_len;

    const uint8_t* cu_ptr = sec_begin + off;
    const uint8_t* cu_end = sec_begin + cu_end_off;
    uint16_t version = ReadUnaligned<uint16_t>(cu_ptr + 4);

    uint32_t hdr_len = 0;
    uint8_t opcode_base = 0;
    const uint8_t* std_op_lens = nullptr;
    const uint8_t* cur = nullptr;
    size_t hdr_prefix_len = 0;

    if (version >= 5) {
      if (cu_end_off - off < 18) break;
      hdr_len = ReadUnaligned<uint32_t>(cu_ptr + 8);
      opcode_base = cu_ptr[17];
      std_op_lens = cu_ptr + 18;
      hdr_prefix_len = 12;
    } else if (version == 4 && cu_end_off - off >= 16 &&
               static_cast<int8_t>(cu_ptr[12]) >= 0) {
      hdr_len = ReadUnaligned<uint32_t>(cu_ptr + 6);
      opcode_base = cu_ptr[15];
      std_op_lens = cu_ptr + 16;
      hdr_prefix_len = 10;
    } else {
      if (cu_end_off - off < 15) break;
      hdr_len = ReadUnaligned<uint32_t>(cu_ptr + 6);
      opcode_base = cu_ptr[14];
      std_op_lens = cu_ptr + 15;
      hdr_prefix_len = 10;
    }
    if (opcode_base == 0 ||
        static_cast<size_t>(opcode_base - 1) >
            static_cast<size_t>(cu_end - std_op_lens) ||
        hdr_len > static_cast<size_t>(cu_end - cu_ptr) - hdr_prefix_len) {
      off = cu_end_off;
      continue;
    }
    cur = cu_ptr + hdr_prefix_len + hdr_len;

    while (cur < cu_end) {
      uint8_t op = *cur++;
      if (op == 0) {  // Extended opcode
        uint64_t ext_len = ReadULEB128(&cur, cu_end);
        if (ext_len > static_cast<size_t>(cu_end - cur)) {
          break;
        }
        const uint8_t* ext_end = cur + ext_len;
        if (cur < ext_end) {
          uint8_t ext_op = *cur++;
          if (ext_op == dwarf::DW_LNE_set_address) {
            constexpr size_t width = 8;
            if (width <= static_cast<size_t>(ext_end - cur)) {
              offset_t loc = static_cast<offset_t>(cur - image_.begin());
              if (static_cast<uint64_t>(loc) + width <= image_.size()) {
                refs_8_.push_back(loc);
              }
              cur += width;
            }
          }
        }
        cur = ext_end;
      } else if (op < opcode_base) {
        if (op == dwarf::DW_LNS_advance_pc) {
          ReadULEB128(&cur, cu_end);
        } else if (op == dwarf::DW_LNS_advance_line) {
          ReadSLEB128(&cur, cu_end);
        } else if (op == dwarf::DW_LNS_set_file ||
                   op == dwarf::DW_LNS_set_column ||
                   op == dwarf::DW_LNS_set_isa) {
          ReadULEB128(&cur, cu_end);
        } else if (op == dwarf::DW_LNS_fixed_advance_pc) {
          if (static_cast<size_t>(cu_end - cur) < 2) break;
          cur += 2;
        } else {
          uint8_t arg_count = (op > 0 && op - 1 < opcode_base - 1)
                                  ? std_op_lens[op - 1]
                                  : 0;
          for (uint8_t a = 0; a < arg_count; ++a) {
            ReadULEB128(&cur, cu_end);
          }
        }
      }
      // Special opcode (op >= opcode_base) has 0 operands
    }

    off = cu_end_off;
  }
}

void DisassemblerDwarf::ParseDebugInfo(ConstBufferView info_section,
                                      ConstBufferView abbrev_section) {
  if (info_section.empty() || abbrev_section.empty()) {
    return;
  }

  // Parse abbrev section
  struct AbbrevEntry {
    uint64_t tag = 0;
    uint8_t has_children = 0;
    std::vector<std::pair<uint64_t, uint64_t>> attrs;
  };

  std::map<uint64_t, std::map<uint64_t, AbbrevEntry>> abbrev_tables;
  const uint8_t* a_ptr = abbrev_section.begin();
  const uint8_t* a_end = abbrev_section.end();
  uint64_t tbl_start_off = 0;
  std::map<uint64_t, AbbrevEntry> cur_tbl;

  while (a_ptr < a_end) {
    uint64_t code = ReadULEB128(&a_ptr, a_end);
    if (code == 0) {
      abbrev_tables[tbl_start_off] = std::move(cur_tbl);
      cur_tbl.clear();
      tbl_start_off = static_cast<uint64_t>(a_ptr - abbrev_section.begin());
      continue;
    }
    uint64_t tag = ReadULEB128(&a_ptr, a_end);
    if (a_ptr >= a_end) break;
    uint8_t has_children = *a_ptr++;
    std::vector<std::pair<uint64_t, uint64_t>> attrs;
    while (a_ptr < a_end) {
      uint64_t aname = ReadULEB128(&a_ptr, a_end);
      uint64_t aform = ReadULEB128(&a_ptr, a_end);
      if (aname == 0 && aform == 0) break;
      if (aform == dwarf::DW_FORM_implicit_const) {
        ReadSLEB128(&a_ptr, a_end);
      }
      attrs.push_back({aname, aform});
    }
    cur_tbl[code] = AbbrevEntry{tag, has_children, std::move(attrs)};
  }
  if (!cur_tbl.empty()) {
    abbrev_tables[tbl_start_off] = std::move(cur_tbl);
  }

  // Parse info section
  const uint8_t* i_begin = info_section.begin();
  size_t info_off = 0;

  while (info_section.size() - info_off >= 11) {
    uint32_t unit_len = ReadUnaligned<uint32_t>(i_begin + info_off);
    if (unit_len == 0 || unit_len == 0xFFFFFFFF) break;
    if (unit_len > info_section.size() - info_off - 4) break;
    size_t cu_end_off = info_off + 4 + unit_len;

    const uint8_t* cu_ptr = i_begin + info_off;
    const uint8_t* cu_end = i_begin + cu_end_off;

    uint16_t version = ReadUnaligned<uint16_t>(cu_ptr + 4);
    uint32_t abbrev_tbl_off = 0;
    uint8_t addr_size = 8;
    const uint8_t* cur = nullptr;

    if (version >= 5) {
      if (cu_end_off - info_off < 12) break;
      uint8_t unit_type = cu_ptr[6];
      addr_size = cu_ptr[7];
      abbrev_tbl_off = ReadUnaligned<uint32_t>(cu_ptr + 8);
      cur = cu_ptr + 12;
      if (unit_type == 0x04 || unit_type == 0x05) {
        if (static_cast<size_t>(cu_end - cur) < 8) {
          info_off = cu_end_off;
          continue;
        }
        cur += 8;
      } else if (unit_type == 0x02 || unit_type == 0x06) {
        if (static_cast<size_t>(cu_end - cur) < 12) {
          info_off = cu_end_off;
          continue;
        }
        cur += 12;
      }
    } else {
      abbrev_tbl_off = ReadUnaligned<uint32_t>(cu_ptr + 6);
      addr_size = cu_ptr[10];
      cur = cu_ptr + 11;
    }
    if (addr_size == 0) addr_size = 8;
    if (addr_size != 4 && addr_size != 8) break;
    if (cur > cu_end) {
      info_off = cu_end_off;
      continue;
    }

    auto tbl_it = abbrev_tables.find(abbrev_tbl_off);
    if (tbl_it != abbrev_tables.end()) {
      const auto& tbl = tbl_it->second;
      bool ok = true;
      while (cur < cu_end && ok) {
        uint64_t code = ReadULEB128(&cur, cu_end);
        if (code == 0) {
          continue;
        }
        auto entry_it = tbl.find(code);
        if (entry_it == tbl.end()) {
          break;
        }
        const auto& entry = entry_it->second;
        for (const auto& attr : entry.attrs) {
          uint64_t aform = attr.second;
          if (aform == dwarf::DW_FORM_addr) {
            if (addr_size > static_cast<size_t>(cu_end - cur)) {
              ok = false;
              break;
            }
            offset_t loc = static_cast<offset_t>(cur - image_.begin());
            if (static_cast<uint64_t>(loc) + addr_size <= image_.size()) {
              if (addr_size == 8) {
                refs_8_.push_back(loc);
              } else if (addr_size == 4) {
                refs_4_.push_back(loc);
              }
            }
            cur += addr_size;
          } else if (aform == dwarf::DW_FORM_exprloc ||
                     aform == dwarf::DW_FORM_block) {
            uint64_t len = ReadULEB128(&cur, cu_end);
            if (len > static_cast<size_t>(cu_end - cur)) {
              ok = false;
              break;
            }
            if ((aform == dwarf::DW_FORM_exprloc ||
                 attr.first == 0x02 /* DW_AT_location */) &&
                len >= static_cast<uint64_t>(1 + addr_size) && cur[0] == 0x03) {
              offset_t loc = static_cast<offset_t>((cur + 1) - image_.begin());
              if (static_cast<uint64_t>(loc) + addr_size <= image_.size()) {
                if (addr_size == 8) {
                  refs_8_.push_back(loc);
                } else if (addr_size == 4) {
                  refs_4_.push_back(loc);
                }
              }
            }
            cur += len;
          } else if (aform == dwarf::DW_FORM_block1) {
            if (cur >= cu_end) {
              ok = false;
              break;
            }
            uint8_t len = *cur++;
            if (len > static_cast<size_t>(cu_end - cur)) {
              ok = false;
              break;
            }
            if (attr.first == 0x02 /* DW_AT_location */ &&
                len >= 1 + static_cast<uint32_t>(addr_size) && cur[0] == 0x03) {
              offset_t loc = static_cast<offset_t>((cur + 1) - image_.begin());
              if (static_cast<uint64_t>(loc) + addr_size <= image_.size()) {
                if (addr_size == 8) {
                  refs_8_.push_back(loc);
                } else if (addr_size == 4) {
                  refs_4_.push_back(loc);
                }
              }
            }
            cur += len;
          } else if (aform == 0x0e /* DW_FORM_strp */ ||
                     aform == 0x17 /* DW_FORM_sec_offset */ ||
                     aform == 0x1f /* DW_FORM_line_strp */) {
            if (static_cast<size_t>(cu_end - cur) < 4) {
              ok = false;
              break;
            }
            offset_t loc = static_cast<offset_t>(cur - image_.begin());
            if (static_cast<uint64_t>(loc) + 4 <= image_.size()) {
              refs_4_.push_back(loc);
            }
            cur += 4;
          } else {
            if (!SkipAttribute(aform, &cur, cu_end, addr_size)) {
              ok = false;
              break;
            }
          }
        }
      }
    }

    info_off = cu_end_off;
  }
}

void DisassemblerDwarf::ParseDebugRanges(ConstBufferView section) {
  const uint8_t* ptr = section.begin();
  const uint8_t* end = section.end();
  while (static_cast<size_t>(end - ptr) >= 16) {
    uint64_t start = ReadUnaligned<uint64_t>(ptr);
    uint64_t finish = ReadUnaligned<uint64_t>(ptr + 8);
    if (start == 0 && finish == 0) {
      ptr += 16;
      continue;
    }
    if (start == 0xFFFFFFFFFFFFFFFFULL) {
      offset_t loc = static_cast<offset_t>((ptr + 8) - image_.begin());
      if (static_cast<uint64_t>(loc) + 8 <= image_.size()) {
        refs_8_.push_back(loc);
      }
    } else {
      offset_t loc1 = static_cast<offset_t>(ptr - image_.begin());
      offset_t loc2 = static_cast<offset_t>((ptr + 8) - image_.begin());
      if (static_cast<uint64_t>(loc1) + 8 <= image_.size()) refs_8_.push_back(loc1);
      if (static_cast<uint64_t>(loc2) + 8 <= image_.size()) refs_8_.push_back(loc2);
    }
    ptr += 16;
  }
}

void DisassemblerDwarf::ParseDebugLoc(ConstBufferView section) {
  const uint8_t* ptr = section.begin();
  const uint8_t* end = section.end();
  while (static_cast<size_t>(end - ptr) >= 16) {
    uint64_t start = ReadUnaligned<uint64_t>(ptr);
    uint64_t finish = ReadUnaligned<uint64_t>(ptr + 8);
    if (start == 0 && finish == 0) {
      ptr += 16;
      continue;
    }
    if (start == 0xFFFFFFFFFFFFFFFFULL) {
      if (finish != 0) {
        offset_t loc = static_cast<offset_t>((ptr + 8) - image_.begin());
        if (static_cast<uint64_t>(loc) + 8 <= image_.size()) {
          refs_8_.push_back(loc);
        }
      }
      ptr += 16;
      continue;
    }
    if (static_cast<size_t>(end - ptr) < 18) break;
    offset_t loc1 = static_cast<offset_t>(ptr - image_.begin());
    offset_t loc2 = static_cast<offset_t>((ptr + 8) - image_.begin());
    if (static_cast<uint64_t>(loc1) + 8 <= image_.size()) refs_8_.push_back(loc1);
    if (static_cast<uint64_t>(loc2) + 8 <= image_.size()) refs_8_.push_back(loc2);
    uint16_t expr_len = ReadUnaligned<uint16_t>(ptr + 16);
    const uint8_t* expr = ptr + 18;
    if (expr_len > static_cast<size_t>(end - expr)) break;
    if (expr_len >= 9 && expr[0] == 0x03 /* DW_OP_addr */) {
      offset_t expr_loc = static_cast<offset_t>((expr + 1) - image_.begin());
      if (static_cast<uint64_t>(expr_loc) + 8 <= image_.size()) {
        refs_8_.push_back(expr_loc);
      }
    }
    ptr = expr + expr_len;
  }
}

void DisassemblerDwarf::ParseDebugAranges(ConstBufferView section) {
  const uint8_t* ptr = section.begin();
  const uint8_t* end = section.end();
  while (static_cast<size_t>(end - ptr) >= 12) {
    uint32_t unit_len = ReadUnaligned<uint32_t>(ptr);
    if (unit_len == 0 || unit_len == 0xFFFFFFFF) break;
    if (unit_len > static_cast<size_t>(end - ptr) - 4) break;
    const uint8_t* set_end = ptr + 4 + unit_len;

    uint8_t addr_size = ptr[10];
    if (addr_size != 4 && addr_size != 8) addr_size = 8;
    size_t header_len = 12;
    size_t pad = (2 * addr_size) - (header_len % (2 * addr_size));
    if (pad != 2 * addr_size) header_len += pad;
    if (header_len > static_cast<size_t>(set_end - ptr)) break;

    const uint8_t* tuple_ptr = ptr + header_len;
    while (static_cast<size_t>(set_end - tuple_ptr) >=
           2 * static_cast<size_t>(addr_size)) {
      uint64_t addr = (addr_size == 8)
                          ? ReadUnaligned<uint64_t>(tuple_ptr)
                          : ReadUnaligned<uint32_t>(tuple_ptr);
      uint64_t len = (addr_size == 8)
                         ? ReadUnaligned<uint64_t>(tuple_ptr + addr_size)
                         : ReadUnaligned<uint32_t>(tuple_ptr + addr_size);
      if (addr == 0 && len == 0) {
        break;
      }
      offset_t loc_addr = static_cast<offset_t>(tuple_ptr - image_.begin());
      if (static_cast<uint64_t>(loc_addr) + addr_size <= image_.size()) {
        if (addr_size == 8) {
          refs_8_.push_back(loc_addr);
        } else {
          refs_4_.push_back(loc_addr);
        }
      }
      tuple_ptr += 2 * addr_size;
    }

    ptr = set_end;
  }
}

bool DisassemblerDwarf::Parse(ConstBufferView image) {
  image_ = image;
  if (!QuickDetect(image_)) {
    return false;
  }

  const uint8_t* p = image_.begin();
  uint32_t magic = macho::ReadLe32(p);
  bool is_be = (magic == macho::kMhCigam64 || magic == macho::kMhCigam);
  bool is_64 = (magic == macho::kMhMagic64 || magic == macho::kMhCigam64);

  size_t hdr_size = is_64 ? sizeof(macho::mach_header_64) : 28;
  if (hdr_size > image_.size()) {
    return false;
  }

  uint32_t ncmds = is_be ? macho::ReadBe32(p + 16) : macho::ReadLe32(p + 16);
  uint32_t sizeofcmds =
      is_be ? macho::ReadBe32(p + 20) : macho::ReadLe32(p + 20);
  if (hdr_size + sizeofcmds > image_.size()) {
    return false;
  }

  ConstBufferView debug_line_sec;
  ConstBufferView debug_info_sec;
  ConstBufferView debug_abbrev_sec;
  ConstBufferView debug_ranges_sec;
  ConstBufferView debug_loc_sec;
  ConstBufferView debug_aranges_sec;

  size_t cmd_off = hdr_size;
  for (uint32_t i = 0; i < ncmds && cmd_off + 8 <= image_.size(); ++i) {
    uint32_t cmd = is_be ? macho::ReadBe32(image_.begin() + cmd_off)
                         : macho::ReadLe32(image_.begin() + cmd_off);
    uint32_t cmdsz = is_be ? macho::ReadBe32(image_.begin() + cmd_off + 4)
                           : macho::ReadLe32(image_.begin() + cmd_off + 4);
    if (cmdsz < 8 || cmd_off + cmdsz > image_.size()) {
      break;
    }

    if (cmd == 0x1B /* LC_UUID */) {
      if (cmdsz >= 24 && cmd_off + 24 <= image_.size()) {
        refs_16_.push_back(static_cast<offset_t>(cmd_off + 8));
      }
    } else if (cmd == macho::LC_SEGMENT_64) {
      if (cmd_off + sizeof(macho::segment_command_64) <= image_.size()) {
        macho::segment_command_64 seg;
        std::memcpy(&seg, image_.begin() + cmd_off, sizeof(seg));
        uint32_t nsects =
            is_be ? macho::ReadBe32(reinterpret_cast<const uint8_t*>(&seg.nsects))
                  : seg.nsects;
        size_t sect_off = cmd_off + sizeof(macho::segment_command_64);
        for (uint32_t s = 0; s < nsects &&
                             sect_off + sizeof(macho::section_64) <= image_.size();
             ++s) {
          macho::section_64 sect;
          std::memcpy(&sect, image_.begin() + sect_off, sizeof(sect));
          uint64_t s_size =
              is_be ? macho::ReadBe64(reinterpret_cast<const uint8_t*>(&sect.size))
                    : sect.size;
          uint32_t s_off =
              is_be ? macho::ReadBe32(reinterpret_cast<const uint8_t*>(&sect.offset))
                    : sect.offset;

          if (s_size > 0 && s_off <= image_.size() &&
              s_size <= image_.size() - s_off) {
            ConstBufferView s_view =
                image_[{static_cast<size_t>(s_off), static_cast<size_t>(s_size)}];
            if (std::strncmp(sect.sectname, "__debug_line", 12) == 0) {
              debug_line_sec = s_view;
            } else if (std::strncmp(sect.sectname, "__debug_info", 12) == 0) {
              debug_info_sec = s_view;
            } else if (std::strncmp(sect.sectname, "__debug_abbrev", 14) == 0) {
              debug_abbrev_sec = s_view;
            } else if (std::strncmp(sect.sectname, "__debug_ranges", 14) == 0) {
              debug_ranges_sec = s_view;
            } else if (std::strncmp(sect.sectname, "__debug_loc", 11) == 0) {
              debug_loc_sec = s_view;
            } else if (std::strncmp(sect.sectname, "__debug_aranges", 15) == 0) {
              debug_aranges_sec = s_view;
            }
          }
          sect_off += sizeof(macho::section_64);
        }
      }
    }

    cmd_off += cmdsz;
  }

  if (!debug_line_sec.empty()) {
    ParseDebugLine(debug_line_sec);
  }
  if (!debug_info_sec.empty() && !debug_abbrev_sec.empty()) {
    ParseDebugInfo(debug_info_sec, debug_abbrev_sec);
  }
  if (!debug_ranges_sec.empty()) {
    ParseDebugRanges(debug_ranges_sec);
  }
  if (!debug_loc_sec.empty()) {
    ParseDebugLoc(debug_loc_sec);
  }
  if (!debug_aranges_sec.empty()) {
    ParseDebugAranges(debug_aranges_sec);
  }

  auto SortAndDedup = [](std::vector<offset_t>& vec) {
    std::sort(vec.begin(), vec.end());
    vec.erase(std::unique(vec.begin(), vec.end()), vec.end());
  };

  SortAndDedup(refs_16_);
  SortAndDedup(refs_8_);
  SortAndDedup(refs_4_);

  return true;
}

}  // namespace zucchini
