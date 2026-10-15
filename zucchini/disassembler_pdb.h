// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef COMPONENTS_ZUCCHINI_DISASSEMBLER_PDB_H_
#define COMPONENTS_ZUCCHINI_DISASSEMBLER_PDB_H_

#include <stddef.h>
#include <stdint.h>

#include <memory>
#include <string>
#include <vector>

#include "components/zucchini/buffer_view.h"
#include "components/zucchini/disassembler.h"
#include "components/zucchini/image_utils.h"
#include "components/zucchini/type_pdb.h"

namespace zucchini {

class DisassemblerPdb : public Disassembler {
 public:
  static constexpr uint16_t kVersion = 1;

  enum ReferencePool : uint8_t {
    kPoolGuid,
    kPoolAddr64,
    kPoolAddr32,
    kPoolAddr16,
  };

  enum ReferenceType : uint8_t {
    kTypeGuid128,
    kTypeAddr64,
    kTypeAddr32,
    kTypeAddr16,
  };

  DisassemblerPdb();
  DisassemblerPdb(const DisassemblerPdb&) = delete;
  const DisassemblerPdb& operator=(const DisassemblerPdb&) = delete;
  ~DisassemblerPdb() override;

  static bool QuickDetect(ConstBufferView image);

  ExecutableType GetExeType() const override;
  std::string GetExeTypeString() const override;
  std::vector<ReferenceGroup> MakeReferenceGroups() const override;

  std::unique_ptr<ReferenceReader> MakeReadGuid128(offset_t lo, offset_t hi);
  std::unique_ptr<ReferenceReader> MakeReadAddr64(offset_t lo, offset_t hi);
  std::unique_ptr<ReferenceReader> MakeReadAddr32(offset_t lo, offset_t hi);
  std::unique_ptr<ReferenceReader> MakeReadAddr16(offset_t lo, offset_t hi);

  std::unique_ptr<ReferenceWriter> MakeWriteRefs(MutableBufferView image);

 private:
  friend Disassembler;

  bool Parse(ConstBufferView image) override;
  offset_t TranslateStreamOffset(uint32_t stream_idx,
                                 uint32_t stream_offset,
                                 uint32_t ref_width = 4) const;
  std::vector<uint8_t> ReadStream(uint32_t stream_idx) const;
  void ScanSymbolRecords(uint32_t stream_idx, size_t start_off, size_t max_byte_len);

  pdb::SuperBlock super_block_ = {};
  uint32_t num_streams_ = 0;
  std::vector<uint32_t> stream_sizes_;
  std::vector<std::vector<uint32_t>> stream_blocks_;

  std::vector<offset_t> refs_16_;
  std::vector<offset_t> refs_8_;
  std::vector<offset_t> refs_4_;
  std::vector<offset_t> refs_2_;
};

}  // namespace zucchini

#endif  // COMPONENTS_ZUCCHINI_DISASSEMBLER_PDB_H_
