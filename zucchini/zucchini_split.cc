// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "components/zucchini/zucchini_split.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstring>
#include <memory>
#include <span>
#include <string_view>
#include <type_traits>
#include <unordered_map>
#include <vector>

#include "components/zucchini/disassembler.h"
#include "components/zucchini/element_detection.h"
#include "components/zucchini/image_utils.h"
#include "components/zucchini/type_dwarf.h"
#include "components/zucchini/type_elf.h"
#include "components/zucchini/type_macho.h"
#include "components/zucchini/wasm_zucchini.h"

namespace zucchini {

namespace {

constexpr uint8_t kMagicHeaderV1[6] = {'Z', 'R', 'E', 'F', 'S', 0x01};
constexpr uint8_t kMagicHeaderV2[6] = {'Z', 'R', 'E', 'F', 'S', 0x02};

template <typename T>
inline T ReadUnaligned(const uint8_t* ptr) {
  static_assert(std::is_trivially_copyable_v<T>,
                "ReadUnaligned type must be trivially copyable.");
  std::array<uint8_t, sizeof(T)> bytes;
  std::memcpy(bytes.data(), ptr, sizeof(T));
  return std::bit_cast<T>(bytes);
}

struct RefLoc {
  offset_t offset;
  offset_t width;
  bool is_aarch64_insn = false;
};

void WriteUleb128(uint64_t value, std::vector<uint8_t>* sink) {
  do {
    uint8_t byte = static_cast<uint8_t>(value & 0x7F);
    value >>= 7;
    if (value != 0) {
      byte |= 0x80;
    }
    sink->push_back(byte);
  } while (value != 0);
}

bool ReadUleb128(std::span<const uint8_t>& data, uint64_t* out_value) {
  uint64_t result = 0;
  int shift = 0;
  while (!data.empty()) {
    uint8_t byte = data.front();
    data = data.subspan(1);
    result |= static_cast<uint64_t>(byte & 0x7F) << shift;
    if ((byte & 0x80) == 0) {
      *out_value = result;
      return true;
    }
    shift += 7;
    if (shift >= 64) {
      return false;
    }
  }
  return false;
}

inline uint64_t ReadDwarfULEB128(std::span<const uint8_t>& data) {
  uint64_t result = 0;
  int shift = 0;
  while (!data.empty()) {
    uint8_t byte = data.front();
    data = data.subspan(1);
    result |= static_cast<uint64_t>(byte & 0x7F) << shift;
    if ((byte & 0x80) == 0) {
      break;
    }
    shift += 7;
    if (shift >= 64) break;
  }
  return result;
}

inline uint64_t ReadDwarfULEB128(const uint8_t** ptr, const uint8_t* end) {
  if (*ptr > end) return 0;
  std::span<const uint8_t> data(*ptr, static_cast<size_t>(end - *ptr));
  uint64_t val = ReadDwarfULEB128(data);
  *ptr = end - data.size();
  return val;
}

inline int64_t ReadDwarfSLEB128(std::span<const uint8_t>& data) {
  int64_t result = 0;
  int shift = 0;
  uint8_t byte = 0;
  while (!data.empty()) {
    byte = data.front();
    data = data.subspan(1);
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

inline int64_t ReadDwarfSLEB128(const uint8_t** ptr, const uint8_t* end) {
  if (*ptr > end) return 0;
  std::span<const uint8_t> data(*ptr, static_cast<size_t>(end - *ptr));
  int64_t val = ReadDwarfSLEB128(data);
  *ptr = end - data.size();
  return val;
}

constexpr uint32_t kFormFixedSkip = 0xFFFFFFFFU;

inline int GetFixedFormSize(uint64_t form) {
  switch (form) {
    case 0x19: /* DW_FORM_flag_present */
    case 0x21: /* DW_FORM_implicit_const */
      return 0;
    case 0x0b: /* DW_FORM_data1 */
    case 0x0c: /* DW_FORM_flag */
    case 0x11: /* DW_FORM_ref1 */
    case 0x25: /* DW_FORM_strx1 */
    case 0x29: /* DW_FORM_addrx1 */
      return 1;
    case 0x05: /* DW_FORM_data2 */
    case 0x12: /* DW_FORM_ref2 */
    case 0x26: /* DW_FORM_strx2 */
    case 0x2a: /* DW_FORM_addrx2 */
      return 2;
    case 0x27: /* DW_FORM_strx3 */
    case 0x2b: /* DW_FORM_addrx3 */
      return 3;
    case 0x06: /* DW_FORM_data4 */
    case 0x13: /* DW_FORM_ref4 */
    case 0x1c: /* DW_FORM_ref_sup4 */
    case 0x1d: /* DW_FORM_strp_sup */
    case 0x28: /* DW_FORM_strx4 */
    case 0x2c: /* DW_FORM_addrx4 */
      return 4;
    case 0x07: /* DW_FORM_data8 */
    case 0x14: /* DW_FORM_ref8 */
    case 0x20: /* DW_FORM_ref_sig8 */
    case 0x24: /* DW_FORM_ref_sup8 */
      return 8;
    case 0x1e: /* DW_FORM_data16 */
      return 16;
    default:
      return -1;
  }
}

inline bool SkipDwarfAttribute(uint64_t form,
                               std::span<const uint8_t>& data,
                               uint8_t address_size,
                               uint16_t version) {
  int indirect_depth = 0;
  while (form == 0x16 /* DW_FORM_indirect */) {
    if (++indirect_depth > 4 || data.empty()) return false;
    form = ReadDwarfULEB128(data);
  }
  int fixed = GetFixedFormSize(form);
  if (fixed >= 0) {
    if (data.size() < static_cast<size_t>(fixed)) return false;
    data = data.subspan(static_cast<size_t>(fixed));
    return true;
  }
  switch (form) {
    case 0x0e: /* DW_FORM_strp */
    case 0x17: /* DW_FORM_sec_offset */
    case 0x1f: /* DW_FORM_line_strp */
      if (data.size() < 4) return false;
      data = data.subspan(4);
      return true;
    case 0x01: /* DW_FORM_addr */
      if (data.size() < address_size) return false;
      data = data.subspan(address_size);
      return true;
    case 0x03: /* DW_FORM_block2 */ {
      if (data.size() < 2) return false;
      uint16_t len = ReadUnaligned<uint16_t>(data.data());
      data = data.subspan(2);
      if (data.size() < len) return false;
      data = data.subspan(len);
      return true;
    }
    case 0x04: /* DW_FORM_block4 */ {
      if (data.size() < 4) return false;
      uint32_t len = ReadUnaligned<uint32_t>(data.data());
      data = data.subspan(4);
      if (data.size() < len) return false;
      data = data.subspan(len);
      return true;
    }
    case 0x10: /* DW_FORM_ref_addr */ {
      size_t ref_sz = (version == 2) ? address_size : 4;
      if (data.size() < ref_sz) return false;
      data = data.subspan(ref_sz);
      return true;
    }
    case 0x08: /* DW_FORM_string */
      while (!data.empty() && data.front() != 0) {
        data = data.subspan(1);
      }
      if (!data.empty()) data = data.subspan(1);
      return true;
    case 0x09: /* DW_FORM_block */
    case 0x18: /* DW_FORM_exprloc */ {
      uint64_t len = ReadDwarfULEB128(data);
      if (data.size() < len) return false;
      data = data.subspan(static_cast<size_t>(len));
      return true;
    }
    case 0x0a: /* DW_FORM_block1 */ {
      if (data.empty()) return false;
      uint8_t len = data.front();
      data = data.subspan(1);
      if (data.size() < len) return false;
      data = data.subspan(len);
      return true;
    }
    case 0x0d: /* DW_FORM_sdata */
      ReadDwarfSLEB128(data);
      return true;
    case 0x0f: /* DW_FORM_udata */
    case 0x15: /* DW_FORM_ref_udata */
    case 0x1a: /* DW_FORM_strx */
    case 0x1b: /* DW_FORM_addrx */
    case 0x22: /* DW_FORM_loclistx */
    case 0x23: /* DW_FORM_rnglistx */
      ReadDwarfULEB128(data);
      return true;
    default:
      return false;
  }
}

inline bool SkipDwarfAttribute(uint64_t form,
                               const uint8_t** ptr,
                               const uint8_t* end,
                               uint8_t address_size,
                               uint16_t version) {
  if (*ptr > end) return false;
  std::span<const uint8_t> data(*ptr, static_cast<size_t>(end - *ptr));
  bool ok = SkipDwarfAttribute(form, data, address_size, version);
  *ptr = end - data.size();
  return ok;
}

void ExtractElfSymtabRefs(ConstBufferView image,
                          ConstBufferView section,
                          uint8_t ei_class,
                          std::vector<RefLoc>* ref_locs) {
  size_t sec_off = static_cast<size_t>(section.begin() - image.begin());
  if (ei_class == elf::ELFCLASS64) {
    for (size_t off = 0; off + 24 <= section.size(); off += 24) {
      const uint8_t* sym = section.begin() + off;
      uint16_t st_shndx = ReadUnaligned<uint16_t>(sym + 6);
      uint64_t st_value = ReadUnaligned<uint64_t>(sym + 8);
      if (st_shndx != 0 && st_value != 0) {
        ref_locs->push_back({static_cast<offset_t>(sec_off + off + 8), 8});
      }
    }
  } else if (ei_class == elf::ELFCLASS32) {
    for (size_t off = 0; off + 16 <= section.size(); off += 16) {
      const uint8_t* sym = section.begin() + off;
      uint32_t st_value = ReadUnaligned<uint32_t>(sym + 4);
      uint16_t st_shndx = ReadUnaligned<uint16_t>(sym + 14);
      if (st_shndx != 0 && st_value != 0) {
        ref_locs->push_back({static_cast<offset_t>(sec_off + off + 4), 4});
      }
    }
  }
}

void ExtractElfRelaRefs(ConstBufferView image,
                        ConstBufferView section,
                        uint8_t ei_class,
                        std::vector<RefLoc>* ref_locs) {
  size_t sec_off = static_cast<size_t>(section.begin() - image.begin());
  if (ei_class == elf::ELFCLASS64) {
    for (size_t off = 0; off + 24 <= section.size(); off += 24) {
      const uint8_t* rela = section.begin() + off;
      uint64_t r_offset = 0;
      int64_t r_addend = 0;
      std::memcpy(&r_offset, rela, 8);
      std::memcpy(&r_addend, rela + 16, 8);
      if (r_offset != 0) {
        ref_locs->push_back({static_cast<offset_t>(sec_off + off), 8});
      }
      if (r_addend != 0) {
        ref_locs->push_back({static_cast<offset_t>(sec_off + off + 16), 8});
      }
    }
  } else if (ei_class == elf::ELFCLASS32) {
    for (size_t off = 0; off + 12 <= section.size(); off += 12) {
      const uint8_t* rela = section.begin() + off;
      uint32_t r_offset = 0;
      int32_t r_addend = 0;
      std::memcpy(&r_offset, rela, 4);
      std::memcpy(&r_addend, rela + 8, 4);
      if (r_offset != 0) {
        ref_locs->push_back({static_cast<offset_t>(sec_off + off), 4});
      }
      if (r_addend != 0) {
        ref_locs->push_back({static_cast<offset_t>(sec_off + off + 8), 4});
      }
    }
  }
}

void ExtractElfRelrRefs(ConstBufferView image,
                        ConstBufferView section,
                        uint8_t ei_class,
                        std::vector<RefLoc>* ref_locs) {
  size_t sec_off = static_cast<size_t>(section.begin() - image.begin());
  if (ei_class == elf::ELFCLASS64) {
    for (size_t off = 0; off + 8 <= section.size(); off += 8) {
      uint64_t entry = 0;
      std::memcpy(&entry, section.begin() + off, 8);
      if (entry != 0 && (entry & 1) == 0) {
        ref_locs->push_back({static_cast<offset_t>(sec_off + off), 8});
      }
    }
  } else if (ei_class == elf::ELFCLASS32) {
    for (size_t off = 0; off + 4 <= section.size(); off += 4) {
      uint32_t entry = 0;
      std::memcpy(&entry, section.begin() + off, 4);
      if (entry != 0 && (entry & 1) == 0) {
        ref_locs->push_back({static_cast<offset_t>(sec_off + off), 4});
      }
    }
  }
}

size_t GetEhFrameEncodedPtrSize(uint8_t enc, uint8_t default_addr_size) {
  if (enc == 0xFF) return 0;
  switch (enc & 0x0F) {
    case 0x00:
      return default_addr_size;
    case 0x02:
    case 0x0A:
      return 2;
    case 0x03:
    case 0x0B:
      return 4;
    case 0x04:
    case 0x0C:
      return 8;
    default:
      return 0;
  }
}

void ExtractElfEhFrameRefs(ConstBufferView image,
                           ConstBufferView section,
                           uint8_t default_addr_size,
                           std::vector<RefLoc>* ref_locs) {
  const uint8_t* sec_begin = section.begin();
  const uint8_t* sec_end = section.end();
  const uint8_t* ptr = sec_begin;
  std::unordered_map<size_t, uint8_t> cie_fde_encoding;

  auto EncodedPtrSize = [&](uint8_t enc) -> size_t {
    return GetEhFrameEncodedPtrSize(enc, default_addr_size);
  };

  while (static_cast<size_t>(sec_end - ptr) >= 4) {
    uint32_t len = 0;
    std::memcpy(&len, ptr, 4);
    if (len == 0 || len == 0xFFFFFFFFU) break;
    const uint8_t* rec_start = ptr + 4;
    if (len < 4 || len > static_cast<size_t>(sec_end - rec_start)) break;
    const uint8_t* rec_end = rec_start + len;

    uint32_t cie_id = 0;
    std::memcpy(&cie_id, rec_start, 4);
    size_t rec_off = static_cast<size_t>(ptr - sec_begin);

    if (cie_id == 0) {
      // CIE record
      uint8_t fde_enc = 0x00;
      const uint8_t* cur = rec_start + 4;
      if (cur < rec_end) {
        uint8_t version = *cur++;
        const char* aug_start = reinterpret_cast<const char*>(cur);
        while (cur < rec_end && *cur != 0) {
          cur++;
        }
        if (cur < rec_end) {
          std::string_view aug_str(
              aug_start,
              static_cast<size_t>(reinterpret_cast<const char*>(cur) - aug_start));
          cur++;  // skip NUL
          if (version >= 4 && static_cast<size_t>(rec_end - cur) >= 2) {
            cur += 2;
          }
          ReadDwarfULEB128(&cur, rec_end);  // code_alignment_factor
          ReadDwarfSLEB128(&cur, rec_end);  // data_alignment_factor
          if (version == 1) {
            if (cur < rec_end) cur++;
          } else {
            ReadDwarfULEB128(&cur, rec_end);
          }
          if (!aug_str.empty() && aug_str[0] == 'z') {
            uint64_t aug_len = ReadDwarfULEB128(&cur, rec_end);
            if (aug_len <= static_cast<size_t>(rec_end - cur)) {
              const uint8_t* aug_end = cur + aug_len;
              for (size_t ai = 1; ai < aug_str.size() && cur < aug_end; ++ai) {
                char c = aug_str[ai];
                if (c == 'L') {
                  cur++;
                } else if (c == 'P') {
                  uint8_t p_enc = *cur++;
                  size_t p_sz = EncodedPtrSize(p_enc);
                  if (p_sz == 0 || p_sz > static_cast<size_t>(aug_end - cur)) {
                    break;
                  }
                  cur += p_sz;
                } else if (c == 'R') {
                  fde_enc = *cur++;
                } else if (c == 'S' || c == 'B') {
                  // No operand
                } else {
                  break;
                }
              }
            }
          }
        }
      }
      cie_fde_encoding[rec_off] = fde_enc;
    } else {
      // FDE record: cie_id is backward byte offset from rec_start to CIE start
      size_t cie_id_pos = static_cast<size_t>(rec_start - sec_begin);
      uint8_t fde_enc = 0x1B;  // Default fallback to pcrel|sdata4
      if (cie_id <= cie_id_pos) {
        size_t target_cie_off = cie_id_pos - cie_id;
        auto it = cie_fde_encoding.find(target_cie_off);
        if (it != cie_fde_encoding.end()) {
          fde_enc = it->second;
        }
      }
      size_t ptr_sz = EncodedPtrSize(fde_enc);
      if ((ptr_sz == 4 || ptr_sz == 8) &&
          static_cast<size_t>(rec_end - rec_start) >= 4 + ptr_sz) {
        offset_t pc_begin_loc =
            static_cast<offset_t>((rec_start + 4) - image.begin());
        if (static_cast<uint64_t>(pc_begin_loc) + ptr_sz <= image.size()) {
          ref_locs->push_back({pc_begin_loc, static_cast<offset_t>(ptr_sz)});
        }
      }
    }

    ptr = rec_end;
  }
}

void ExtractElfEhFrameHdrRefs(ConstBufferView image,
                              ConstBufferView section,
                              uint8_t default_addr_size,
                              std::vector<RefLoc>* ref_locs) {
  if (section.size() < 4) return;
  const uint8_t* sec_begin = section.begin();
  const uint8_t* sec_end = section.end();
  uint8_t version = sec_begin[0];
  if (version != 1) return;
  uint8_t eh_frame_ptr_enc = sec_begin[1];
  uint8_t fde_count_enc = sec_begin[2];
  uint8_t table_enc = sec_begin[3];

  const uint8_t* cur = sec_begin + 4;

  if (eh_frame_ptr_enc != 0xFF) {
    uint8_t ptr_fmt = eh_frame_ptr_enc & 0x0F;
    if (ptr_fmt == 0x01) {
      ReadDwarfULEB128(&cur, sec_end);
    } else if (ptr_fmt == 0x09) {
      ReadDwarfSLEB128(&cur, sec_end);
    } else {
      size_t eh_ptr_sz =
          GetEhFrameEncodedPtrSize(eh_frame_ptr_enc, default_addr_size);
      if (eh_ptr_sz == 0 || eh_ptr_sz > static_cast<size_t>(sec_end - cur)) {
        return;
      }
      if (eh_ptr_sz == 4 || eh_ptr_sz == 8) {
        offset_t loc = static_cast<offset_t>(cur - image.begin());
        if (static_cast<uint64_t>(loc) + eh_ptr_sz <= image.size()) {
          ref_locs->push_back({loc, static_cast<offset_t>(eh_ptr_sz)});
        }
      }
      cur += eh_ptr_sz;
    }
  }

  if (fde_count_enc == 0xFF) return;
  uint64_t fde_count = 0;
  if ((fde_count_enc & 0x0F) == 0x01) {
    fde_count = ReadDwarfULEB128(&cur, sec_end);
  } else if ((fde_count_enc & 0x0F) == 0x09) {
    int64_t s = ReadDwarfSLEB128(&cur, sec_end);
    fde_count = s > 0 ? static_cast<uint64_t>(s) : 0;
  } else {
    size_t cnt_sz = GetEhFrameEncodedPtrSize(fde_count_enc, default_addr_size);
    if (cnt_sz == 0 || cnt_sz > static_cast<size_t>(sec_end - cur)) return;
    if (cnt_sz == 2) {
      fde_count = ReadUnaligned<uint16_t>(cur);
    } else if (cnt_sz == 4) {
      fde_count = ReadUnaligned<uint32_t>(cur);
    } else if (cnt_sz == 8) {
      fde_count = ReadUnaligned<uint64_t>(cur);
    } else {
      return;
    }
    cur += cnt_sz;
  }

  if (table_enc == 0xFF) return;
  size_t entry_ptr_sz = GetEhFrameEncodedPtrSize(table_enc, default_addr_size);
  if (entry_ptr_sz != 4 && entry_ptr_sz != 8) return;

  for (uint64_t i = 0;
       i < fde_count && static_cast<size_t>(sec_end - cur) >= 2 * entry_ptr_sz;
       ++i) {
    offset_t init_loc = static_cast<offset_t>(cur - image.begin());
    offset_t addr_loc =
        static_cast<offset_t>((cur + entry_ptr_sz) - image.begin());
    if (static_cast<uint64_t>(addr_loc) + entry_ptr_sz <= image.size()) {
      ref_locs->push_back({init_loc, static_cast<offset_t>(entry_ptr_sz)});
      ref_locs->push_back({addr_loc, static_cast<offset_t>(entry_ptr_sz)});
    }
    cur += 2 * entry_ptr_sz;
  }
}

void ExtractDwarfLineRefs(ConstBufferView image,
                          ConstBufferView section,
                          uint8_t default_addr_size,
                          std::vector<RefLoc>* ref_locs) {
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
      // Standard DWARF v4 includes maximum_operations_per_instruction at +11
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
        uint64_t ext_len = ReadDwarfULEB128(&cur, cu_end);
        if (ext_len > static_cast<size_t>(cu_end - cur)) {
          break;
        }
        const uint8_t* ext_end = cur + ext_len;
        if (cur < ext_end) {
          uint8_t ext_op = *cur++;
          if (ext_op == dwarf::DW_LNE_set_address) {
            size_t rem = static_cast<size_t>(ext_end - cur);
            uint8_t width = (rem == 8 || rem == 4)
                                ? static_cast<uint8_t>(rem)
                                : default_addr_size;
            if (width <= static_cast<size_t>(ext_end - cur)) {
              offset_t loc = static_cast<offset_t>(cur - image.begin());
              if (static_cast<uint64_t>(loc) + width <= image.size()) {
                ref_locs->push_back({loc, width});
              }
            }
          }
        }
        cur = ext_end;
      } else if (op < opcode_base) {
        if (op == dwarf::DW_LNS_advance_pc ||
            op == dwarf::DW_LNS_set_file ||
            op == dwarf::DW_LNS_set_column ||
            op == dwarf::DW_LNS_set_isa) {
          ReadDwarfULEB128(&cur, cu_end);
        } else if (op == dwarf::DW_LNS_advance_line) {
          ReadDwarfSLEB128(&cur, cu_end);
        } else if (op == dwarf::DW_LNS_fixed_advance_pc) {
          if (static_cast<size_t>(cu_end - cur) < 2) break;
          cur += 2;
        } else {
          uint8_t arg_count = std_op_lens[op - 1];
          for (uint8_t a = 0; a < arg_count; ++a) {
            ReadDwarfULEB128(&cur, cu_end);
          }
        }
      }
    }

    off = cu_end_off;
  }
}

void ExtractDwarfInfoRefs(ConstBufferView image,
                          ConstBufferView info_section,
                          ConstBufferView abbrev_section,
                          uint8_t default_addr_size,
                          std::vector<RefLoc>* ref_locs) {
  if (info_section.empty() || abbrev_section.empty()) {
    return;
  }

  struct CompiledAttr {
    uint32_t name;
    uint32_t form;
    uint32_t fixed_len;
  };
  struct AbbrevEntry {
    bool valid = false;
    std::vector<CompiledAttr> attrs;
  };
  struct AbbrevTable {
    std::vector<AbbrevEntry> dense;
    std::unordered_map<uint64_t, AbbrevEntry> sparse;

    const AbbrevEntry* Find(uint64_t code) const {
      if (code < dense.size()) {
        return dense[code].valid ? &dense[code] : nullptr;
      }
      auto it = sparse.find(code);
      return it != sparse.end() ? &it->second : nullptr;
    }
  };

  std::unordered_map<uint64_t, AbbrevTable> abbrev_tables;
  const uint8_t* a_begin = abbrev_section.begin();
  const uint8_t* a_end = abbrev_section.end();

  auto GetOrParseAbbrevTable = [&](uint64_t tbl_off) -> const AbbrevTable* {
    auto it = abbrev_tables.find(tbl_off);
    if (it != abbrev_tables.end()) {
      return &it->second;
    }
    if (tbl_off >= abbrev_section.size()) {
      return nullptr;
    }
    AbbrevTable tbl;
    tbl.dense.reserve(256);
    const uint8_t* a_ptr = a_begin + tbl_off;
    while (a_ptr < a_end) {
      uint64_t code = ReadDwarfULEB128(&a_ptr, a_end);
      if (code == 0) {
        break;
      }
      uint64_t tag = ReadDwarfULEB128(&a_ptr, a_end);
      (void)tag;
      if (a_ptr >= a_end) break;
      uint8_t has_children = *a_ptr++;
      (void)has_children;

      AbbrevEntry entry;
      entry.valid = true;
      uint32_t pending_fixed = 0;
      while (a_ptr < a_end) {
        uint64_t aname = ReadDwarfULEB128(&a_ptr, a_end);
        uint64_t aform = ReadDwarfULEB128(&a_ptr, a_end);
        if (aname == 0 && aform == 0) break;
        if (aform == dwarf::DW_FORM_implicit_const) {
          ReadDwarfSLEB128(&a_ptr, a_end);
        }
        int fixed = GetFixedFormSize(aform);
        if (fixed >= 0) {
          pending_fixed += static_cast<uint32_t>(fixed);
        } else {
          if (pending_fixed > 0) {
            entry.attrs.push_back({0, kFormFixedSkip, pending_fixed});
            pending_fixed = 0;
          }
          entry.attrs.push_back(
              {static_cast<uint32_t>(aname), static_cast<uint32_t>(aform), 0});
        }
      }
      if (pending_fixed > 0) {
        entry.attrs.push_back({0, kFormFixedSkip, pending_fixed});
      }

      if (code < 4096) {
        if (code >= tbl.dense.size()) {
          tbl.dense.resize(static_cast<size_t>(code) + 1);
        }
        tbl.dense[static_cast<size_t>(code)] = std::move(entry);
      } else {
        tbl.sparse[code] = std::move(entry);
      }
    }
    auto [ins_it, _] = abbrev_tables.emplace(tbl_off, std::move(tbl));
    return &ins_it->second;
  };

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
    uint8_t addr_size = default_addr_size;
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
    if (addr_size == 0) addr_size = default_addr_size;
    if (addr_size != 4 && addr_size != 8) break;
    if (cur > cu_end) {
      info_off = cu_end_off;
      continue;
    }

    const AbbrevTable* tbl = GetOrParseAbbrevTable(abbrev_tbl_off);
    if (tbl != nullptr) {
      bool ok = true;
      while (cur < cu_end && ok) {
        uint64_t code = ReadDwarfULEB128(&cur, cu_end);
        if (code == 0) {
          continue;
        }
        const AbbrevEntry* entry = tbl->Find(code);
        if (entry == nullptr) {
          break;
        }
        for (const auto& attr : entry->attrs) {
          uint32_t aform = attr.form;
          if (aform == kFormFixedSkip) {
            if (attr.fixed_len > static_cast<size_t>(cu_end - cur)) {
              ok = false;
              break;
            }
            cur += attr.fixed_len;
          } else if (aform == dwarf::DW_FORM_addr) {
            if (addr_size > static_cast<size_t>(cu_end - cur)) {
              ok = false;
              break;
            }
            if (addr_size == 8 || addr_size == 4) {
              offset_t loc = static_cast<offset_t>(cur - image.begin());
              ref_locs->push_back({loc, addr_size});
            }
            cur += addr_size;
          } else if (aform == 0x0e /* DW_FORM_strp */ ||
                     aform == 0x17 /* DW_FORM_sec_offset */ ||
                     aform == 0x1f /* DW_FORM_line_strp */) {
            if (static_cast<size_t>(cu_end - cur) < 4) {
              ok = false;
              break;
            }
            offset_t loc = static_cast<offset_t>(cur - image.begin());
            ref_locs->push_back({loc, 4});
            cur += 4;
          } else if (aform == dwarf::DW_FORM_exprloc ||
                     aform == dwarf::DW_FORM_block) {
            uint64_t len = ReadDwarfULEB128(&cur, cu_end);
            if (len > static_cast<size_t>(cu_end - cur)) {
              ok = false;
              break;
            }
            if ((aform == dwarf::DW_FORM_exprloc ||
                 attr.name == 0x02 /* DW_AT_location */) &&
                len >= static_cast<uint64_t>(1 + addr_size) && cur[0] == 0x03 &&
                (addr_size == 8 || addr_size == 4)) {
              offset_t loc = static_cast<offset_t>((cur + 1) - image.begin());
              ref_locs->push_back({loc, addr_size});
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
            if (attr.name == 0x02 /* DW_AT_location */ &&
                len >= 1 + addr_size && cur[0] == 0x03 &&
                (addr_size == 8 || addr_size == 4)) {
              offset_t loc = static_cast<offset_t>((cur + 1) - image.begin());
              ref_locs->push_back({loc, addr_size});
            }
            cur += len;
          } else {
            if (!SkipDwarfAttribute(aform, &cur, cu_end, addr_size, version)) {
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

void ExtractDwarfRangesRefs(ConstBufferView image,
                            ConstBufferView section,
                            uint8_t addr_size,
                            uint64_t min_vaddr,
                            std::vector<RefLoc>* ref_locs) {
  const uint8_t* ptr = section.begin();
  const uint8_t* end = section.end();
  if (addr_size == 8) {
    while (static_cast<size_t>(end - ptr) >= 16) {
      uint64_t start = ReadUnaligned<uint64_t>(ptr);
      uint64_t finish = ReadUnaligned<uint64_t>(ptr + 8);
      if (start == 0 && finish == 0) {
        ptr += 16;
        continue;
      }
      if (start == 0xFFFFFFFFFFFFFFFFULL) {
        if (finish != 0) {
          ref_locs->push_back(
              {static_cast<offset_t>((ptr + 8) - image.begin()), 8});
        }
      } else {
        if (start >= min_vaddr) {
          ref_locs->push_back({static_cast<offset_t>(ptr - image.begin()), 8});
        }
        if (finish >= min_vaddr) {
          ref_locs->push_back(
              {static_cast<offset_t>((ptr + 8) - image.begin()), 8});
        }
      }
      ptr += 16;
    }
  } else if (addr_size == 4) {
    while (static_cast<size_t>(end - ptr) >= 8) {
      uint32_t start = ReadUnaligned<uint32_t>(ptr);
      uint32_t finish = ReadUnaligned<uint32_t>(ptr + 4);
      if (start == 0 && finish == 0) {
        ptr += 8;
        continue;
      }
      if (start == 0xFFFFFFFFU) {
        if (finish != 0) {
          ref_locs->push_back(
              {static_cast<offset_t>((ptr + 4) - image.begin()), 4});
        }
      } else {
        if (start >= min_vaddr) {
          ref_locs->push_back({static_cast<offset_t>(ptr - image.begin()), 4});
        }
        if (finish >= min_vaddr) {
          ref_locs->push_back(
              {static_cast<offset_t>((ptr + 4) - image.begin()), 4});
        }
      }
      ptr += 8;
    }
  }
}

void ExtractDwarfLocRefs(ConstBufferView image,
                         ConstBufferView section,
                         uint8_t addr_size,
                         uint64_t min_vaddr,
                         std::vector<RefLoc>* ref_locs) {
  const uint8_t* ptr = section.begin();
  const uint8_t* end = section.end();
  if (addr_size == 8) {
    while (static_cast<size_t>(end - ptr) >= 16) {
      uint64_t start = ReadUnaligned<uint64_t>(ptr);
      uint64_t finish = ReadUnaligned<uint64_t>(ptr + 8);
      if (start == 0 && finish == 0) {
        ptr += 16;
        continue;
      }
      if (start == 0xFFFFFFFFFFFFFFFFULL) {
        if (finish != 0) {
          ref_locs->push_back(
              {static_cast<offset_t>((ptr + 8) - image.begin()), 8});
        }
        ptr += 16;
        continue;
      }
      if (static_cast<size_t>(end - ptr) < 18) break;
      if (start >= min_vaddr) {
        ref_locs->push_back({static_cast<offset_t>(ptr - image.begin()), 8});
      }
      if (finish >= min_vaddr) {
        ref_locs->push_back(
            {static_cast<offset_t>((ptr + 8) - image.begin()), 8});
      }
      uint16_t expr_len = ReadUnaligned<uint16_t>(ptr + 16);
      const uint8_t* expr = ptr + 18;
      if (expr_len > static_cast<size_t>(end - expr)) break;
      if (expr_len >= 9 && expr[0] == 0x03 /* DW_OP_addr */) {
        ref_locs->push_back(
            {static_cast<offset_t>((expr + 1) - image.begin()), 8});
      }
      ptr = expr + expr_len;
    }
  } else if (addr_size == 4) {
    while (static_cast<size_t>(end - ptr) >= 8) {
      uint32_t start = ReadUnaligned<uint32_t>(ptr);
      uint32_t finish = ReadUnaligned<uint32_t>(ptr + 4);
      if (start == 0 && finish == 0) {
        ptr += 8;
        continue;
      }
      if (start == 0xFFFFFFFFU) {
        if (finish != 0) {
          ref_locs->push_back(
              {static_cast<offset_t>((ptr + 4) - image.begin()), 4});
        }
        ptr += 8;
        continue;
      }
      if (static_cast<size_t>(end - ptr) < 10) break;
      if (start >= min_vaddr) {
        ref_locs->push_back({static_cast<offset_t>(ptr - image.begin()), 4});
      }
      if (finish >= min_vaddr) {
        ref_locs->push_back(
            {static_cast<offset_t>((ptr + 4) - image.begin()), 4});
      }
      uint16_t expr_len = ReadUnaligned<uint16_t>(ptr + 8);
      const uint8_t* expr = ptr + 10;
      if (expr_len > static_cast<size_t>(end - expr)) break;
      if (expr_len >= 5 && expr[0] == 0x03 /* DW_OP_addr */) {
        ref_locs->push_back(
            {static_cast<offset_t>((expr + 1) - image.begin()), 4});
      }
      ptr = expr + expr_len;
    }
  }
}

void ExtractDwarfArangesRefs(ConstBufferView image,
                             ConstBufferView section,
                             uint8_t default_addr_size,
                             std::vector<RefLoc>* ref_locs) {
  const uint8_t* ptr = section.begin();
  const uint8_t* end = section.end();
  while (static_cast<size_t>(end - ptr) >= 12) {
    uint32_t unit_len = ReadUnaligned<uint32_t>(ptr);
    if (unit_len == 0 || unit_len == 0xFFFFFFFF) break;
    if (unit_len > static_cast<size_t>(end - ptr) - 4) break;
    const uint8_t* set_end = ptr + 4 + unit_len;

    uint8_t addr_size = ptr[10];
    if (addr_size != 4 && addr_size != 8) addr_size = default_addr_size;
    size_t header_len = 12;
    size_t pad = (2 * addr_size) - (header_len % (2 * addr_size));
    if (pad != 2 * addr_size) header_len += pad;
    if (header_len > static_cast<size_t>(set_end - ptr)) break;

    const uint8_t* tuple_ptr = ptr + header_len;
    while (static_cast<size_t>(set_end - tuple_ptr) >=
           2 * static_cast<size_t>(addr_size)) {
      uint64_t addr = (addr_size == 8) ? ReadUnaligned<uint64_t>(tuple_ptr)
                                       : ReadUnaligned<uint32_t>(tuple_ptr);
      uint64_t len = (addr_size == 8)
                         ? ReadUnaligned<uint64_t>(tuple_ptr + addr_size)
                         : ReadUnaligned<uint32_t>(tuple_ptr + addr_size);
      if (addr == 0 && len == 0) {
        break;
      }
      offset_t loc_addr = static_cast<offset_t>(tuple_ptr - image.begin());
      if (static_cast<uint64_t>(loc_addr) + addr_size <= image.size()) {
        ref_locs->push_back({loc_addr, addr_size});
      }
      tuple_ptr += 2 * addr_size;
    }

    ptr = set_end;
  }
}

uint8_t GetPoolTypeFromExeType(ExecutableType exe_type) {
  switch (exe_type) {
    case kExeTypeWin32X86:
    case kExeTypeWin32X64:
      return 1;  // PE
    case kExeTypeElfX86:
    case kExeTypeElfX64:
    case kExeTypeElfAArch32:
    case kExeTypeElfAArch64:
      return 2;  // ELF
    case kExeTypeDex:
      return 3;  // DEX
    case kExeTypeMachOX64:
    case kExeTypeMachOArm64:
      return 4;  // Mach-O
    case kExeTypePdb:
      return 6;  // PDB
    case kExeTypeDsym:
      return 7;  // dSYM / DWARF
    default:
      return 5;  // Other / Generic
  }
}

void ExtractElfDebugAndSymbolSections(ConstBufferView image,
                                      std::vector<RefLoc>* ref_locs) {
  if (image.size() < sizeof(elf::Elf32_Ehdr)) {
    return;
  }
  const uint8_t* p = image.begin();
  if (p[0] != 0x7F || p[1] != 'E' || p[2] != 'L' || p[3] != 'F') {
    return;
  }
  uint8_t ei_class = p[elf::EI_CLASS];

  ConstBufferView debug_abbrev_sec;
  ConstBufferView debug_info_sec;
  ConstBufferView debug_line_sec;
  ConstBufferView debug_ranges_sec;
  ConstBufferView debug_aranges_sec;
  ConstBufferView debug_loc_sec;
  ConstBufferView symtab_sec;
  ConstBufferView dynsym_sec;
  std::vector<ConstBufferView> rela_secs;
  std::vector<ConstBufferView> relr_secs;
  ConstBufferView eh_frame_sec;
  ConstBufferView eh_frame_hdr_sec;
  uint64_t min_exec_vaddr = UINT64_MAX;
  uint8_t default_addr_size = (ei_class == elf::ELFCLASS64) ? 8 : 4;

  auto ClassifySection = [&](std::string_view name_view, uint32_t sh_type,
                             uint64_t sh_flags, uint64_t sh_addr,
                             uint64_t sh_offset, uint64_t sh_size) {
    if ((sh_flags & elf::SHF_EXECINSTR) != 0 && sh_addr > 0 &&
        sh_addr < min_exec_vaddr) {
      min_exec_vaddr = sh_addr;
    }
    ConstBufferView view(p + sh_offset, static_cast<size_t>(sh_size));
    if (sh_type == elf::SHT_DYNSYM || name_view == ".dynsym") {
      dynsym_sec = view;
      return;
    }
    if (sh_type == elf::SHT_RELA) {
      rela_secs.push_back(view);
      return;
    }
    if (sh_type == 19 /* SHT_RELR */ || name_view == ".relr.dyn") {
      relr_secs.push_back(view);
      return;
    }
    if (name_view == ".eh_frame") {
      eh_frame_sec = view;
      return;
    }
    if (name_view == ".eh_frame_hdr") {
      eh_frame_hdr_sec = view;
      return;
    }
    if ((sh_flags & elf::SHF_ALLOC) != 0) {
      return;
    }
    if (sh_type == elf::SHT_SYMTAB || name_view == ".symtab") {
      symtab_sec = view;
    } else if (name_view == ".debug_abbrev") {
      debug_abbrev_sec = view;
    } else if (name_view == ".debug_info") {
      debug_info_sec = view;
    } else if (name_view == ".debug_line") {
      debug_line_sec = view;
    } else if (name_view == ".debug_ranges") {
      debug_ranges_sec = view;
    } else if (name_view == ".debug_aranges") {
      debug_aranges_sec = view;
    } else if (name_view == ".debug_loc") {
      debug_loc_sec = view;
    }
  };

  if (ei_class == elf::ELFCLASS32) {
    const auto ehdr = ReadUnaligned<elf::Elf32_Ehdr>(p);
    if (ehdr.e_shoff == 0 || ehdr.e_shnum == 0 ||
        ehdr.e_shentsize != sizeof(elf::Elf32_Shdr)) {
      return;
    }
    if (ehdr.e_shstrndx >= ehdr.e_shnum) return;
    uint64_t sht_end = static_cast<uint64_t>(ehdr.e_shoff) +
                       static_cast<uint64_t>(ehdr.e_shnum) *
                           sizeof(elf::Elf32_Shdr);
    if (sht_end > image.size()) return;
    const uint8_t* shdrs_base = p + ehdr.e_shoff;
    const auto strtab_shdr = ReadUnaligned<elf::Elf32_Shdr>(
        shdrs_base +
        static_cast<size_t>(ehdr.e_shstrndx) * sizeof(elf::Elf32_Shdr));
    if (static_cast<uint64_t>(strtab_shdr.sh_offset) + strtab_shdr.sh_size >
        image.size()) {
      return;
    }
    const char* strtab =
        reinterpret_cast<const char*>(p + strtab_shdr.sh_offset);
    size_t strtab_size = strtab_shdr.sh_size;

    for (size_t i = 0; i < ehdr.e_shnum; ++i) {
      const auto shdr = ReadUnaligned<elf::Elf32_Shdr>(
          shdrs_base + i * sizeof(elf::Elf32_Shdr));
      if (shdr.sh_size == 0 || shdr.sh_type == elf::SHT_NOBITS ||
          shdr.sh_type == elf::SHT_NULL) {
        continue;
      }
      if (static_cast<uint64_t>(shdr.sh_offset) + shdr.sh_size > image.size()) {
        continue;
      }
      if (shdr.sh_name >= strtab_size) continue;
      const char* name = strtab + shdr.sh_name;
      size_t max_len = strtab_size - shdr.sh_name;
      size_t name_len = 0;
      while (name_len < max_len && name[name_len] != '\0') {
        ++name_len;
      }
      ClassifySection(std::string_view(name, name_len), shdr.sh_type,
                      shdr.sh_flags, shdr.sh_addr, shdr.sh_offset,
                      shdr.sh_size);
    }
  } else if (ei_class == elf::ELFCLASS64) {
    if (image.size() < sizeof(elf::Elf64_Ehdr)) return;
    const auto ehdr = ReadUnaligned<elf::Elf64_Ehdr>(p);
    if (ehdr.e_shoff == 0 || ehdr.e_shnum == 0 ||
        ehdr.e_shentsize != sizeof(elf::Elf64_Shdr)) {
      return;
    }
    if (ehdr.e_shstrndx >= ehdr.e_shnum) return;
    uint64_t sht_end = static_cast<uint64_t>(ehdr.e_shoff) +
                       static_cast<uint64_t>(ehdr.e_shnum) *
                           sizeof(elf::Elf64_Shdr);
    if (sht_end > image.size()) return;
    const uint8_t* shdrs_base = p + ehdr.e_shoff;
    const auto strtab_shdr = ReadUnaligned<elf::Elf64_Shdr>(
        shdrs_base +
        static_cast<size_t>(ehdr.e_shstrndx) * sizeof(elf::Elf64_Shdr));
    if (static_cast<uint64_t>(strtab_shdr.sh_offset) + strtab_shdr.sh_size >
        image.size()) {
      return;
    }
    const char* strtab =
        reinterpret_cast<const char*>(p + strtab_shdr.sh_offset);
    size_t strtab_size = strtab_shdr.sh_size;

    for (size_t i = 0; i < ehdr.e_shnum; ++i) {
      const auto shdr = ReadUnaligned<elf::Elf64_Shdr>(
          shdrs_base + i * sizeof(elf::Elf64_Shdr));
      if (shdr.sh_size == 0 || shdr.sh_type == elf::SHT_NOBITS ||
          shdr.sh_type == elf::SHT_NULL) {
        continue;
      }
      if (static_cast<uint64_t>(shdr.sh_offset) + shdr.sh_size > image.size()) {
        continue;
      }
      if (shdr.sh_name >= strtab_size) continue;
      const char* name = strtab + shdr.sh_name;
      size_t max_len = strtab_size - shdr.sh_name;
      size_t name_len = 0;
      while (name_len < max_len && name[name_len] != '\0') {
        ++name_len;
      }
      ClassifySection(std::string_view(name, name_len), shdr.sh_type,
                      shdr.sh_flags, shdr.sh_addr, shdr.sh_offset,
                      shdr.sh_size);
    }
  } else {
    return;
  }

  if (min_exec_vaddr == UINT64_MAX) {
    min_exec_vaddr = 0x1000;
  }

  if (!symtab_sec.empty()) {
    ExtractElfSymtabRefs(image, symtab_sec, ei_class, ref_locs);
  }
  if (!dynsym_sec.empty()) {
    ExtractElfSymtabRefs(image, dynsym_sec, ei_class, ref_locs);
  }
  for (const auto& rela_sec : rela_secs) {
    ExtractElfRelaRefs(image, rela_sec, ei_class, ref_locs);
  }
  for (const auto& relr_sec : relr_secs) {
    ExtractElfRelrRefs(image, relr_sec, ei_class, ref_locs);
  }
  if (!eh_frame_sec.empty()) {
    ExtractElfEhFrameRefs(image, eh_frame_sec, default_addr_size, ref_locs);
  }
  if (!eh_frame_hdr_sec.empty()) {
    ExtractElfEhFrameHdrRefs(image, eh_frame_hdr_sec, default_addr_size,
                             ref_locs);
  }
  if (!debug_line_sec.empty()) {
    ExtractDwarfLineRefs(image, debug_line_sec, default_addr_size, ref_locs);
  }
  if (!debug_info_sec.empty() && !debug_abbrev_sec.empty()) {
    ExtractDwarfInfoRefs(image, debug_info_sec, debug_abbrev_sec,
                         default_addr_size, ref_locs);
  }
  if (!debug_ranges_sec.empty()) {
    ExtractDwarfRangesRefs(image, debug_ranges_sec, default_addr_size,
                           min_exec_vaddr, ref_locs);
  }
  if (!debug_loc_sec.empty()) {
    ExtractDwarfLocRefs(image, debug_loc_sec, default_addr_size, min_exec_vaddr,
                        ref_locs);
  }
  if (!debug_aranges_sec.empty()) {
    ExtractDwarfArangesRefs(image, debug_aranges_sec, default_addr_size,
                            ref_locs);
  }
}

void MergeRefLocs(std::vector<RefLoc>* ref_locs) {
  if (ref_locs->empty()) return;
  std::sort(ref_locs->begin(), ref_locs->end(),
            [](const RefLoc& a, const RefLoc& b) {
              if (a.offset != b.offset) {
                return a.offset < b.offset;
              }
              return a.width < b.width;
            });

  std::vector<RefLoc> merged;
  merged.reserve(ref_locs->size());
  for (const auto& loc : *ref_locs) {
    if (merged.empty()) {
      merged.push_back(loc);
    } else {
      auto& prev = merged.back();
      uint64_t prev_end = static_cast<uint64_t>(prev.offset) + prev.width;
      uint64_t cur_start = loc.offset;
      uint64_t cur_end = static_cast<uint64_t>(loc.offset) + loc.width;
      // Only merge genuinely overlapping references (not merely adjacent ones),
      // so individual 4-byte/8-byte references retain their native width for
      // delta + byte-stream-split encoding and instruction masking.
      if (cur_start < prev_end) {
        if (cur_end > prev_end) {
          prev.width = static_cast<offset_t>(cur_end - prev.offset);
        }
        prev.is_aarch64_insn = prev.is_aarch64_insn && (prev.width == 4);
      } else {
        merged.push_back(loc);
      }
    }
  }
  *ref_locs = std::move(merged);
}

void MaskAArch64InsnImmediate(uint8_t* ptr) {
  uint32_t insn = 0;
  std::memcpy(&insn, ptr, 4);
  if ((insn & 0x7C000000) == 0x14000000) {
    // B / BL (imm26: bits [25:0])
    insn &= 0xFC000000;
  } else if ((insn & 0xFF000010) == 0x54000000 ||
             (insn & 0x7E000000) == 0x34000000 ||
             (insn & 0x3B000000) == 0x18000000) {
    // B.cond / CBZ / CBNZ / LDR (literal) (imm19: bits [23:5])
    insn &= ~0x00FFFFE0u;
  } else if ((insn & 0x7E000000) == 0x36000000) {
    // TBZ / TBNZ (imm14: bits [18:5])
    insn &= ~0x0007FFE0u;
  } else if ((insn & 0x1F000000) == 0x10000000) {
    // ADR / ADRP (immlo: bits [30:29], immhi: bits [23:5])
    insn &= ~0x60FFFFE0u;
  } else {
    // Non-instruction 4-byte reference (e.g. abs32 table entry)
    insn = 0;
  }
  std::memcpy(ptr, &insn, 4);
}

void SerializeRefsFromLocs(uint8_t pool_type,
                           ConstBufferView image,
                           const std::vector<RefLoc>& ref_locs,
                           std::vector<uint8_t>* out) {
  out->clear();
  size_t total_raw = 0;
  size_t count4 = 0;
  size_t count8 = 0;
  for (const auto& loc : ref_locs) {
    total_raw += loc.width;
    if (loc.width == 4) {
      ++count4;
    } else if (loc.width == 8) {
      ++count8;
    }
  }
  out->reserve(16 + ref_locs.size() * 3 + total_raw);

  out->insert(out->end(), kMagicHeaderV2,
              kMagicHeaderV2 + sizeof(kMagicHeaderV2));
  out->push_back(pool_type);
  WriteUleb128(ref_locs.size(), out);

  // IMPORTANT: ZREFS\x02 uses Global Structure-of-Arrays (SoA) across the
  // entire reference table rather than fixed-count block interleaving (e.g.,
  // 4,096 entries/block).
  //
  // Why never block-interleave by fixed entry count:
  // 1. Domino Effect on FastCDC: In real binary point upgrades (e.g. Flutter
  //    3.47.4 -> 3.47.5), active reference counts change. Inserting or removing
  //    even 1 reference at index 500 shifts every subsequent fixed-count block
  //    boundary (4096, 8192, ...), shifting the internal transitions between
  //    [delta_offsets | widths | plane_0..3] inside every subsequent ~24 KB
  //    block and breaking FastCDC chunk deduplication for the rest of the file
  //    (61.4% chunk reuse vs. 92.6% with Global SoA).
  //    With Global SoA, each plane is a single contiguous multi-MB stream;
  //    inserting 1 reference inserts 1 byte in each plane and FastCDC's rolling
  //    gear hash immediately resynchronizes at the next ~32 KB chunk boundary.
  // 2. Homogeneous Zstd Compression: Global SoA keeps each 32 KB FastCDC chunk
  //    purely within a single data domain (pure widths, pure plane_3, etc.),
  //    allowing Zstandard's built-in RLE + FSE entropy coder to compress widths
  //    at ~30x and upper zero planes at ~15x, saving ~85-90 MiB per packfile.

  // SoA Stream 1: All delta_offsets contiguous
  offset_t prev_offset = 0;
  for (size_t i = 0; i < ref_locs.size(); ++i) {
    const auto& loc = ref_locs[i];
    offset_t delta = (i == 0) ? loc.offset : (loc.offset - prev_offset);
    prev_offset = loc.offset;
    WriteUleb128(delta, out);
  }

  // SoA Stream 2: All widths contiguous
  for (const auto& loc : ref_locs) {
    WriteUleb128(loc.width, out);
  }

  // SoA Stream 3: Raw payload bytes with Delta + Byte-Stream-Split (transpose)
  // for 4-byte and 8-byte values, followed by any other-width bytes.
  size_t meta_size = out->size();
  out->resize(meta_size + total_raw);
  uint8_t* dst = out->data() + meta_size;
  const uint8_t* src_base = image.begin();

  // 4-byte values transposed into 4 byte planes after delta encoding
  uint8_t* plane4_0 = dst;
  uint8_t* plane4_1 = plane4_0 + count4;
  uint8_t* plane4_2 = plane4_1 + count4;
  uint8_t* plane4_3 = plane4_2 + count4;
  uint32_t prev4 = 0;
  size_t idx4 = 0;

  // 8-byte values transposed into 8 byte planes after delta encoding
  uint8_t* plane8_0 = dst + count4 * 4;
  uint64_t prev8 = 0;
  size_t idx8 = 0;

  // Other widths appended after 4-byte and 8-byte planes
  uint8_t* other_dst = plane8_0 + count8 * 8;

  for (const auto& loc : ref_locs) {
    const uint8_t* src = src_base + loc.offset;
    if (loc.width == 4) {
      uint32_t val = 0;
      std::memcpy(&val, src, 4);
      uint32_t diff = val - prev4;
      prev4 = val;
      plane4_0[idx4] = static_cast<uint8_t>(diff & 0xFF);
      plane4_1[idx4] = static_cast<uint8_t>((diff >> 8) & 0xFF);
      plane4_2[idx4] = static_cast<uint8_t>((diff >> 16) & 0xFF);
      plane4_3[idx4] = static_cast<uint8_t>((diff >> 24) & 0xFF);
      ++idx4;
    } else if (loc.width == 8) {
      uint64_t val = 0;
      std::memcpy(&val, src, 8);
      uint64_t diff = val - prev8;
      prev8 = val;
      for (size_t b = 0; b < 8; ++b) {
        plane8_0[b * count8 + idx8] =
            static_cast<uint8_t>((diff >> (b * 8)) & 0xFF);
      }
      ++idx8;
    } else {
      std::memcpy(other_dst, src, loc.width);
      other_dst += loc.width;
    }
  }
}

}  // namespace

std::vector<uint8_t> SerializeRefs(uint8_t pool_type,
                                   const std::vector<ReferenceEntry>& refs) {
  std::vector<uint8_t> out;
  size_t total_raw = 0;
  size_t count4 = 0;
  size_t count8 = 0;
  for (const auto& ref : refs) {
    total_raw += ref.raw_bytes.size();
    if (ref.width == 4 && ref.raw_bytes.size() == 4) {
      ++count4;
    } else if (ref.width == 8 && ref.raw_bytes.size() == 8) {
      ++count8;
    }
  }
  out.reserve(16 + refs.size() * 3 + total_raw);
  out.insert(out.end(), kMagicHeaderV2,
             kMagicHeaderV2 + sizeof(kMagicHeaderV2));
  out.push_back(pool_type);

  WriteUleb128(refs.size(), &out);

  offset_t prev_offset = 0;
  for (size_t i = 0; i < refs.size(); ++i) {
    const auto& ref = refs[i];
    offset_t delta = (i == 0) ? ref.offset : (ref.offset - prev_offset);
    prev_offset = ref.offset;
    WriteUleb128(delta, &out);
  }

  for (const auto& ref : refs) {
    WriteUleb128(ref.width, &out);
  }

  size_t meta_size = out.size();
  out.resize(meta_size + total_raw);
  uint8_t* dst = out.data() + meta_size;

  uint8_t* plane4_0 = dst;
  uint8_t* plane4_1 = plane4_0 + count4;
  uint8_t* plane4_2 = plane4_1 + count4;
  uint8_t* plane4_3 = plane4_2 + count4;
  uint32_t prev4 = 0;
  size_t idx4 = 0;

  uint8_t* plane8_0 = dst + count4 * 4;
  uint64_t prev8 = 0;
  size_t idx8 = 0;

  uint8_t* other_dst = plane8_0 + count8 * 8;

  for (const auto& ref : refs) {
    if (ref.width == 4 && ref.raw_bytes.size() == 4) {
      uint32_t val = 0;
      std::memcpy(&val, ref.raw_bytes.data(), 4);
      uint32_t diff = val - prev4;
      prev4 = val;
      plane4_0[idx4] = static_cast<uint8_t>(diff & 0xFF);
      plane4_1[idx4] = static_cast<uint8_t>((diff >> 8) & 0xFF);
      plane4_2[idx4] = static_cast<uint8_t>((diff >> 16) & 0xFF);
      plane4_3[idx4] = static_cast<uint8_t>((diff >> 24) & 0xFF);
      ++idx4;
    } else if (ref.width == 8 && ref.raw_bytes.size() == 8) {
      uint64_t val = 0;
      std::memcpy(&val, ref.raw_bytes.data(), 8);
      uint64_t diff = val - prev8;
      prev8 = val;
      for (size_t b = 0; b < 8; ++b) {
        plane8_0[b * count8 + idx8] =
            static_cast<uint8_t>((diff >> (b * 8)) & 0xFF);
      }
      ++idx8;
    } else {
      std::memcpy(other_dst, ref.raw_bytes.data(), ref.raw_bytes.size());
      other_dst += ref.raw_bytes.size();
    }
  }

  return out;
}

bool DeserializeRefs(ConstBufferView buffer,
                     uint8_t* out_pool_type,
                     std::vector<ReferenceEntry>* out_refs) {
  if (out_refs == nullptr || out_pool_type == nullptr) {
    return false;
  }
  out_refs->clear();

  if (buffer.size() < sizeof(kMagicHeaderV1) + 1) {
    return false;
  }

  bool is_v2 = false;
  if (std::memcmp(buffer.begin(), kMagicHeaderV2, sizeof(kMagicHeaderV2)) ==
      0) {
    is_v2 = true;
  } else if (std::memcmp(buffer.begin(), kMagicHeaderV1,
                         sizeof(kMagicHeaderV1)) != 0) {
    return false;
  }

  *out_pool_type = *(buffer.begin() + sizeof(kMagicHeaderV1));
  std::span<const uint8_t> rem =
      buffer.to_std_span().subspan(sizeof(kMagicHeaderV1) + 1);

  uint64_t entry_count = 0;
  if (!ReadUleb128(rem, &entry_count)) {
    return false;
  }

  if (entry_count > rem.size()) {
    return false;
  }

  out_refs->resize(entry_count);
  uint64_t current_offset = 0;

  if (!is_v2) {
    for (uint64_t i = 0; i < entry_count; ++i) {
      uint64_t delta = 0;
      if (!ReadUleb128(rem, &delta)) {
        out_refs->clear();
        return false;
      }
      uint64_t width = 0;
      if (!ReadUleb128(rem, &width)) {
        out_refs->clear();
        return false;
      }
      current_offset += delta;
      if (current_offset > UINT32_MAX || width > UINT32_MAX ||
          current_offset + width > UINT32_MAX) {
        out_refs->clear();
        return false;
      }
      (*out_refs)[i].offset = static_cast<offset_t>(current_offset);
      (*out_refs)[i].width = static_cast<offset_t>(width);
    }

    for (uint64_t i = 0; i < entry_count; ++i) {
      size_t width = (*out_refs)[i].width;
      if (rem.size() < width) {
        out_refs->clear();
        return false;
      }
      (*out_refs)[i].raw_bytes.assign(rem.data(), rem.data() + width);
      rem = rem.subspan(width);
    }

    if (!rem.empty()) {
      out_refs->clear();
      return false;
    }
    return true;
  }

  // V2: Global SoA delta_offsets, then widths, then transposed byte planes.
  for (uint64_t i = 0; i < entry_count; ++i) {
    uint64_t delta = 0;
    if (!ReadUleb128(rem, &delta)) {
      out_refs->clear();
      return false;
    }
    current_offset += delta;
    if (current_offset > UINT32_MAX) {
      out_refs->clear();
      return false;
    }
    (*out_refs)[i].offset = static_cast<offset_t>(current_offset);
  }

  uint64_t total_raw_bytes = 0;
  size_t count4 = 0;
  size_t count8 = 0;
  for (uint64_t i = 0; i < entry_count; ++i) {
    uint64_t width = 0;
    if (!ReadUleb128(rem, &width)) {
      out_refs->clear();
      return false;
    }
    if (width > UINT32_MAX ||
        static_cast<uint64_t>((*out_refs)[i].offset) + width > UINT32_MAX) {
      out_refs->clear();
      return false;
    }
    (*out_refs)[i].width = static_cast<offset_t>(width);
    total_raw_bytes += width;
    if (width == 4) {
      ++count4;
    } else if (width == 8) {
      ++count8;
    }
  }

  if (rem.size() != total_raw_bytes) {
    out_refs->clear();
    return false;
  }

  const uint8_t* ptr = rem.data();
  const uint8_t* plane4_0 = ptr;
  const uint8_t* plane4_1 = plane4_0 + count4;
  const uint8_t* plane4_2 = plane4_1 + count4;
  const uint8_t* plane4_3 = plane4_2 + count4;
  uint32_t prev4 = 0;
  size_t idx4 = 0;

  const uint8_t* plane8_0 = ptr + count4 * 4;
  uint64_t prev8 = 0;
  size_t idx8 = 0;

  const uint8_t* other_ptr = plane8_0 + count8 * 8;

  for (uint64_t i = 0; i < entry_count; ++i) {
    size_t width = (*out_refs)[i].width;
    (*out_refs)[i].raw_bytes.resize(width);
    if (width == 4) {
      uint32_t diff = static_cast<uint32_t>(plane4_0[idx4]) |
                      (static_cast<uint32_t>(plane4_1[idx4]) << 8) |
                      (static_cast<uint32_t>(plane4_2[idx4]) << 16) |
                      (static_cast<uint32_t>(plane4_3[idx4]) << 24);
      uint32_t val = prev4 + diff;
      prev4 = val;
      std::memcpy((*out_refs)[i].raw_bytes.data(), &val, 4);
      ++idx4;
    } else if (width == 8) {
      uint64_t diff = 0;
      for (size_t b = 0; b < 8; ++b) {
        diff |= static_cast<uint64_t>(plane8_0[b * count8 + idx8]) << (b * 8);
      }
      uint64_t val = prev8 + diff;
      prev8 = val;
      std::memcpy((*out_refs)[i].raw_bytes.data(), &val, 8);
      ++idx8;
    } else {
      std::memcpy((*out_refs)[i].raw_bytes.data(), other_ptr, width);
      other_ptr += width;
    }
  }

  return true;
}

status::Code SplitBinaryInPlace(MutableBufferView image,
                                std::vector<uint8_t>* serialized_refs) {
  if (serialized_refs == nullptr) {
    return status::kStatusInvalidParam;
  }
  serialized_refs->clear();
  ConstBufferView const_image(image.begin(), image.size());
  if (IsWasmBinary(const_image)) {
    return status::kStatusInvalidOldImage;
  }

  if (macho::IsFatBinary(const_image)) {
    std::vector<macho::FatSlice> slices;
    if (!macho::ParseFatHeader(const_image, &slices) || slices.empty()) {
      return status::kStatusInvalidOldImage;
    }

    std::vector<RefLoc> ref_locs;

    for (const auto& slice : slices) {
      if (slice.offset + slice.size > const_image.size()) {
        continue;
      }
      ConstBufferView slice_image = const_image[{
          static_cast<size_t>(slice.offset), static_cast<size_t>(slice.size)}];
      std::unique_ptr<Disassembler> disasm =
          MakeDisassemblerWithoutFallback(slice_image);
      if (!disasm) {
        continue;
      }
      bool is_arm64 = (disasm->GetExeType() == kExeTypeMachOArm64 ||
                       disasm->GetExeType() == kExeTypeElfAArch64);

      for (const auto& group : disasm->MakeReferenceGroups()) {
        auto reader = group.GetReader(disasm.get());
        for (auto ref = reader->GetNext(); ref.has_value();
             ref = reader->GetNext()) {
          offset_t loc_in_slice = ref->location;
          offset_t width = group.width();
          if (static_cast<uint64_t>(loc_in_slice) + width <= slice.size) {
            offset_t global_offset =
                static_cast<offset_t>(slice.offset + loc_in_slice);
            ref_locs.push_back({global_offset, width, is_arm64 && width == 4});
          }
        }
      }
    }

    if (ref_locs.empty()) {
      return status::kStatusInvalidOldImage;
    }

    MergeRefLocs(&ref_locs);

    std::vector<RefLoc> valid_locs;
    valid_locs.reserve(ref_locs.size());
    for (const auto& loc : ref_locs) {
      if (static_cast<uint64_t>(loc.offset) + loc.width <= image.size()) {
        valid_locs.push_back(loc);
      }
    }

    uint8_t pool_type = 4;  // Mach-O Universal
    SerializeRefsFromLocs(pool_type, const_image, valid_locs, serialized_refs);

    for (const auto& loc : valid_locs) {
      if (loc.is_aarch64_insn && loc.width == 4) {
        MaskAArch64InsnImmediate(image.begin() + loc.offset);
      } else {
        std::memset(image.begin() + loc.offset, 0x00, loc.width);
      }
    }
    return status::kStatusSuccess;
  }

  std::unique_ptr<Disassembler> disasm =
      MakeDisassemblerWithoutFallback(const_image);
  std::vector<RefLoc> ref_locs;
  uint8_t pool_type = 2;  // ELF or fallback default
  if (disasm) {
    ExecutableType exe_type = disasm->GetExeType();
    pool_type = GetPoolTypeFromExeType(exe_type);
    bool is_arm64 =
        (exe_type == kExeTypeElfAArch64 || exe_type == kExeTypeMachOArm64);
    for (const auto& group : disasm->MakeReferenceGroups()) {
      auto reader = group.GetReader(disasm.get());
      for (auto ref = reader->GetNext(); ref.has_value();
           ref = reader->GetNext()) {
        offset_t offset = ref->location;
        offset_t width = group.width();
        if (static_cast<uint64_t>(offset) + width <= const_image.size()) {
          ref_locs.push_back({offset, width, is_arm64 && width == 4});
        }
      }
    }
  }

  // Extract fine-grained virtual addresses from ELF DWARF debug sections (.debug_*) and .symtab
  ExtractElfDebugAndSymbolSections(const_image, &ref_locs);

  if (ref_locs.empty()) {
    return status::kStatusInvalidOldImage;
  }

  MergeRefLocs(&ref_locs);

  std::vector<RefLoc> valid_locs;
  valid_locs.reserve(ref_locs.size());
  for (const auto& loc : ref_locs) {
    if (static_cast<uint64_t>(loc.offset) + loc.width <= image.size()) {
      valid_locs.push_back(loc);
    }
  }

  SerializeRefsFromLocs(pool_type, const_image, valid_locs, serialized_refs);

  for (const auto& loc : valid_locs) {
    if (loc.is_aarch64_insn && loc.width == 4) {
      MaskAArch64InsnImmediate(image.begin() + loc.offset);
    } else {
      std::memset(image.begin() + loc.offset, 0x00, loc.width);
    }
  }

  return status::kStatusSuccess;
}

status::Code SplitBinary(ConstBufferView image,
                         std::vector<uint8_t>* skeleton,
                         std::vector<uint8_t>* serialized_refs) {
  if (skeleton == nullptr || serialized_refs == nullptr) {
    return status::kStatusInvalidParam;
  }
  if (IsWasmBinary(image)) {
    return SplitWasmBinary(image, skeleton, serialized_refs);
  }
  skeleton->assign(image.begin(), image.end());
  status::Code status = SplitBinaryInPlace(
      MutableBufferView(skeleton->data(), skeleton->size()), serialized_refs);
  if (status != status::kStatusSuccess) {
    skeleton->clear();
  }
  return status;
}

status::Code MergeBinaryInPlace(MutableBufferView skeleton,
                                ConstBufferView serialized_refs) {
  if (serialized_refs.empty()) {
    return status::kStatusSuccess;
  }

  if (serialized_refs.size() < sizeof(kMagicHeaderV1) + 1) {
    return status::kStatusPatchReadError;
  }

  bool is_v2 = false;
  if (std::memcmp(serialized_refs.begin(), kMagicHeaderV2,
                  sizeof(kMagicHeaderV2)) == 0) {
    is_v2 = true;
  } else if (std::memcmp(serialized_refs.begin(), kMagicHeaderV1,
                         sizeof(kMagicHeaderV1)) != 0) {
    return status::kStatusPatchReadError;
  }

  std::span<const uint8_t> rem =
      serialized_refs.to_std_span().subspan(sizeof(kMagicHeaderV1) + 1);

  uint64_t entry_count = 0;
  if (!ReadUleb128(rem, &entry_count)) {
    return status::kStatusPatchReadError;
  }

  if (entry_count > rem.size()) {
    return status::kStatusPatchReadError;
  }

  std::vector<RefLoc> locs(entry_count);
  uint64_t current_offset = 0;
  uint64_t total_raw_bytes = 0;
  size_t count4 = 0;
  size_t count8 = 0;

  if (!is_v2) {
    for (uint64_t i = 0; i < entry_count; ++i) {
      uint64_t delta = 0;
      if (!ReadUleb128(rem, &delta)) {
        return status::kStatusPatchReadError;
      }
      uint64_t width = 0;
      if (!ReadUleb128(rem, &width)) {
        return status::kStatusPatchReadError;
      }
      current_offset += delta;
      if (current_offset > UINT32_MAX || width > UINT32_MAX ||
          current_offset + width > skeleton.size()) {
        return status::kStatusPatchReadError;
      }
      locs[i].offset = static_cast<offset_t>(current_offset);
      locs[i].width = static_cast<offset_t>(width);
      total_raw_bytes += width;
    }

    if (rem.size() != total_raw_bytes) {
      return status::kStatusPatchReadError;
    }

    uint8_t* out_base = skeleton.begin();
    const uint8_t* ptr = rem.data();
    for (uint64_t i = 0; i < entry_count; ++i) {
      size_t width = locs[i].width;
      std::memcpy(out_base + locs[i].offset, ptr, width);
      ptr += width;
    }
    return status::kStatusSuccess;
  }

  // V2: Global SoA delta_offsets, then widths, then transposed byte planes.
  for (uint64_t i = 0; i < entry_count; ++i) {
    uint64_t delta = 0;
    if (!ReadUleb128(rem, &delta)) {
      return status::kStatusPatchReadError;
    }
    current_offset += delta;
    if (current_offset > UINT32_MAX) {
      return status::kStatusPatchReadError;
    }
    locs[i].offset = static_cast<offset_t>(current_offset);
  }

  for (uint64_t i = 0; i < entry_count; ++i) {
    uint64_t width = 0;
    if (!ReadUleb128(rem, &width)) {
      return status::kStatusPatchReadError;
    }
    if (width > UINT32_MAX ||
        static_cast<uint64_t>(locs[i].offset) + width > skeleton.size()) {
      return status::kStatusPatchReadError;
    }
    locs[i].width = static_cast<offset_t>(width);
    total_raw_bytes += width;
    if (width == 4) {
      ++count4;
    } else if (width == 8) {
      ++count8;
    }
  }

  if (rem.size() != total_raw_bytes) {
    return status::kStatusPatchReadError;
  }

  uint8_t* out_base = skeleton.begin();
  const uint8_t* ptr = rem.data();

  const uint8_t* plane4_0 = ptr;
  const uint8_t* plane4_1 = plane4_0 + count4;
  const uint8_t* plane4_2 = plane4_1 + count4;
  const uint8_t* plane4_3 = plane4_2 + count4;
  uint32_t prev4 = 0;
  size_t idx4 = 0;

  const uint8_t* plane8_0 = ptr + count4 * 4;
  uint64_t prev8 = 0;
  size_t idx8 = 0;

  const uint8_t* other_ptr = plane8_0 + count8 * 8;

  for (uint64_t i = 0; i < entry_count; ++i) {
    size_t width = locs[i].width;
    uint8_t* dst = out_base + locs[i].offset;
    if (width == 4) {
      uint32_t diff = static_cast<uint32_t>(plane4_0[idx4]) |
                      (static_cast<uint32_t>(plane4_1[idx4]) << 8) |
                      (static_cast<uint32_t>(plane4_2[idx4]) << 16) |
                      (static_cast<uint32_t>(plane4_3[idx4]) << 24);
      uint32_t val = prev4 + diff;
      prev4 = val;
      std::memcpy(dst, &val, 4);
      ++idx4;
    } else if (width == 8) {
      uint64_t diff = 0;
      for (size_t b = 0; b < 8; ++b) {
        diff |= static_cast<uint64_t>(plane8_0[b * count8 + idx8]) << (b * 8);
      }
      uint64_t val = prev8 + diff;
      prev8 = val;
      std::memcpy(dst, &val, 8);
      ++idx8;
    } else {
      std::memcpy(dst, other_ptr, width);
      other_ptr += width;
    }
  }

  return status::kStatusSuccess;
}

status::Code MergeBinary(ConstBufferView skeleton,
                         ConstBufferView serialized_refs,
                         std::vector<uint8_t>* output) {
  if (output == nullptr) {
    return status::kStatusInvalidParam;
  }
  if (IsWasmRefs(serialized_refs)) {
    return MergeWasmBinary(skeleton, serialized_refs, output);
  }
  output->assign(skeleton.begin(), skeleton.end());
  status::Code status = MergeBinaryInPlace(
      MutableBufferView(output->data(), output->size()), serialized_refs);
  if (status != status::kStatusSuccess) {
    output->clear();
  }
  return status;
}

}  // namespace zucchini
