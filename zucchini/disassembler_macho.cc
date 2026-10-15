// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "components/zucchini/disassembler_macho.h"

#include <cstring>
#include <utility>

#include "base/numerics/safe_conversions.h"

namespace zucchini {

const char MachOX64Traits::kExeTypeString[] = "Mach-O x64";
const char MachOArm64Traits::kExeTypeString[] = "Mach-O ARM64";

/******** DisassemblerMachO ********/

template <class TRAITS>
DisassemblerMachO<TRAITS>::DisassemblerMachO() : Disassembler(2) {}

template <class TRAITS>
DisassemblerMachO<TRAITS>::~DisassemblerMachO() = default;

// static
// static
template <class TRAITS>
bool DisassemblerMachO<TRAITS>::QuickDetect(ConstBufferView image) {
  if (image.size() < sizeof(macho::mach_header_64)) {
    return false;
  }
  uint32_t magic = image.read<uint32_t>(0);
  if (magic == macho::kMhMagic64) {
    uint32_t cputype = image.read<uint32_t>(4);
    return cputype == Traits::kCpuType;
  } else if (magic == macho::kMhCigam64) {
    uint32_t cputype = macho::ReadBe32(image.begin() + 4);
    return cputype == Traits::kCpuType;
  }
  return false;
}

template <class TRAITS>
bool DisassemblerMachO<TRAITS>::Parse(ConstBufferView image) {
  image_ = image;
  if (!ParseHeader()) {
    return false;
  }
  if (!ParseLoadCommands()) {
    return false;
  }
  ExtractFixupsAndRelocations();
  for (const auto& sec : exec_sections_) {
    ParseExecSection(sec);
  }
  PostProcessRel32();
  return true;
}

template <class TRAITS>
bool DisassemblerMachO<TRAITS>::ParseHeader() {
  if (image_.size() < sizeof(macho::mach_header_64)) {
    return false;
  }
  header_ = image_.read<macho::mach_header_64>(0);
  if (header_.magic == macho::kMhCigam64) {
    header_.cputype = macho::ReadBe32(reinterpret_cast<const uint8_t*>(&header_.cputype));
    header_.cpusubtype = macho::ReadBe32(reinterpret_cast<const uint8_t*>(&header_.cpusubtype));
    header_.filetype = macho::ReadBe32(reinterpret_cast<const uint8_t*>(&header_.filetype));
    header_.ncmds = macho::ReadBe32(reinterpret_cast<const uint8_t*>(&header_.ncmds));
    header_.sizeofcmds = macho::ReadBe32(reinterpret_cast<const uint8_t*>(&header_.sizeofcmds));
    header_.flags = macho::ReadBe32(reinterpret_cast<const uint8_t*>(&header_.flags));
  } else if (header_.magic != macho::kMhMagic64) {
    return false;
  }
  if (header_.cputype != Traits::kCpuType) {
    return false;
  }
  if (sizeof(macho::mach_header_64) + header_.sizeofcmds > image_.size()) {
    return false;
  }
  return true;
}

template <class TRAITS>
bool DisassemblerMachO<TRAITS>::ParseLoadCommands() {
  offset_t cmd_offset = sizeof(macho::mach_header_64);
  offset_t cmd_bound = cmd_offset + header_.sizeofcmds;

  std::vector<AddressTranslator::Unit> units;
  base_vmaddr_ = 0;
  bool found_base = false;

  for (uint32_t i = 0; i < header_.ncmds && cmd_offset + sizeof(macho::load_command) <= cmd_bound; ++i) {
    auto cmd = image_.read<macho::load_command>(cmd_offset);
    if (cmd.cmdsize < sizeof(macho::load_command) || cmd_offset + cmd.cmdsize > cmd_bound) {
      break;
    }

    if (cmd.cmd == macho::LC_SEGMENT_64) {
      if (cmd_offset + sizeof(macho::segment_command_64) <= cmd_bound) {
        auto seg = image_.read<macho::segment_command_64>(cmd_offset);
        segments_.push_back(seg);

        if (!found_base && seg.filesize > 0 && std::strncmp(seg.segname, "__PAGEZERO", 10) != 0) {
          base_vmaddr_ = seg.vmaddr;
          found_base = true;
        }

        offset_t sec_offset = cmd_offset + sizeof(macho::segment_command_64);
        for (uint32_t s = 0; s < seg.nsects; ++s) {
          if (sec_offset + sizeof(macho::section_64) > cmd_bound) break;
          auto sec = image_.read<macho::section_64>(sec_offset);
          sections_.push_back(sec);

          if (sec.size > 0 && sec.offset + sec.size <= image_.size()) {
            if ((sec.flags & 0x80000400) != 0 ||
                (std::strncmp(sec.segname, "__TEXT", 6) == 0 && std::strncmp(sec.sectname, "__text", 6) == 0)) {
              exec_sections_.push_back(sec);
            }
          }
          sec_offset += sizeof(macho::section_64);
        }
      }
    } else if (cmd.cmd == macho::LC_DYLD_CHAINED_FIXUPS) {
      if (cmd_offset + sizeof(macho::linkedit_data_command) <= cmd_bound) {
        auto linkedit = image_.read<macho::linkedit_data_command>(cmd_offset);
        has_chained_fixups_ = true;
        chained_fixup_off_ = linkedit.dataoff;
        chained_fixup_size_ = linkedit.datasize;
      }
    } else if (cmd.cmd == macho::LC_DYLD_INFO || cmd.cmd == macho::LC_DYLD_INFO_ONLY) {
      if (cmd_offset + sizeof(macho::dyld_info_command) <= cmd_bound) {
        auto dyld_info = image_.read<macho::dyld_info_command>(cmd_offset);
        dyld_rebase_off_ = dyld_info.rebase_off;
        dyld_rebase_size_ = dyld_info.rebase_size;
      }
    } else if (cmd.cmd == macho::LC_SYMTAB) {
      if (cmd_offset + sizeof(macho::symtab_command) <= cmd_bound) {
        auto symtab = image_.read<macho::symtab_command>(cmd_offset);
        symoff_ = symtab.symoff;
        nsyms_ = symtab.nsyms;
      }
    }

    cmd_offset += cmd.cmdsize;
  }

  offset_t offset_bound = sizeof(macho::mach_header_64) + header_.sizeofcmds;
  if (symoff_ > 0 && nsyms_ > 0) {
    uint64_t sym_end = static_cast<uint64_t>(symoff_) +
                       static_cast<uint64_t>(nsyms_) * sizeof(macho::nlist_64);
    if (sym_end <= image_.size()) {
      offset_bound = std::max(offset_bound, static_cast<offset_t>(sym_end));
    }
  }
  for (const auto& seg : segments_) {
    if (std::strncmp(seg.segname, "__PAGEZERO", 10) == 0) continue;
    if (seg.fileoff + seg.filesize <= image_.size()) {
      offset_bound = std::max(offset_bound, static_cast<offset_t>(seg.fileoff + seg.filesize));
    }
    if (seg.nsects == 0 && seg.filesize > 0) {
      rva_t rva = static_cast<rva_t>(seg.vmaddr >= base_vmaddr_ ? (seg.vmaddr - base_vmaddr_) : seg.vmaddr);
      units.push_back({static_cast<offset_t>(seg.fileoff),
                       static_cast<offset_t>(seg.filesize),
                       rva,
                       static_cast<rva_t>(seg.vmsize)});
    }
  }

  for (const auto& sec : sections_) {
    if (sec.size > 0 && sec.addr >= base_vmaddr_) {
      rva_t rva = static_cast<rva_t>(sec.addr - base_vmaddr_);
      uint32_t sec_type = sec.flags & 0xFF;
      offset_t offset_size = (sec_type == 1 || sec.offset == 0) ? 0 : static_cast<offset_t>(sec.size);
      if (offset_size == 0 || sec.offset + offset_size <= image_.size()) {
        units.push_back({sec.offset,
                         offset_size,
                         rva,
                         static_cast<rva_t>(sec.size)});
      }
    }
  }

  if (translator_.Initialize(std::move(units)) != AddressTranslator::kSuccess) {
    return false;
  }

  if (offset_bound > 0 && offset_bound <= image_.size()) {
    image_.shrink(offset_bound);
  }
  return true;
}

template <class TRAITS>
void DisassemblerMachO<TRAITS>::ExtractFixupsAndRelocations() {
  if (has_chained_fixups_ && chained_fixup_size_ > 0) {
    ParseDyldChainedFixups(image_, chained_fixup_off_, chained_fixup_size_, segments_, &reloc_locations_);
  }
  if (dyld_rebase_size_ > 0) {
    ParseDyldRebaseInfo(image_, dyld_rebase_off_, dyld_rebase_size_, segments_, &reloc_locations_);
  }
  ParseSectionRelocations(image_, sections_, &reloc_locations_);

  if (symoff_ > 0 && nsyms_ > 0 &&
      static_cast<uint64_t>(symoff_) + static_cast<uint64_t>(nsyms_) * sizeof(macho::nlist_64) <= image_.size()) {
    for (uint32_t i = 0; i < nsyms_; ++i) {
      offset_t sym_pos = symoff_ + i * sizeof(macho::nlist_64);
      auto sym = image_.read<macho::nlist_64>(sym_pos);
      if ((sym.n_type & 0x0e) == 0x0e && sym.n_value >= base_vmaddr_ && sym.n_value != 0) {
        reloc_locations_.push_back(sym_pos + offsetof(macho::nlist_64, n_value));
      }
    }
  }

  std::sort(reloc_locations_.begin(), reloc_locations_.end());
  auto last = std::unique(reloc_locations_.begin(), reloc_locations_.end());
  reloc_locations_.erase(last, reloc_locations_.end());
}

template <class TRAITS>
std::unique_ptr<ReferenceReader> DisassemblerMachO<TRAITS>::MakeReadRelocs(offset_t lo, offset_t hi) {
  return std::make_unique<RelocReaderMachO>(
      image_, lo, hi, reloc_locations_, translator_, base_vmaddr_, has_chained_fixups_);
}

template <class TRAITS>
std::unique_ptr<ReferenceWriter> DisassemblerMachO<TRAITS>::MakeWriteRelocs(MutableBufferView image) {
  return std::make_unique<RelocWriterMachO>(
      image, translator_, base_vmaddr_, has_chained_fixups_);
}

template class DisassemblerMachO<MachOX64Traits>;
template class DisassemblerMachO<MachOArm64Traits>;

/******** DisassemblerMachOX64 ********/

DisassemblerMachOX64::DisassemblerMachOX64() = default;
DisassemblerMachOX64::~DisassemblerMachOX64() = default;

std::vector<ReferenceGroup> DisassemblerMachOX64::MakeReferenceGroups() const {
  return {
      {ReferenceTypeTraits{sizeof(uint64_t),
                           TypeTag(MachOX64ReferenceType::kReloc),
                           PoolTag(MachOReferencePool::kPoolReloc)},
       &DisassemblerMachOX64::MakeReadRelocs,
       &DisassemblerMachOX64::MakeWriteRelocs},
      {ReferenceTypeTraits{4,
                           TypeTag(MachOX64ReferenceType::kRel32),
                           PoolTag(MachOReferencePool::kPoolRel32)},
       &DisassemblerMachOX64::MakeReadRel32,
       &DisassemblerMachOX64::MakeWriteRel32},
  };
}

void DisassemblerMachOX64::ParseExecSection(const macho::section_64& section) {
  constexpr int kAbsWidth = 8;
  rva_t start_rva = static_cast<rva_t>(section.addr >= base_vmaddr_ ? (section.addr - base_vmaddr_) : section.addr);
  rva_t end_rva = static_cast<rva_t>(start_rva + section.size);

  AddressTranslator::RvaToOffsetCache target_rva_checker(translator_);

  ConstBufferView region(image_.begin() + section.offset, section.size);
  Abs32GapFinder gap_finder(image_, region, reloc_locations_, kAbsWidth);
  Rel32FinderX64 rel_finder(image_, translator_);

  while (gap_finder.FindNext()) {
    rel_finder.SetRegion(gap_finder.GetGap());
    while (rel_finder.FindNext()) {
      auto rel32 = rel_finder.GetRel32();
      if (target_rva_checker.IsValid(rel32.target_rva) &&
          (rel32.can_point_outside_section ||
           (start_rva <= rel32.target_rva && rel32.target_rva < end_rva))) {
        rel_finder.Accept();
        rel32_locations_.push_back(rel32.location);
      }
    }
  }
}

void DisassemblerMachOX64::PostProcessRel32() {
  rel32_locations_.shrink_to_fit();
  std::sort(rel32_locations_.begin(), rel32_locations_.end());
}

std::unique_ptr<ReferenceReader> DisassemblerMachOX64::MakeReadRel32(offset_t lo, offset_t hi) {
  return std::make_unique<Rel32ReaderX86>(image_, lo, hi, &rel32_locations_, translator_);
}

std::unique_ptr<ReferenceWriter> DisassemblerMachOX64::MakeWriteRel32(MutableBufferView image) {
  return std::make_unique<Rel32WriterX86>(image, translator_);
}

/******** DisassemblerMachOArm64 ********/

DisassemblerMachOArm64::DisassemblerMachOArm64() = default;
DisassemblerMachOArm64::~DisassemblerMachOArm64() = default;

std::vector<ReferenceGroup> DisassemblerMachOArm64::MakeReferenceGroups() const {
  return {
      {ReferenceTypeTraits{sizeof(uint64_t),
                           TypeTag(MachOArm64ReferenceType::kReloc),
                           PoolTag(MachOReferencePool::kPoolReloc)},
       &DisassemblerMachOArm64::MakeReadRelocs,
       &DisassemblerMachOArm64::MakeWriteRelocs},
      {ReferenceTypeTraits{4,
                           TypeTag(MachOArm64ReferenceType::kRel32_Immd14),
                           PoolTag(MachOReferencePool::kPoolRel32)},
       &DisassemblerMachOArm64::MakeReadRel32<AArch64Rel32Translator::AddrTraits_Immd14>,
       &DisassemblerMachOArm64::MakeWriteRel32<AArch64Rel32Translator::AddrTraits_Immd14>,
       &DisassemblerMachOArm64::MakeMixRel32<AArch64Rel32Translator::AddrTraits_Immd14>},
      {ReferenceTypeTraits{4,
                           TypeTag(MachOArm64ReferenceType::kRel32_Immd19),
                           PoolTag(MachOReferencePool::kPoolRel32)},
       &DisassemblerMachOArm64::MakeReadRel32<AArch64Rel32Translator::AddrTraits_Immd19>,
       &DisassemblerMachOArm64::MakeWriteRel32<AArch64Rel32Translator::AddrTraits_Immd19>,
       &DisassemblerMachOArm64::MakeMixRel32<AArch64Rel32Translator::AddrTraits_Immd19>},
      {ReferenceTypeTraits{4,
                           TypeTag(MachOArm64ReferenceType::kRel32_Immd26),
                           PoolTag(MachOReferencePool::kPoolRel32)},
       &DisassemblerMachOArm64::MakeReadRel32<AArch64Rel32Translator::AddrTraits_Immd26>,
       &DisassemblerMachOArm64::MakeWriteRel32<AArch64Rel32Translator::AddrTraits_Immd26>,
       &DisassemblerMachOArm64::MakeMixRel32<AArch64Rel32Translator::AddrTraits_Immd26>},
      {ReferenceTypeTraits{4,
                           TypeTag(MachOArm64ReferenceType::kRel32_Immd21),
                           PoolTag(MachOReferencePool::kPoolRel32)},
       &DisassemblerMachOArm64::MakeReadRel32<AArch64Rel32Translator::AddrTraits_Immd21>,
       &DisassemblerMachOArm64::MakeWriteRel32<AArch64Rel32Translator::AddrTraits_Immd21>,
       &DisassemblerMachOArm64::MakeMixRel32<AArch64Rel32Translator::AddrTraits_Immd21>},
  };
}

void DisassemblerMachOArm64::ParseExecSection(const macho::section_64& section) {
  constexpr int kAbsWidth = 8;
  AddressTranslator::RvaToOffsetCache target_rva_checker(translator_);

  ConstBufferView region(image_.begin() + section.offset, section.size);
  Abs32GapFinder gap_finder(image_, region, reloc_locations_, kAbsWidth);
  Rel32FinderAArch64 rel_finder(image_, translator_);

  while (gap_finder.FindNext()) {
    rel_finder.SetRegion(gap_finder.GetGap());
    while (rel_finder.FindNext()) {
      const auto& rel32 = rel_finder.GetRel32();
      if (target_rva_checker.IsValid(rel32.target_rva)) {
        rel_finder.Accept();
        rel32_locations_table_[rel32.type].push_back(rel32.location);
      }
    }
  }
}

void DisassemblerMachOArm64::PostProcessRel32() {
  for (int type = 0; type < AArch64Rel32Translator::NUM_ADDR_TYPE; ++type) {
    std::sort(rel32_locations_table_[type].begin(), rel32_locations_table_[type].end());
    rel32_locations_table_[type].shrink_to_fit();
  }
}

template <class ADDR_TRAITS>
std::unique_ptr<ReferenceReader> DisassemblerMachOArm64::MakeReadRel32(offset_t lower, offset_t upper) {
  return std::make_unique<Rel32ReaderArm<ADDR_TRAITS>>(
      translator_, image_, rel32_locations_table_[ADDR_TRAITS::addr_type], lower, upper);
}

template <class ADDR_TRAITS>
std::unique_ptr<ReferenceWriter> DisassemblerMachOArm64::MakeWriteRel32(MutableBufferView image) {
  return std::make_unique<Rel32WriterArm<ADDR_TRAITS>>(translator_, image);
}

template <class ADDR_TRAITS>
std::unique_ptr<ReferenceMixer> DisassemblerMachOArm64::MakeMixRel32(ConstBufferView old_image, ConstBufferView new_image) {
  return std::make_unique<Rel32MixerArm<ADDR_TRAITS>>(old_image, new_image);
}

}  // namespace zucchini
