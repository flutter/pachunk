// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_RELOC_MACHO_H_
#define COMPONENTS_ZUCCHINI_RELOC_MACHO_H_

#include <stdint.h>

#include <deque>
#include <memory>
#include <optional>
#include <vector>

#include "components/zucchini/address_translator.h"
#include "components/zucchini/buffer_view.h"
#include "components/zucchini/image_utils.h"
#include "components/zucchini/type_macho.h"

namespace zucchini {

// Reader for Mach-O 64-bit relocations and fixups.
class RelocReaderMachO : public ReferenceReader {
 public:
  RelocReaderMachO(ConstBufferView image,
                   offset_t lo,
                   offset_t hi,
                   const std::deque<offset_t>& locations,
                   const AddressTranslator& translator,
                   uint64_t base_vmaddr,
                   bool is_chained_fixup = false);
  RelocReaderMachO(const RelocReaderMachO&) = delete;
  const RelocReaderMachO& operator=(const RelocReaderMachO&) = delete;
  ~RelocReaderMachO() override;

  std::optional<Reference> GetNext() override;

 private:
  ConstBufferView image_;
  offset_t hi_;
  std::deque<offset_t>::const_iterator cur_it_;
  std::deque<offset_t>::const_iterator end_it_;
  AddressTranslator::RvaToOffsetCache target_rva_to_offset_;
  uint64_t base_vmaddr_;
  bool is_chained_fixup_;
};

// Writer for Mach-O 64-bit relocations and fixups.
class RelocWriterMachO : public ReferenceWriter {
 public:
  RelocWriterMachO(MutableBufferView image,
                   const AddressTranslator& translator,
                   uint64_t base_vmaddr,
                   bool is_chained_fixup = false);
  RelocWriterMachO(const RelocWriterMachO&) = delete;
  const RelocWriterMachO& operator=(const RelocWriterMachO&) = delete;
  ~RelocWriterMachO() override;

  void PutNext(Reference ref) override;

 private:
  MutableBufferView image_;
  AddressTranslator::OffsetToRvaCache target_offset_to_rva_;
  uint64_t base_vmaddr_;
  bool is_chained_fixup_;
};

// Helper functions to parse dyld rebase info and chained fixups.
bool ParseDyldRebaseInfo(ConstBufferView image,
                         offset_t rebase_off,
                         offset_t rebase_size,
                         const std::vector<macho::segment_command_64>& segments,
                         std::deque<offset_t>* out_locations);

bool ParseDyldChainedFixups(ConstBufferView image,
                            offset_t fixup_off,
                            offset_t fixup_size,
                            const std::vector<macho::segment_command_64>& segments,
                            std::deque<offset_t>* out_locations);

bool ParseSectionRelocations(ConstBufferView image,
                             const std::vector<macho::section_64>& sections,
                             std::deque<offset_t>* out_locations);

}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_RELOC_MACHO_H_
