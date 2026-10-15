// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_DISASSEMBLER_DWARF_H_
#define COMPONENTS_ZUCCHINI_DISASSEMBLER_DWARF_H_

#include <stddef.h>
#include <stdint.h>

#include <map>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "components/zucchini/buffer_view.h"
#include "components/zucchini/disassembler.h"
#include "components/zucchini/image_utils.h"
#include "components/zucchini/type_dwarf.h"
#include "components/zucchini/type_macho.h"

namespace zucchini {

class DisassemblerDwarf : public Disassembler {
 public:
  static constexpr uint16_t kVersion = 1;

  enum ReferencePool : uint8_t {
    kPoolUuid,
    kPoolDwarfAddr64,
    kPoolDwarfAddr32,
  };

  enum ReferenceType : uint8_t {
    kTypeUuid128,
    kTypeDwarfAddr64,
    kTypeDwarfAddr32,
  };

  DisassemblerDwarf();
  DisassemblerDwarf(const DisassemblerDwarf&) = delete;
  const DisassemblerDwarf& operator=(const DisassemblerDwarf&) = delete;
  ~DisassemblerDwarf() override;

  static bool QuickDetect(ConstBufferView image);

  ExecutableType GetExeType() const override;
  std::string GetExeTypeString() const override;
  std::vector<ReferenceGroup> MakeReferenceGroups() const override;

  std::unique_ptr<ReferenceReader> MakeReadUuid128(offset_t lo, offset_t hi);
  std::unique_ptr<ReferenceReader> MakeReadAddr64(offset_t lo, offset_t hi);
  std::unique_ptr<ReferenceReader> MakeReadAddr32(offset_t lo, offset_t hi);

  std::unique_ptr<ReferenceWriter> MakeWriteRefs(MutableBufferView image);

 private:
  friend Disassembler;

  bool Parse(ConstBufferView image) override;
  void ParseDebugLine(ConstBufferView section);
  void ParseDebugInfo(ConstBufferView info_section, ConstBufferView abbrev_section);
  void ParseDebugRanges(ConstBufferView section);
  void ParseDebugLoc(ConstBufferView section);
  void ParseDebugAranges(ConstBufferView section);

  macho::mach_header_64 header_ = {};
  std::vector<offset_t> refs_16_;
  std::vector<offset_t> refs_8_;
  std::vector<offset_t> refs_4_;
};

}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_DISASSEMBLER_DWARF_H_
