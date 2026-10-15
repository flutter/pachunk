// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_DISASSEMBLER_MACHO_H_
#define COMPONENTS_ZUCCHINI_DISASSEMBLER_MACHO_H_

#include <stdint.h>

#include <algorithm>
#include <array>
#include <deque>
#include <memory>
#include <string>
#include <vector>

#include "components/zucchini/address_translator.h"
#include "components/zucchini/arm_utils.h"
#include "components/zucchini/buffer_view.h"
#include "components/zucchini/disassembler.h"
#include "components/zucchini/image_utils.h"
#include "components/zucchini/rel32_finder.h"
#include "components/zucchini/rel32_utils.h"
#include "components/zucchini/reloc_macho.h"
#include "components/zucchini/type_macho.h"

namespace zucchini {

struct MachOReferencePool {
  enum : uint8_t {
    kPoolReloc,
    kPoolRel32,
  };
};

struct MachOX64ReferenceType {
  enum : uint8_t {
    kReloc,  // kPoolReloc
    kRel32,  // kPoolRel32
    kTypeCount
  };
};

struct MachOArm64ReferenceType {
  enum : uint8_t {
    kReloc,  // kPoolReloc
    kRel32_Immd14,  // kPoolRel32
    kRel32_Immd19,
    kRel32_Immd26,
    kRel32_Immd21,
    kTypeCount
  };
};

struct MachOX64Traits {
  static constexpr uint16_t kVersion = 1;
  static constexpr Bitness kBitness = kBit64;
  static constexpr ExecutableType kExeType = kExeTypeMachOX64;
  static const char kExeTypeString[];
  static constexpr uint32_t kCpuType = macho::kCpuTypeX86_64;
  enum : uint32_t { kVAWidth = 8 };
  using Rel32FinderUse = Rel32FinderX64;
};

struct MachOArm64Traits {
  static constexpr uint16_t kVersion = 1;
  static constexpr Bitness kBitness = kBit64;
  static constexpr ExecutableType kExeType = kExeTypeMachOArm64;
  static const char kExeTypeString[];
  static constexpr uint32_t kCpuType = macho::kCpuTypeArm64;
  enum : uint32_t { kVAWidth = 8 };
  using ArmReferenceType = MachOArm64ReferenceType;
  using Rel32FinderUse = Rel32FinderAArch64;
};

// Base disassembler for 64-bit Mach-O binaries.
template <class TRAITS>
class DisassemblerMachO : public Disassembler {
 public:
  using Traits = TRAITS;
  static constexpr uint16_t kVersion = Traits::kVersion;
  static bool QuickDetect(ConstBufferView image);

  DisassemblerMachO(const DisassemblerMachO&) = delete;
  const DisassemblerMachO& operator=(const DisassemblerMachO&) = delete;
  ~DisassemblerMachO() override;

  ExecutableType GetExeType() const override { return Traits::kExeType; }
  std::string GetExeTypeString() const override { return Traits::kExeTypeString; }
  std::vector<ReferenceGroup> MakeReferenceGroups() const override = 0;

  std::unique_ptr<ReferenceReader> MakeReadRelocs(offset_t lo, offset_t hi);
  std::unique_ptr<ReferenceWriter> MakeWriteRelocs(MutableBufferView image);

  const AddressTranslator& translator() const { return translator_; }
  uint64_t base_vmaddr() const { return base_vmaddr_; }

 protected:
  friend Disassembler;

  DisassemblerMachO();
  bool Parse(ConstBufferView image) override;

  bool ParseHeader();
  bool ParseLoadCommands();
  void ExtractFixupsAndRelocations();

  virtual void ParseExecSection(const macho::section_64& section) = 0;
  virtual void PostProcessRel32() = 0;

  macho::mach_header_64 header_ = {};
  std::vector<macho::segment_command_64> segments_;
  std::vector<macho::section_64> sections_;
  std::vector<macho::section_64> exec_sections_;

  uint64_t base_vmaddr_ = 0;
  AddressTranslator translator_;
  std::deque<offset_t> reloc_locations_;
  bool has_chained_fixups_ = false;
  offset_t chained_fixup_off_ = 0;
  offset_t chained_fixup_size_ = 0;
  offset_t dyld_rebase_off_ = 0;
  offset_t dyld_rebase_size_ = 0;
  offset_t symoff_ = 0;
  uint32_t nsyms_ = 0;
};

// Disassembler for Mach-O x86_64.
class DisassemblerMachOX64 : public DisassemblerMachO<MachOX64Traits> {
 public:
  using Traits = MachOX64Traits;
  DisassemblerMachOX64();
  DisassemblerMachOX64(const DisassemblerMachOX64&) = delete;
  const DisassemblerMachOX64& operator=(const DisassemblerMachOX64&) = delete;
  ~DisassemblerMachOX64() override;

  std::vector<ReferenceGroup> MakeReferenceGroups() const override;

  void ParseExecSection(const macho::section_64& section) override;
  void PostProcessRel32() override;

  std::unique_ptr<ReferenceReader> MakeReadRel32(offset_t lo, offset_t hi);
  std::unique_ptr<ReferenceWriter> MakeWriteRel32(MutableBufferView image);

 private:
  std::deque<offset_t> rel32_locations_;
};

// Disassembler for Mach-O ARM64.
class DisassemblerMachOArm64 : public DisassemblerMachO<MachOArm64Traits> {
 public:
  using Traits = MachOArm64Traits;
  DisassemblerMachOArm64();
  DisassemblerMachOArm64(const DisassemblerMachOArm64&) = delete;
  const DisassemblerMachOArm64& operator=(const DisassemblerMachOArm64&) = delete;
  ~DisassemblerMachOArm64() override;

  std::vector<ReferenceGroup> MakeReferenceGroups() const override;

  void ParseExecSection(const macho::section_64& section) override;
  void PostProcessRel32() override;

  template <class ADDR_TRAITS>
  std::unique_ptr<ReferenceReader> MakeReadRel32(offset_t lower, offset_t upper);
  template <class ADDR_TRAITS>
  std::unique_ptr<ReferenceWriter> MakeWriteRel32(MutableBufferView image);
  template <class ADDR_TRAITS>
  std::unique_ptr<ReferenceMixer> MakeMixRel32(ConstBufferView old_image,
                                               ConstBufferView new_image);

 private:
  std::array<std::deque<offset_t>, AArch64Rel32Translator::NUM_ADDR_TYPE>
      rel32_locations_table_;
};

}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_DISASSEMBLER_MACHO_H_
