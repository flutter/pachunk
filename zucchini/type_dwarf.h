// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_TYPE_DWARF_H_
#define COMPONENTS_ZUCCHINI_TYPE_DWARF_H_

#include <stddef.h>
#include <stdint.h>

namespace zucchini {
namespace dwarf {

// Standard DWARF Tag constants
constexpr uint32_t DW_TAG_compile_unit = 0x11;
constexpr uint32_t DW_TAG_subprogram = 0x2e;

// Standard DWARF Attribute constants
constexpr uint32_t DW_AT_low_pc = 0x11;
constexpr uint32_t DW_AT_high_pc = 0x12;
constexpr uint32_t DW_AT_ranges = 0x55;

// Standard DWARF Form constants
constexpr uint32_t DW_FORM_addr = 0x01;
constexpr uint32_t DW_FORM_block2 = 0x03;
constexpr uint32_t DW_FORM_block4 = 0x04;
constexpr uint32_t DW_FORM_data2 = 0x05;
constexpr uint32_t DW_FORM_data4 = 0x06;
constexpr uint32_t DW_FORM_data8 = 0x07;
constexpr uint32_t DW_FORM_string = 0x08;
constexpr uint32_t DW_FORM_block = 0x09;
constexpr uint32_t DW_FORM_block1 = 0x0a;
constexpr uint32_t DW_FORM_data1 = 0x0b;
constexpr uint32_t DW_FORM_flag = 0x0c;
constexpr uint32_t DW_FORM_sdata = 0x0d;
constexpr uint32_t DW_FORM_strp = 0x0e;
constexpr uint32_t DW_FORM_udata = 0x0f;
constexpr uint32_t DW_FORM_ref_addr = 0x10;
constexpr uint32_t DW_FORM_ref1 = 0x11;
constexpr uint32_t DW_FORM_ref2 = 0x12;
constexpr uint32_t DW_FORM_ref4 = 0x13;
constexpr uint32_t DW_FORM_ref8 = 0x14;
constexpr uint32_t DW_FORM_ref_udata = 0x15;
constexpr uint32_t DW_FORM_indirect = 0x16;
constexpr uint32_t DW_FORM_sec_offset = 0x17;
constexpr uint32_t DW_FORM_exprloc = 0x18;
constexpr uint32_t DW_FORM_flag_present = 0x19;
constexpr uint32_t DW_FORM_strx = 0x1a;
constexpr uint32_t DW_FORM_addrx = 0x1b;
constexpr uint32_t DW_FORM_ref_sup4 = 0x1c;
constexpr uint32_t DW_FORM_strp_sup = 0x1d;
constexpr uint32_t DW_FORM_data16 = 0x1e;
constexpr uint32_t DW_FORM_line_strp = 0x1f;
constexpr uint32_t DW_FORM_ref_sig8 = 0x20;
constexpr uint32_t DW_FORM_implicit_const = 0x21;
constexpr uint32_t DW_FORM_loclistx = 0x22;
constexpr uint32_t DW_FORM_rnglistx = 0x23;
constexpr uint32_t DW_FORM_ref_sup8 = 0x24;
constexpr uint32_t DW_FORM_strx1 = 0x25;
constexpr uint32_t DW_FORM_strx2 = 0x26;
constexpr uint32_t DW_FORM_strx3 = 0x27;
constexpr uint32_t DW_FORM_strx4 = 0x28;
constexpr uint32_t DW_FORM_addrx1 = 0x29;
constexpr uint32_t DW_FORM_addrx2 = 0x2a;
constexpr uint32_t DW_FORM_addrx3 = 0x2b;
constexpr uint32_t DW_FORM_addrx4 = 0x2c;

// Standard DWARF Line Program Opcodes
constexpr uint8_t DW_LNS_copy = 1;
constexpr uint8_t DW_LNS_advance_pc = 2;
constexpr uint8_t DW_LNS_advance_line = 3;
constexpr uint8_t DW_LNS_set_file = 4;
constexpr uint8_t DW_LNS_set_column = 5;
constexpr uint8_t DW_LNS_negate_stmt = 6;
constexpr uint8_t DW_LNS_set_basic_block = 7;
constexpr uint8_t DW_LNS_const_add_pc = 8;
constexpr uint8_t DW_LNS_fixed_advance_pc = 9;
constexpr uint8_t DW_LNS_set_prologue_end = 10;
constexpr uint8_t DW_LNS_set_epilogue_begin = 11;
constexpr uint8_t DW_LNS_set_isa = 12;

// Extended DWARF Line Program Opcodes
constexpr uint8_t DW_LNE_end_sequence = 1;
constexpr uint8_t DW_LNE_set_address = 2;
constexpr uint8_t DW_LNE_define_file = 3;
constexpr uint8_t DW_LNE_set_discriminator = 4;

}  // namespace dwarf
}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_TYPE_DWARF_H_
