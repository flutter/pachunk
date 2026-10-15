// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "components/zucchini/disassembler_pdb.h"

#include <algorithm>
#include <cstring>
#include <memory>
#include <vector>

namespace zucchini {

namespace {

class PdbOffsetReferenceReader : public ReferenceReader {
 public:
  PdbOffsetReferenceReader(const std::vector<offset_t>& locations,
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

class PdbOffsetReferenceWriter : public ReferenceWriter {
 public:
  PdbOffsetReferenceWriter() = default;
  void PutNext(Reference /*reference*/) override {}
};

template <typename T>
inline T ReadUnaligned(const void* ptr) {
  T val;
  std::memcpy(&val, ptr, sizeof(T));
  return val;
}

}  // namespace

DisassemblerPdb::DisassemblerPdb() : Disassembler(2) {}

DisassemblerPdb::~DisassemblerPdb() = default;

// static
bool DisassemblerPdb::QuickDetect(ConstBufferView image) {
  if (image.size() < sizeof(pdb::SuperBlock)) {
    return false;
  }
  if (std::memcmp(image.begin(), pdb::kMsfMagic, sizeof(pdb::kMsfMagic)) != 0) {
    return false;
  }
  pdb::SuperBlock sb;
  std::memcpy(&sb, image.begin(), sizeof(pdb::SuperBlock));
  if (sb.block_size < 512 || sb.block_size > 65536) {
    return false;
  }
  if ((sb.block_size & (sb.block_size - 1)) != 0) {
    return false;
  }
  return true;
}

ExecutableType DisassemblerPdb::GetExeType() const {
  return kExeTypePdb;
}

std::string DisassemblerPdb::GetExeTypeString() const {
  return "Windows Program Database (PDB / MSF 7.0)";
}

std::vector<ReferenceGroup> DisassemblerPdb::MakeReferenceGroups() const {
  return {
      ReferenceGroup(
          ReferenceTypeTraits(16, TypeTag(kTypeGuid128), PoolTag(kPoolGuid)),
          &DisassemblerPdb::MakeReadGuid128, &DisassemblerPdb::MakeWriteRefs),
      ReferenceGroup(
          ReferenceTypeTraits(8, TypeTag(kTypeAddr64), PoolTag(kPoolAddr64)),
          &DisassemblerPdb::MakeReadAddr64, &DisassemblerPdb::MakeWriteRefs),
      ReferenceGroup(
          ReferenceTypeTraits(4, TypeTag(kTypeAddr32), PoolTag(kPoolAddr32)),
          &DisassemblerPdb::MakeReadAddr32, &DisassemblerPdb::MakeWriteRefs),
      ReferenceGroup(
          ReferenceTypeTraits(2, TypeTag(kTypeAddr16), PoolTag(kPoolAddr16)),
          &DisassemblerPdb::MakeReadAddr16, &DisassemblerPdb::MakeWriteRefs),
  };
}

std::unique_ptr<ReferenceReader> DisassemblerPdb::MakeReadGuid128(offset_t lo,
                                                                 offset_t hi) {
  return std::make_unique<PdbOffsetReferenceReader>(refs_16_, lo, hi);
}

std::unique_ptr<ReferenceReader> DisassemblerPdb::MakeReadAddr64(offset_t lo,
                                                                offset_t hi) {
  return std::make_unique<PdbOffsetReferenceReader>(refs_8_, lo, hi);
}

std::unique_ptr<ReferenceReader> DisassemblerPdb::MakeReadAddr32(offset_t lo,
                                                                offset_t hi) {
  return std::make_unique<PdbOffsetReferenceReader>(refs_4_, lo, hi);
}

std::unique_ptr<ReferenceReader> DisassemblerPdb::MakeReadAddr16(offset_t lo,
                                                                offset_t hi) {
  return std::make_unique<PdbOffsetReferenceReader>(refs_2_, lo, hi);
}

std::unique_ptr<ReferenceWriter> DisassemblerPdb::MakeWriteRefs(
    MutableBufferView /*image*/) {
  return std::make_unique<PdbOffsetReferenceWriter>();
}

offset_t DisassemblerPdb::TranslateStreamOffset(uint32_t stream_idx,
                                                uint32_t stream_offset,
                                                uint32_t ref_width) const {
  if (stream_idx >= num_streams_ || stream_idx >= stream_sizes_.size() ||
      stream_idx >= stream_blocks_.size() || ref_width == 0) {
    return kInvalidOffset;
  }
  uint32_t sz = stream_sizes_[stream_idx];
  if (sz == 0xFFFFFFFF ||
      static_cast<uint64_t>(stream_offset) + ref_width > sz) {
    return kInvalidOffset;
  }
  uint32_t block_size = super_block_.block_size;
  uint32_t block_idx_in_stream = stream_offset / block_size;
  uint32_t block_offset = stream_offset % block_size;
  if (block_idx_in_stream >= stream_blocks_[stream_idx].size()) {
    return kInvalidOffset;
  }
  // Reject references that straddle an MSF block boundary so SplitBinary never
  // zeroes bytes into an adjacent physical block belonging to another stream.
  if (block_offset + ref_width > block_size) {
    return kInvalidOffset;
  }
  uint32_t phys_block = stream_blocks_[stream_idx][block_idx_in_stream];
  uint64_t phys_offset =
      static_cast<uint64_t>(phys_block) * block_size + block_offset;
  if (phys_offset + ref_width > image_.size()) {
    return kInvalidOffset;
  }
  return static_cast<offset_t>(phys_offset);
}

std::vector<uint8_t> DisassemblerPdb::ReadStream(uint32_t stream_idx) const {
  if (stream_idx >= num_streams_ || stream_idx >= stream_sizes_.size() ||
      stream_idx >= stream_blocks_.size()) {
    return {};
  }
  uint32_t sz = stream_sizes_[stream_idx];
  if (sz == 0xFFFFFFFF || sz == 0) {
    return {};
  }
  uint32_t block_size = super_block_.block_size;
  std::vector<uint8_t> out;
  out.reserve(sz);
  for (uint32_t b : stream_blocks_[stream_idx]) {
    uint64_t block_off = static_cast<uint64_t>(b) * block_size;
    if (block_off + block_size > image_.size()) {
      size_t rem = (image_.size() > block_off) ? (image_.size() - block_off) : 0;
      if (rem > 0) {
        out.insert(out.end(), image_.begin() + block_off,
                   image_.begin() + block_off + rem);
      }
      break;
    }
    out.insert(out.end(), image_.begin() + block_off,
               image_.begin() + block_off + block_size);
    if (out.size() >= sz) {
      break;
    }
  }
  if (out.size() > sz) {
    out.resize(sz);
  }
  return out;
}

void DisassemblerPdb::ScanSymbolRecords(uint32_t stream_idx,
                                        size_t start_off,
                                        size_t max_byte_len) {
  if (stream_idx >= num_streams_ || stream_sizes_[stream_idx] == 0xFFFFFFFF ||
      stream_sizes_[stream_idx] == 0) {
    return;
  }
  uint32_t st_size = stream_sizes_[stream_idx];
  size_t limit = std::min<size_t>(st_size, max_byte_len);
  if (start_off >= limit) {
    return;
  }
  std::vector<uint8_t> sym_data = ReadStream(stream_idx);
  if (sym_data.size() < limit) {
    limit = sym_data.size();
  }
  size_t off = start_off;
  while (off + sizeof(pdb::CvSymbolHeader) <= limit) {
    pdb::CvSymbolHeader hdr =
        ReadUnaligned<pdb::CvSymbolHeader>(sym_data.data() + off);
    if (hdr.length < sizeof(uint16_t)) {
      break;
    }
    size_t rec_len = hdr.length + sizeof(uint16_t);
    if (off + rec_len > limit) {
      break;
    }

    if (hdr.kind == pdb::kSymPub32) {
      if (rec_len >= 14) {
        offset_t rva_off =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 8), 4);
        offset_t rva_seg =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 12), 2);
        if (rva_off != kInvalidOffset && rva_off + 4 <= image_.size()) {
          refs_4_.push_back(rva_off);
        }
        if (rva_seg != kInvalidOffset && rva_seg + 2 <= image_.size()) {
          refs_2_.push_back(rva_seg);
        }
      }
    } else if (hdr.kind == pdb::kSymProc32 ||
               hdr.kind == pdb::kSymLocalProc32) {
      if (rec_len >= 38) {
        offset_t ti_off =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 28), 4);
        offset_t rva_off =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 32), 4);
        offset_t rva_seg =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 36), 2);
        if (ti_off != kInvalidOffset && ti_off + 4 <= image_.size()) {
          refs_4_.push_back(ti_off);
        }
        if (rva_off != kInvalidOffset && rva_off + 4 <= image_.size()) {
          refs_4_.push_back(rva_off);
        }
        if (rva_seg != kInvalidOffset && rva_seg + 2 <= image_.size()) {
          refs_2_.push_back(rva_seg);
        }
      }
    } else if (hdr.kind == pdb::kSymData32 ||
               hdr.kind == pdb::kSymLocalData32) {
      if (rec_len >= 14) {
        offset_t ti_off =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 4), 4);
        offset_t rva_off =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 8), 4);
        offset_t rva_seg =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 12), 2);
        if (ti_off != kInvalidOffset && ti_off + 4 <= image_.size()) {
          refs_4_.push_back(ti_off);
        }
        if (rva_off != kInvalidOffset && rva_off + 4 <= image_.size()) {
          refs_4_.push_back(rva_off);
        }
        if (rva_seg != kInvalidOffset && rva_seg + 2 <= image_.size()) {
          refs_2_.push_back(rva_seg);
        }
      }
    } else if (hdr.kind == pdb::kSymProcRef ||
               hdr.kind == pdb::kSymLocalProcRef) {
      if (rec_len >= 14) {
        offset_t sym_off =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 8), 4);
        offset_t mod_idx =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 12), 2);
        if (sym_off != kInvalidOffset && sym_off + 4 <= image_.size()) {
          refs_4_.push_back(sym_off);
        }
        if (mod_idx != kInvalidOffset && mod_idx + 2 <= image_.size()) {
          refs_2_.push_back(mod_idx);
        }
      }
    } else if (hdr.kind == pdb::kSymInlineSite) {
      if (rec_len >= 16) {
        offset_t ti_off =
            TranslateStreamOffset(stream_idx, static_cast<uint32_t>(off + 12));
        if (ti_off != kInvalidOffset && ti_off + 4 <= image_.size()) {
          refs_4_.push_back(ti_off);
        }
      }
    }

    off += rec_len;
  }
}

bool DisassemblerPdb::Parse(ConstBufferView image) {
  image_ = image;
  if (!QuickDetect(image_)) {
    return false;
  }

  std::memcpy(&super_block_, image_.begin(), sizeof(pdb::SuperBlock));
  uint32_t block_size = super_block_.block_size;
  uint32_t num_dir_bytes = super_block_.num_directory_bytes;
  if (num_dir_bytes == 0 || num_dir_bytes > 0x10000000) {
    return false;
  }

  uint32_t dir_blocks_count = (num_dir_bytes + block_size - 1) / block_size;
  uint64_t block_map_off =
      static_cast<uint64_t>(super_block_.block_map_addr) * block_size;
  if (block_map_off + dir_blocks_count * sizeof(uint32_t) > image_.size()) {
    return false;
  }

  const uint8_t* block_map_ptr = image_.begin() + block_map_off;

  std::vector<uint8_t> dir_bytes;
  dir_bytes.reserve(dir_blocks_count * block_size);
  for (uint32_t i = 0; i < dir_blocks_count; ++i) {
    uint32_t b = ReadUnaligned<uint32_t>(block_map_ptr + i * sizeof(uint32_t));
    uint64_t b_off = static_cast<uint64_t>(b) * block_size;
    if (b_off + block_size > image_.size()) {
      return false;
    }
    dir_bytes.insert(dir_bytes.end(), image_.begin() + b_off,
                     image_.begin() + b_off + block_size);
  }
  if (dir_bytes.size() < num_dir_bytes) {
    return false;
  }
  dir_bytes.resize(num_dir_bytes);

  if (dir_bytes.size() < sizeof(uint32_t)) {
    return false;
  }
  num_streams_ = ReadUnaligned<uint32_t>(dir_bytes.data());
  if (num_streams_ > 0x100000) {
    return false;
  }
  if (dir_bytes.size() < sizeof(uint32_t) + num_streams_ * sizeof(uint32_t)) {
    return false;
  }

  stream_sizes_.resize(num_streams_);
  if (num_streams_ > 0) {
    std::memcpy(stream_sizes_.data(), dir_bytes.data() + sizeof(uint32_t),
                num_streams_ * sizeof(uint32_t));
  }

  size_t cur_offset = sizeof(uint32_t) + num_streams_ * sizeof(uint32_t);
  stream_blocks_.resize(num_streams_);
  for (uint32_t i = 0; i < num_streams_; ++i) {
    uint32_t sz = stream_sizes_[i];
    if (sz == 0xFFFFFFFF || sz == 0) {
      continue;
    }
    uint32_t blk_count = (sz + block_size - 1) / block_size;
    if (cur_offset + blk_count * sizeof(uint32_t) > dir_bytes.size()) {
      return false;
    }
    stream_blocks_[i].resize(blk_count);
    if (blk_count > 0) {
      std::memcpy(stream_blocks_[i].data(), dir_bytes.data() + cur_offset,
                  blk_count * sizeof(uint32_t));
    }
    cur_offset += blk_count * sizeof(uint32_t);
  }

  // 1. Normalize Stream 1: PdbGuid & PdbAge & PdbSignature
  if (num_streams_ > 1 && stream_sizes_[1] != 0xFFFFFFFF &&
      stream_sizes_[1] >= sizeof(pdb::PdbInfoHeader)) {
    offset_t sig_loc = TranslateStreamOffset(1, 4, 4);
    offset_t age_loc = TranslateStreamOffset(1, 8, 4);
    offset_t guid_loc = TranslateStreamOffset(1, 12, 16);
    if (sig_loc != kInvalidOffset && sig_loc + 4 <= image_.size()) {
      refs_4_.push_back(sig_loc);
    }
    if (age_loc != kInvalidOffset && age_loc + 4 <= image_.size()) {
      refs_4_.push_back(age_loc);
    }
    if (guid_loc != kInvalidOffset && guid_loc + 16 <= image_.size()) {
      refs_16_.push_back(guid_loc);
    }
  }

  // 2. Normalize Stream 2: TPI Stream
  if (num_streams_ > 2 && stream_sizes_[2] != 0xFFFFFFFF &&
      stream_sizes_[2] >= sizeof(pdb::TpiHeader)) {
    std::vector<uint8_t> tpi_bytes = ReadStream(2);
    if (tpi_bytes.size() >= sizeof(pdb::TpiHeader)) {
      pdb::TpiHeader tpi = ReadUnaligned<pdb::TpiHeader>(tpi_bytes.data());
      size_t tpi_rec_start = tpi.header_size;
      size_t tpi_rec_end = tpi_rec_start + tpi.type_record_bytes;
      if (tpi_rec_end <= tpi_bytes.size()) {
        size_t t_off = tpi_rec_start;
        while (t_off + 4 <= tpi_rec_end) {
          uint16_t len = ReadUnaligned<uint16_t>(tpi_bytes.data() + t_off);
          if (len < 2) break;
          size_t rec_len = len + 2;
          if (t_off + rec_len > tpi_rec_end) break;
          uint16_t kind = ReadUnaligned<uint16_t>(tpi_bytes.data() + t_off + 2);
          if (kind == 0x1001 /* LF_MODIFIER */ || kind == 0x1002 /* LF_POINTER */) {
            if (rec_len >= 8) {
              offset_t ti_loc = TranslateStreamOffset(2, static_cast<uint32_t>(t_off + 4));
              if (ti_loc != kInvalidOffset && ti_loc + 4 <= image_.size()) {
                refs_4_.push_back(ti_loc);
              }
            }
          } else if (kind == 0x1003 /* LF_ARRAY */) {
            if (rec_len >= 12) {
              offset_t ti_elem = TranslateStreamOffset(2, static_cast<uint32_t>(t_off + 4));
              offset_t ti_idx = TranslateStreamOffset(2, static_cast<uint32_t>(t_off + 8));
              if (ti_elem != kInvalidOffset && ti_elem + 4 <= image_.size()) refs_4_.push_back(ti_elem);
              if (ti_idx != kInvalidOffset && ti_idx + 4 <= image_.size()) refs_4_.push_back(ti_idx);
            }
          } else if (kind == 0x1008 /* LF_PROCEDURE */) {
            if (rec_len >= 16) {
              offset_t ti_ret = TranslateStreamOffset(2, static_cast<uint32_t>(t_off + 4));
              offset_t ti_arg = TranslateStreamOffset(2, static_cast<uint32_t>(t_off + 12));
              if (ti_ret != kInvalidOffset && ti_ret + 4 <= image_.size()) refs_4_.push_back(ti_ret);
              if (ti_arg != kInvalidOffset && ti_arg + 4 <= image_.size()) refs_4_.push_back(ti_arg);
            }
          }
          t_off += rec_len;
        }
      }
    }
  }

  // 3. Normalize Stream 3: DBI Stream & Module Symbol Streams
  if (num_streams_ > 3 && stream_sizes_[3] != 0xFFFFFFFF &&
      stream_sizes_[3] >= sizeof(pdb::DbiHeader)) {
    offset_t dbi_age_loc = TranslateStreamOffset(3, 8);
    if (dbi_age_loc != kInvalidOffset && dbi_age_loc + 4 <= image_.size()) {
      refs_4_.push_back(dbi_age_loc);
    }

    std::vector<uint8_t> dbi_bytes = ReadStream(3);
    if (dbi_bytes.size() >= sizeof(pdb::DbiHeader)) {
      pdb::DbiHeader dbi = ReadUnaligned<pdb::DbiHeader>(dbi_bytes.data());
      uint16_t sym_stream = dbi.sym_record_stream;
      if (sym_stream < num_streams_ && sym_stream != 0xFFFF) {
        ScanSymbolRecords(sym_stream, 0, SIZE_MAX);
      }

      // Parse ModInfo substream in DBI
      size_t modinfo_start = sizeof(pdb::DbiHeader);
      size_t modinfo_end = modinfo_start + dbi.module_info_size;
      if (modinfo_end <= dbi_bytes.size()) {
        size_t m_off = modinfo_start;
        while (m_off + 64 <= modinfo_end) {
          uint16_t mod_sym_stream =
              ReadUnaligned<uint16_t>(dbi_bytes.data() + m_off + 34);
          uint32_t sym_byte_size =
              ReadUnaligned<uint32_t>(dbi_bytes.data() + m_off + 36);
          if (mod_sym_stream < num_streams_ && mod_sym_stream != 0xFFFF && sym_byte_size > 4) {
            ScanSymbolRecords(mod_sym_stream, 4, sym_byte_size);
          }
          // Advance past ModInfo record: 64 fixed bytes + module name + obj file name
          m_off += 64;
          while (m_off < modinfo_end && dbi_bytes[m_off] != 0) {
            m_off++;
          }
          if (m_off < modinfo_end) m_off++;  // Skip null
          while (m_off < modinfo_end && dbi_bytes[m_off] != 0) {
            m_off++;
          }
          if (m_off < modinfo_end) m_off++;  // Skip null
          // 4-byte align
          m_off = (m_off + 3) & ~size_t(3);
        }
      }
    }
  }

  // Sort and deduplicate all reference locations
  auto SortAndDedup = [](std::vector<offset_t>& vec) {
    std::sort(vec.begin(), vec.end());
    vec.erase(std::unique(vec.begin(), vec.end()), vec.end());
  };

  SortAndDedup(refs_16_);
  SortAndDedup(refs_8_);
  SortAndDedup(refs_4_);
  SortAndDedup(refs_2_);

  return true;
}

}  // namespace zucchini
