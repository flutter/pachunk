// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "components/zucchini/wasm_zucchini.h"

#include <stddef.h>
#include <stdint.h>

#include <algorithm>
#include <array>
#include <cstring>
#include <vector>

namespace zucchini {
namespace {

constexpr uint8_t kWasmMagic[8] = {0x00, 0x61, 0x73, 0x6D,
                                   0x01, 0x00, 0x00, 0x00};
constexpr uint8_t kCawzMagic[5] = {'C', 'A', 'W', 'Z', 0x01};
constexpr size_t kMaxSections = 256;

// Fast, portable, deterministic 64-bit byte-buffer hash (zero external deps,
// identical across little/big-endian & 32/64-bit hosts).
inline uint64_t Mix64(uint64_t x) {
  x ^= x >> 30;
  x *= 0xBF58476D1CE4E5B9ULL;
  x ^= x >> 27;
  x *= 0x94D049BB133111EBULL;
  x ^= x >> 31;
  return x;
}

uint64_t HashBytes64(const uint8_t* data, size_t len) {
  uint64_t h = 0x9E3779B97F4A7C15ULL ^ (static_cast<uint64_t>(len) *
                                         0xD6E8FEB86659FD93ULL);
  size_t i = 0;
  while (i + 8 <= len) {
    uint64_t w = static_cast<uint64_t>(data[i]) |
                 (static_cast<uint64_t>(data[i + 1]) << 8) |
                 (static_cast<uint64_t>(data[i + 2]) << 16) |
                 (static_cast<uint64_t>(data[i + 3]) << 24) |
                 (static_cast<uint64_t>(data[i + 4]) << 32) |
                 (static_cast<uint64_t>(data[i + 5]) << 40) |
                 (static_cast<uint64_t>(data[i + 6]) << 48) |
                 (static_cast<uint64_t>(data[i + 7]) << 56);
    h = Mix64(h ^ w);
    i += 8;
  }
  if (i < len) {
    uint64_t tail = 0;
    for (size_t b = 0; i + b < len; ++b) {
      tail |= static_cast<uint64_t>(data[i + b]) << (b * 8);
    }
    h = Mix64(h ^ tail);
  }
  return Mix64(h);
}

inline void PutBytes(std::vector<uint8_t>* out, const void* src, size_t n) {
  if (n == 0) return;
  const auto* p = static_cast<const uint8_t*>(src);
  out->insert(out->end(), p, p + n);
}

inline void PutU8(std::vector<uint8_t>* out, uint8_t v) { out->push_back(v); }

inline void PutLe16(std::vector<uint8_t>* out, uint16_t v) {
  out->push_back(static_cast<uint8_t>(v & 0xFF));
  out->push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
}

inline void PutLe32(std::vector<uint8_t>* out, uint32_t v) {
  out->push_back(static_cast<uint8_t>(v & 0xFF));
  out->push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
  out->push_back(static_cast<uint8_t>((v >> 16) & 0xFF));
  out->push_back(static_cast<uint8_t>((v >> 24) & 0xFF));
}

inline void PatchLe32(std::vector<uint8_t>* out, size_t pos, uint32_t v) {
  (*out)[pos] = static_cast<uint8_t>(v & 0xFF);
  (*out)[pos + 1] = static_cast<uint8_t>((v >> 8) & 0xFF);
  (*out)[pos + 2] = static_cast<uint8_t>((v >> 16) & 0xFF);
  (*out)[pos + 3] = static_cast<uint8_t>((v >> 24) & 0xFF);
}

inline void PutLe64(std::vector<uint8_t>* out, uint64_t v) {
  for (int i = 0; i < 8; ++i) {
    out->push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFF));
  }
}

inline bool ReadLe16(const uint8_t*& p, const uint8_t* end, uint16_t* out) {
  if (static_cast<size_t>(end - p) < 2) return false;
  *out = static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
  p += 2;
  return true;
}

inline bool ReadLe32(const uint8_t*& p, const uint8_t* end, uint32_t* out) {
  if (static_cast<size_t>(end - p) < 4) return false;
  *out = static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
  p += 4;
  return true;
}

bool ReadUleb(const uint8_t* p, const uint8_t* end, uint64_t* val, size_t* n) {
  uint64_t v = 0;
  unsigned sh = 0;
  const uint8_t* s = p;
  while (p < end && sh < 64) {
    uint8_t b = *p++;
    if (sh == 63 && (b & 0xFE) != 0) {
      *val = 0;
      *n = 0;
      return false;
    }
    v |= static_cast<uint64_t>(b & 0x7F) << sh;
    if ((b & 0x80) == 0) {
      *val = v;
      *n = static_cast<size_t>(p - s);
      return true;
    }
    sh += 7;
  }
  *val = 0;
  *n = 0;
  return false;
}

bool ReadSleb(const uint8_t* p, const uint8_t* end, int64_t* val, size_t* n) {
  uint64_t v = 0;
  unsigned sh = 0;
  uint8_t b = 0;
  const uint8_t* s = p;
  while (p < end && sh < 64) {
    b = *p++;
    if (sh == 63 && b != 0x00 && b != 0x7F) {
      *val = 0;
      *n = 0;
      return false;
    }
    v |= static_cast<uint64_t>(b & 0x7F) << sh;
    sh += 7;
    if ((b & 0x80) == 0) {
      if (sh < 64 && (b & 0x40) != 0) {
        v |= (~0ULL << sh);
      }
      *val = static_cast<int64_t>(v);
      *n = static_cast<size_t>(p - s);
      return true;
    }
  }
  *val = 0;
  *n = 0;
  return false;
}

size_t MinUlebLen(uint64_t v) {
  size_t n = 0;
  do {
    v >>= 7;
    ++n;
  } while (v != 0);
  return n;
}

size_t MinSlebLen(int64_t v) {
  size_t n = 0;
  bool more = true;
  while (more) {
    uint8_t byte = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    more = !((v == 0 && (byte & 0x40) == 0) ||
             (v == -1 && (byte & 0x40) != 0));
    ++n;
  }
  return n;
}

void PutUleb(std::vector<uint8_t>* out, uint64_t v) {
  do {
    uint8_t byte = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    if (v != 0) byte |= 0x80;
    out->push_back(byte);
  } while (v != 0);
}

void PutSleb(std::vector<uint8_t>* out, int64_t v) {
  bool more = true;
  while (more) {
    uint8_t byte = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    more = !((v == 0 && (byte & 0x40) == 0) ||
             (v == -1 && (byte & 0x40) != 0));
    if (more) byte |= 0x80;
    out->push_back(byte);
  }
}

void PutUlebPadded(std::vector<uint8_t>* out, uint64_t v, size_t total_len) {
  for (size_t i = 0; i < total_len; ++i) {
    uint8_t byte = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    if (i + 1 < total_len) byte |= 0x80;
    out->push_back(byte);
  }
}

void PutSlebPadded(std::vector<uint8_t>* out, int64_t v, size_t total_len) {
  for (size_t i = 0; i < total_len; ++i) {
    uint8_t byte = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    if (i + 1 < total_len) byte |= 0x80;
    out->push_back(byte);
  }
}

struct SymTab {
  size_t n = 0;
  std::vector<uint16_t> tag;
  std::vector<uint32_t> ord;
  std::vector<uint32_t> bucket_off;
  std::vector<uint32_t> bucket_cnt;
  std::vector<uint32_t> bucket_items;

  void BuildForward(const std::vector<uint64_t>& hashes) {
    n = hashes.size();
    tag.resize(n);
    ord.resize(n);
    bucket_cnt.assign(65536, 0);
    for (size_t i = 0; i < n; ++i) {
      uint16_t t = static_cast<uint16_t>(hashes[i] ^ (hashes[i] >> 16) ^
                                         (hashes[i] >> 32));
      if (t == 0xFFFF) t = 0xFFFE;
      tag[i] = t;
      ord[i] = bucket_cnt[t]++;
    }
  }

  void PushHash(uint64_t h) {
    if (bucket_cnt.empty()) bucket_cnt.assign(65536, 0);
    uint16_t t = static_cast<uint16_t>(h ^ (h >> 16) ^ (h >> 32));
    if (t == 0xFFFF) t = 0xFFFE;
    tag.push_back(t);
    ord.push_back(bucket_cnt[t]++);
    n = tag.size();
  }

  void BuildInverse(const std::vector<uint16_t>& tags) {
    n = tags.size();
    tag = tags;
    bucket_cnt.assign(65536, 0);
    bucket_off.assign(65536, 0);
    for (uint16_t t : tags) {
      bucket_cnt[t]++;
    }
    uint32_t acc = 0;
    for (size_t b = 0; b < 65536; ++b) {
      bucket_off[b] = acc;
      acc += bucket_cnt[b];
    }
    bucket_items.resize(n);
    std::vector<uint32_t> cur = bucket_off;
    for (size_t i = 0; i < n; ++i) {
      bucket_items[cur[tags[i]]++] = static_cast<uint32_t>(i);
    }
  }
};

struct EncCtx {
  std::array<SymTab, 3> sym;  // 0=FUNC, 1=TYPE, 2=GLOBAL
  std::vector<uint8_t> ord_stream;
  std::vector<uint8_t> lit_stream;
  std::vector<uint8_t> pad_tmp;
  std::vector<uint64_t> data_seg_refs;
  size_t site_idx = 0;
  size_t last_pad_site = 0;
  size_t pad_cnt = 0;
  int64_t prev_i32 = 0;
  int64_t prev_mem = 0;
};

struct DecCtx {
  std::array<SymTab, 3> sym;
  const uint8_t* ord_p = nullptr;
  const uint8_t* ord_end = nullptr;
  const uint8_t* lit_p = nullptr;
  const uint8_t* lit_end = nullptr;
  const uint8_t* pad_p = nullptr;
  const uint8_t* pad_end = nullptr;
  size_t pad_rem = 0;
  size_t next_pad_site = static_cast<size_t>(-1);
  uint8_t next_pad_len = 0;
  size_t site_idx = 0;
  int64_t prev_i32 = 0;
  int64_t prev_mem = 0;
};

bool AdvancePad(DecCtx* dc) {
  if (dc->pad_rem == 0) {
    dc->next_pad_site = static_cast<size_t>(-1);
    return true;
  }
  uint64_t ds = 0;
  size_t nb = 0;
  if (!ReadUleb(dc->pad_p, dc->pad_end, &ds, &nb)) return false;
  dc->pad_p += nb;
  if (dc->pad_p >= dc->pad_end) return false;
  dc->next_pad_len = *dc->pad_p++;
  if (dc->next_pad_len == 0 || dc->next_pad_len > 10) return false;
  dc->next_pad_site =
      (dc->next_pad_site == static_cast<size_t>(-1) ? 0 : dc->next_pad_site) +
      static_cast<size_t>(ds);
  dc->pad_rem--;
  return true;
}

void EmitSymRef(std::vector<uint8_t>* skel,
                EncCtx* ec,
                int kind,
                bool is_sleb,
                uint64_t idx,
                size_t raw_len) {
  if (!ec) {
    PutU8(skel, 0x00);
    return;
  }
  size_t site = ec->site_idx++;
  size_t expected =
      is_sleb ? MinSlebLen(static_cast<int64_t>(idx)) : MinUlebLen(idx);
  if (raw_len != expected) {
    PutUleb(&ec->pad_tmp, site - ec->last_pad_site);
    ec->last_pad_site = site;
    PutU8(&ec->pad_tmp, static_cast<uint8_t>(raw_len));
    ec->pad_cnt++;
  }
  if (idx < ec->sym[kind].n) {
    uint16_t t = ec->sym[kind].tag[idx];
    PutLe16(skel, t);
    if (ec->sym[kind].bucket_cnt[t] > 1) {
      PutUleb(&ec->ord_stream, ec->sym[kind].ord[idx]);
    }
  } else {
    PutLe16(skel, 0xFFFF);
    PutUleb(&ec->ord_stream, idx);
  }
}

bool ReadSymRef(const uint8_t*& sp,
                const uint8_t* se,
                DecCtx* dc,
                int kind,
                bool is_sleb,
                std::vector<uint8_t>* out) {
  size_t site = dc->site_idx++;
  uint16_t t = 0;
  if (!ReadLe16(sp, se, &t)) return false;

  uint64_t idx = 0;
  if (t == 0xFFFF || dc->sym[kind].bucket_cnt[t] == 0) {
    size_t nb = 0;
    if (!ReadUleb(dc->ord_p, dc->ord_end, &idx, &nb)) return false;
    dc->ord_p += nb;
  } else if (dc->sym[kind].bucket_cnt[t] == 1) {
    idx = dc->sym[kind].bucket_items[dc->sym[kind].bucket_off[t]];
  } else {
    uint64_t ord = 0;
    size_t nb = 0;
    if (!ReadUleb(dc->ord_p, dc->ord_end, &ord, &nb)) return false;
    dc->ord_p += nb;
    if (ord >= dc->sym[kind].bucket_cnt[t]) return false;
    idx = dc->sym[kind].bucket_items[dc->sym[kind].bucket_off[t] + ord];
  }

  size_t len =
      is_sleb ? MinSlebLen(static_cast<int64_t>(idx)) : MinUlebLen(idx);
  if (site == dc->next_pad_site) {
    len = dc->next_pad_len;
    if (!AdvancePad(dc)) return false;
  }
  if (is_sleb) {
    PutSlebPadded(out, static_cast<int64_t>(idx), len);
  } else {
    PutUlebPadded(out, idx, len);
  }
  return true;
}

void EmitRawEscaped(std::vector<uint8_t>* skel,
                    EncCtx* ec,
                    bool is_sleb,
                    int64_t val,
                    size_t raw_len,
                    bool is_mem) {
  if (!ec) {
    PutU8(skel, 0x00);
    return;
  }
  size_t site = ec->site_idx++;
  size_t expected =
      is_sleb ? MinSlebLen(val) : MinUlebLen(static_cast<uint64_t>(val));
  if (raw_len != expected) {
    PutUleb(&ec->pad_tmp, site - ec->last_pad_site);
    ec->last_pad_site = site;
    PutU8(&ec->pad_tmp, static_cast<uint8_t>(raw_len));
    ec->pad_cnt++;
  }
  PutU8(skel, 0x00);
  if (is_mem) {
    const int64_t dv = static_cast<int64_t>(
        static_cast<uint64_t>(val) - static_cast<uint64_t>(ec->prev_mem));
    PutSleb(&ec->lit_stream, dv);
    ec->prev_mem = val;
  } else {
    const int64_t dv = static_cast<int64_t>(
        static_cast<uint64_t>(val) - static_cast<uint64_t>(ec->prev_i32));
    PutSleb(&ec->lit_stream, dv);
    ec->prev_i32 = val;
  }
}

bool ReadRawEscaped(const uint8_t*& sp,
                    const uint8_t* se,
                    DecCtx* dc,
                    bool is_sleb,
                    std::vector<uint8_t>* out,
                    bool is_mem) {
  if (sp >= se) return false;
  size_t site = dc->site_idx++;
  sp++;  // skip 0x00 placeholder
  int64_t dv = 0;
  size_t nb = 0;
  if (!ReadSleb(dc->lit_p, dc->lit_end, &dv, &nb)) return false;
  dc->lit_p += nb;
  int64_t val = 0;
  if (is_mem) {
    dc->prev_mem = static_cast<int64_t>(
        static_cast<uint64_t>(dc->prev_mem) + static_cast<uint64_t>(dv));
    val = dc->prev_mem;
  } else {
    dc->prev_i32 = static_cast<int64_t>(
        static_cast<uint64_t>(dc->prev_i32) + static_cast<uint64_t>(dv));
    val = dc->prev_i32;
  }
  size_t len =
      is_sleb ? MinSlebLen(val) : MinUlebLen(static_cast<uint64_t>(val));
  if (site == dc->next_pad_site) {
    len = dc->next_pad_len;
    if (!AdvancePad(dc)) return false;
  }
  if (is_sleb) {
    PutSlebPadded(out, val, len);
  } else {
    PutUlebPadded(out, static_cast<uint64_t>(val), len);
  }
  return true;
}

bool ProcValType(const uint8_t*& p,
                 const uint8_t* end,
                 std::vector<uint8_t>* out,
                 EncCtx* ec,
                 DecCtx* dc) {
  if (p >= end) return false;
  uint8_t b = *p++;
  PutU8(out, b);
  if (b == 0x63 || b == 0x64) {
    if (!dc) {
      int64_t ht = 0;
      size_t nb = 0;
      if (!ReadSleb(p, end, &ht, &nb)) return false;
      if (ht >= 0) {
        PutU8(out, 1);
        EmitSymRef(out, ec, 1, true, static_cast<uint64_t>(ht), nb);
      } else {
        PutU8(out, 0);
        PutBytes(out, p, nb);
      }
      p += nb;
    } else {
      if (p >= end) return false;
      uint8_t flg = *p++;
      if (flg == 1) {
        if (!ReadSymRef(p, end, dc, 1, true, out)) return false;
      } else {
        int64_t ht = 0;
        size_t nb = 0;
        if (!ReadSleb(p, end, &ht, &nb)) return false;
        PutBytes(out, p, nb);
        p += nb;
      }
    }
  }
  return true;
}

bool ProcBlockType(const uint8_t*& p,
                   const uint8_t* end,
                   std::vector<uint8_t>* out,
                   EncCtx* ec,
                   DecCtx* dc) {
  if (p >= end) return false;
  if (!dc) {
    uint8_t b = *p;
    if (b == 0x40) {
      PutU8(out, 0x40);
      p++;
      return true;
    }
    if (b == 0x63 || b == 0x64 || (b >= 0x68 && b <= 0x7F)) {
      return ProcValType(p, end, out, ec, nullptr);
    }
    int64_t tidx = 0;
    size_t nb = 0;
    if (!ReadSleb(p, end, &tidx, &nb) || tidx < 0) return false;
    PutU8(out, 0x3F);
    EmitSymRef(out, ec, 1, true, static_cast<uint64_t>(tidx), nb);
    p += nb;
    return true;
  }
  uint8_t b = *p;
  if (b == 0x40) {
    PutU8(out, 0x40);
    p++;
    return true;
  }
  if (b == 0x3F) {
    p++;
    return ReadSymRef(p, end, dc, 1, true, out);
  }
  return ProcValType(p, end, out, nullptr, dc);
}

bool ProcMemArg(const uint8_t*& p,
                const uint8_t* end,
                std::vector<uint8_t>* out,
                EncCtx* ec,
                DecCtx* dc) {
  uint64_t af = 0, off = 0;
  size_t na = 0, no = 0;
  if (!ReadUleb(p, end, &af, &na)) return false;
  PutBytes(out, p, na);
  p += na;
  if ((af & 0x40) != 0) {
    uint64_t m = 0;
    size_t nm = 0;
    if (!ReadUleb(p, end, &m, &nm)) return false;
    PutBytes(out, p, nm);
    p += nm;
  }
  if (!dc) {
    if (!ReadUleb(p, end, &off, &no)) return false;
    if (off >= 4096) {
      PutU8(out, 1);
      EmitRawEscaped(out, ec, false, static_cast<int64_t>(off), no, true);
    } else {
      PutU8(out, 0);
      PutBytes(out, p, no);
    }
    p += no;
  } else {
    if (p >= end) return false;
    uint8_t flg = *p++;
    if (flg == 1) {
      if (!ReadRawEscaped(p, end, dc, false, out, true)) return false;
    } else {
      if (!ReadUleb(p, end, &off, &no)) return false;
      PutBytes(out, p, no);
      p += no;
    }
  }
  return true;
}

bool ProcInstrSeq(const uint8_t*& p,
                  const uint8_t* end,
                  std::vector<uint8_t>* out,
                  EncCtx* ec,
                  DecCtx* dc,
                  bool stop_at_end) {
  int depth = 0;
  while (p < end) {
    uint8_t op = *p++;
    PutU8(out, op);
    switch (op) {
      case 0x0B:
        if (depth == 0) return stop_at_end ? true : (p == end);
        depth--;
        break;
      case 0x00:
      case 0x01:
      case 0x05:
      case 0x0A:
      case 0x0F:
      case 0x19:
      case 0x1A:
      case 0x1B:
      case 0xD1:
      case 0xD3:
      case 0xD4:
        break;
      case 0x02:
      case 0x03:
      case 0x04:
      case 0x06:
        if (depth >= 65536) return false;
        depth++;
        if (!ProcBlockType(p, end, out, ec, dc)) return false;
        break;
      case 0x1F: {
        if (depth >= 65536) return false;
        depth++;
        if (!ProcBlockType(p, end, out, ec, dc)) return false;
        uint64_t nc = 0;
        size_t ncb = 0;
        if (!ReadUleb(p, end, &nc, &ncb)) return false;
        PutBytes(out, p, ncb);
        p += ncb;
        for (uint64_t c = 0; c < nc; ++c) {
          if (p >= end) return false;
          uint8_t ck = *p++;
          PutU8(out, ck);
          if (ck <= 1) {
            uint64_t t = 0;
            size_t nt = 0;
            if (!ReadUleb(p, end, &t, &nt)) return false;
            PutBytes(out, p, nt);
            p += nt;
          }
          uint64_t l = 0;
          size_t nl = 0;
          if (!ReadUleb(p, end, &l, &nl)) return false;
          PutBytes(out, p, nl);
          p += nl;
        }
        break;
      }
      case 0x18: {
        uint64_t v = 0;
        size_t n = 0;
        if (!ReadUleb(p, end, &v, &n) || depth <= 0) return false;
        PutBytes(out, p, n);
        p += n;
        depth--;
        break;
      }
      case 0x07:
      case 0x08:
      case 0x09:
      case 0x0C:
      case 0x0D:
      case 0x20:
      case 0x21:
      case 0x22:
      case 0x25:
      case 0x26:
      case 0x3F:
      case 0x40:
      case 0xD5:
      case 0xD6: {
        uint64_t v = 0;
        size_t n = 0;
        if (!ReadUleb(p, end, &v, &n)) return false;
        PutBytes(out, p, n);
        p += n;
        break;
      }
      case 0x0E: {
        uint64_t cnt = 0, v = 0;
        size_t n = 0;
        if (!ReadUleb(p, end, &cnt, &n)) return false;
        PutBytes(out, p, n);
        p += n;
        for (uint64_t i = 0; i <= cnt; ++i) {
          if (!ReadUleb(p, end, &v, &n)) return false;
          PutBytes(out, p, n);
          p += n;
        }
        break;
      }
      case 0x10:
      case 0x12:
      case 0xD2: {
        if (!dc) {
          uint64_t f = 0;
          size_t n = 0;
          if (!ReadUleb(p, end, &f, &n)) return false;
          EmitSymRef(out, ec, 0, false, f, n);
          p += n;
        } else {
          if (!ReadSymRef(p, end, dc, 0, false, out)) return false;
        }
        break;
      }
      case 0x11:
      case 0x13: {
        if (!dc) {
          uint64_t t = 0;
          size_t nt = 0;
          if (!ReadUleb(p, end, &t, &nt)) return false;
          EmitSymRef(out, ec, 1, false, t, nt);
          p += nt;
        } else {
          if (!ReadSymRef(p, end, dc, 1, false, out)) return false;
        }
        uint64_t tb = 0;
        size_t ntb = 0;
        if (!ReadUleb(p, end, &tb, &ntb)) return false;
        PutBytes(out, p, ntb);
        p += ntb;
        break;
      }
      case 0x14:
      case 0x15: {
        if (!dc) {
          uint64_t t = 0;
          size_t nt = 0;
          if (!ReadUleb(p, end, &t, &nt)) return false;
          EmitSymRef(out, ec, 1, false, t, nt);
          p += nt;
        } else {
          if (!ReadSymRef(p, end, dc, 1, false, out)) return false;
        }
        break;
      }
      case 0x1C: {
        uint64_t cnt = 0;
        size_t n = 0;
        if (!ReadUleb(p, end, &cnt, &n)) return false;
        PutBytes(out, p, n);
        p += n;
        for (uint64_t i = 0; i < cnt; ++i) {
          if (!ProcValType(p, end, out, ec, dc)) return false;
        }
        break;
      }
      case 0x23:
      case 0x24: {
        if (!dc) {
          uint64_t g = 0;
          size_t n = 0;
          if (!ReadUleb(p, end, &g, &n)) return false;
          EmitSymRef(out, ec, 2, false, g, n);
          p += n;
        } else {
          if (!ReadSymRef(p, end, dc, 2, false, out)) return false;
        }
        break;
      }
      case 0x28:
      case 0x29:
      case 0x2A:
      case 0x2B:
      case 0x2C:
      case 0x2D:
      case 0x2E:
      case 0x2F:
      case 0x30:
      case 0x31:
      case 0x32:
      case 0x33:
      case 0x34:
      case 0x35:
      case 0x36:
      case 0x37:
      case 0x38:
      case 0x39:
      case 0x3A:
      case 0x3B:
      case 0x3C:
      case 0x3D:
      case 0x3E:
        if (!ProcMemArg(p, end, out, ec, dc)) return false;
        break;
      case 0x41:
      case 0x42: {
        if (!dc) {
          int64_t v = 0;
          size_t n = 0;
          if (!ReadSleb(p, end, &v, &n)) return false;
          if ((v >= -1 && v <= 1 && n == 1) || v < -(1LL << 60) ||
              v > (1LL << 60)) {
            PutU8(out, 0);
            PutBytes(out, p, n);
          } else {
            PutU8(out, 1);
            EmitRawEscaped(out, ec, true, v, n, false);
          }
          p += n;
        } else {
          if (p >= end) return false;
          uint8_t flg = *p++;
          if (flg == 1) {
            if (!ReadRawEscaped(p, end, dc, true, out, false)) return false;
          } else {
            int64_t v = 0;
            size_t n = 0;
            if (!ReadSleb(p, end, &v, &n)) return false;
            PutBytes(out, p, n);
            p += n;
          }
        }
        break;
      }
      case 0x43:
        if (static_cast<size_t>(end - p) < 4) return false;
        PutBytes(out, p, 4);
        p += 4;
        break;
      case 0x44:
        if (static_cast<size_t>(end - p) < 8) return false;
        PutBytes(out, p, 8);
        p += 8;
        break;
      case 0xD0: {
        if (!dc) {
          int64_t ht = 0;
          size_t n = 0;
          if (!ReadSleb(p, end, &ht, &n)) return false;
          if (ht >= 0) {
            PutU8(out, 1);
            EmitSymRef(out, ec, 1, true, static_cast<uint64_t>(ht), n);
          } else {
            PutU8(out, 0);
            PutBytes(out, p, n);
          }
          p += n;
        } else {
          if (p >= end) return false;
          uint8_t flg = *p++;
          if (flg == 1) {
            if (!ReadSymRef(p, end, dc, 1, true, out)) return false;
          } else {
            int64_t ht = 0;
            size_t n = 0;
            if (!ReadSleb(p, end, &ht, &n)) return false;
            PutBytes(out, p, n);
            p += n;
          }
        }
        break;
      }
      case 0xFB: {
        uint64_t sub = 0, v1 = 0, v2 = 0;
        int64_t ht1 = 0, ht2 = 0;
        size_t ns = 0, n1 = 0, n2 = 0;
        if (!ReadUleb(p, end, &sub, &ns)) return false;
        PutBytes(out, p, ns);
        p += ns;
        switch (sub) {
          case 0:
          case 1:
          case 6:
          case 7:
          case 11:
          case 12:
          case 13:
          case 14:
          case 16:
            if (!dc) {
              if (!ReadUleb(p, end, &v1, &n1)) return false;
              EmitSymRef(out, ec, 1, false, v1, n1);
              p += n1;
            } else {
              if (!ReadSymRef(p, end, dc, 1, false, out)) return false;
            }
            break;
          case 2:
          case 3:
          case 4:
          case 5:
          case 8:
            if (!dc) {
              if (!ReadUleb(p, end, &v1, &n1)) return false;
              EmitSymRef(out, ec, 1, false, v1, n1);
              p += n1;
            } else {
              if (!ReadSymRef(p, end, dc, 1, false, out)) return false;
            }
            if (!ReadUleb(p, end, &v2, &n2)) return false;
            PutBytes(out, p, n2);
            p += n2;
            break;
          case 9:
          case 10:
          case 18:
          case 19:
            if (!dc) {
              if (!ReadUleb(p, end, &v1, &n1)) return false;
              EmitSymRef(out, ec, 1, false, v1, n1);
              p += n1;
              if (!ReadUleb(p, end, &v2, &n2)) return false;
              if (ec && (sub == 9 || sub == 10)) {
                ec->data_seg_refs.push_back(v2);
              }
              PutU8(out, 1);
              EmitRawEscaped(out, ec, false, static_cast<int64_t>(v2), n2,
                             true);
              p += n2;
            } else {
              if (!ReadSymRef(p, end, dc, 1, false, out)) return false;
              if (p >= end) return false;
              p++;
              if (!ReadRawEscaped(p, end, dc, false, out, true)) return false;
            }
            break;
          case 17:
            if (!dc) {
              if (!ReadUleb(p, end, &v1, &n1)) return false;
              EmitSymRef(out, ec, 1, false, v1, n1);
              p += n1;
              if (!ReadUleb(p, end, &v2, &n2)) return false;
              EmitSymRef(out, ec, 1, false, v2, n2);
              p += n2;
            } else {
              if (!ReadSymRef(p, end, dc, 1, false, out)) return false;
              if (!ReadSymRef(p, end, dc, 1, false, out)) return false;
            }
            break;
          case 20:
          case 21:
          case 22:
          case 23:
            if (!dc) {
              if (!ReadSleb(p, end, &ht1, &n1)) return false;
              if (ht1 >= 0) {
                PutU8(out, 1);
                EmitSymRef(out, ec, 1, true, static_cast<uint64_t>(ht1), n1);
              } else {
                PutU8(out, 0);
                PutBytes(out, p, n1);
              }
              p += n1;
            } else {
              if (p >= end) return false;
              uint8_t flg = *p++;
              if (flg == 1) {
                if (!ReadSymRef(p, end, dc, 1, true, out)) return false;
              } else {
                if (!ReadSleb(p, end, &ht1, &n1)) return false;
                PutBytes(out, p, n1);
                p += n1;
              }
            }
            break;
          case 24:
          case 25:
            if (p >= end) return false;
            PutU8(out, *p++);
            if (!ReadUleb(p, end, &v1, &n1)) return false;
            PutBytes(out, p, n1);
            p += n1;
            for (int k = 0; k < 2; ++k) {
              if (!dc) {
                if (!ReadSleb(p, end, &ht1, &n1)) return false;
                if (ht1 >= 0) {
                  PutU8(out, 1);
                  EmitSymRef(out, ec, 1, true, static_cast<uint64_t>(ht1), n1);
                } else {
                  PutU8(out, 0);
                  PutBytes(out, p, n1);
                }
                p += n1;
              } else {
                if (p >= end) return false;
                uint8_t flg = *p++;
                if (flg == 1) {
                  if (!ReadSymRef(p, end, dc, 1, true, out)) return false;
                } else {
                  if (!ReadSleb(p, end, &ht2, &n2)) return false;
                  PutBytes(out, p, n2);
                  p += n2;
                }
              }
            }
            break;
          case 15:
          case 26:
          case 27:
          case 28:
          case 29:
          case 30:
            break;
          default:
            return false;
        }
        break;
      }
      case 0xFC: {
        uint64_t sub = 0, v1 = 0, v2 = 0;
        size_t ns = 0, n1 = 0, n2 = 0;
        if (!ReadUleb(p, end, &sub, &ns)) return false;
        PutBytes(out, p, ns);
        p += ns;
        if (sub <= 7) {
          // trunc_sat
        } else if (sub == 8 || sub == 12 || sub == 10 || sub == 14) {
          if (!ReadUleb(p, end, &v1, &n1)) return false;
          PutBytes(out, p, n1);
          p += n1;
          if (!ReadUleb(p, end, &v2, &n2)) return false;
          PutBytes(out, p, n2);
          p += n2;
        } else if (sub == 9 || sub == 13 || sub == 11 ||
                   (sub >= 15 && sub <= 17)) {
          if (!ReadUleb(p, end, &v1, &n1)) return false;
          PutBytes(out, p, n1);
          p += n1;
        } else {
          return false;
        }
        break;
      }
      case 0xFD: {
        uint64_t sub = 0;
        size_t ns = 0;
        if (!ReadUleb(p, end, &sub, &ns) || sub > 0x114) return false;
        PutBytes(out, p, ns);
        p += ns;
        if (sub <= 11 || sub == 92 || sub == 93) {
          if (!ProcMemArg(p, end, out, ec, dc)) return false;
        } else if (sub == 12 || sub == 13) {
          if (static_cast<size_t>(end - p) < 16) return false;
          PutBytes(out, p, 16);
          p += 16;
        } else if (sub >= 21 && sub <= 34) {
          if (p >= end) return false;
          PutU8(out, *p++);
        } else if (sub >= 84 && sub <= 91) {
          if (!ProcMemArg(p, end, out, ec, dc)) return false;
          if (p >= end) return false;
          PutU8(out, *p++);
        }
        break;
      }
      case 0xFE: {
        uint64_t sub = 0;
        size_t ns = 0;
        if (!ReadUleb(p, end, &sub, &ns)) return false;
        PutBytes(out, p, ns);
        p += ns;
        if (sub == 3) {
          if (p >= end) return false;
          PutU8(out, *p++);
        } else if (!ProcMemArg(p, end, out, ec, dc)) {
          return false;
        }
        break;
      }
      default:
        if (op >= 0x45 && op <= 0xC4) break;
        return false;
    }
  }
  return false;
}

bool ProcFunc(const uint8_t* fs,
              const uint8_t* fe,
              std::vector<uint8_t>* out,
              EncCtx* ec,
              DecCtx* dc) {
  const uint8_t* p = fs;
  uint64_t nd = 0;
  size_t nb = 0;
  if (!ReadUleb(p, fe, &nd, &nb)) return false;
  PutBytes(out, p, nb);
  p += nb;
  for (uint64_t d = 0; d < nd; ++d) {
    uint64_t cnt = 0;
    size_t nc = 0;
    if (!ReadUleb(p, fe, &cnt, &nc)) return false;
    PutBytes(out, p, nc);
    p += nc;
    if (!ProcValType(p, fe, out, ec, dc)) return false;
  }
  return ProcInstrSeq(p, fe, out, ec, dc, false);
}

bool HashShapeValType(const uint8_t*& p,
                      const uint8_t* end,
                      size_t rec_base,
                      const std::vector<uint64_t>& out_h,
                      std::vector<uint8_t>* shape) {
  if (p >= end) return false;
  uint8_t b = *p++;
  PutU8(shape, b);
  if (b == 0x63 || b == 0x64) {
    int64_t ht = 0;
    size_t n = 0;
    if (!ReadSleb(p, end, &ht, &n)) return false;
    p += n;
    if (ht < 0) {
      PutU8(shape, 0);
      PutSleb(shape, ht);
    } else if (static_cast<size_t>(ht) < out_h.size()) {
      PutU8(shape, 1);
      PutLe64(shape, out_h[static_cast<size_t>(ht)]);
    } else {
      PutU8(shape, 2);
      PutLe64(shape, static_cast<uint64_t>(static_cast<size_t>(ht) - rec_base));
    }
  }
  return true;
}

bool ParseTypeHashes(const uint8_t* sb,
                     const uint8_t* se,
                     std::vector<uint64_t>* out_h) {
  const uint8_t* q = sb;
  uint64_t ng = 0;
  size_t nb = 0;
  if (!ReadUleb(q, se, &ng, &nb)) return false;
  q += nb;
  out_h->clear();
  std::vector<uint8_t> shape;
  shape.reserve(256);

  for (uint64_t g = 0; g < ng; ++g) {
    if (q >= se) return false;
    size_t rec_base = out_h->size();
    uint64_t sub_cnt = 1;
    if (*q == 0x4E) {
      q++;
      size_t nr = 0;
      if (!ReadUleb(q, se, &sub_cnt, &nr)) return false;
      q += nr;
    }
    for (uint64_t s = 0; s < sub_cnt; ++s) {
      if (q >= se) return false;
      shape.clear();
      if (*q == 0x50 || *q == 0x4F) {
        PutU8(&shape, *q++);
        uint64_t nsup = 0;
        size_t nns = 0;
        if (!ReadUleb(q, se, &nsup, &nns)) return false;
        PutUleb(&shape, nsup);
        q += nns;
        for (uint64_t k = 0; k < nsup; ++k) {
          uint64_t sup = 0;
          size_t nsp = 0;
          if (!ReadUleb(q, se, &sup, &nsp)) return false;
          q += nsp;
          uint64_t ph = sup < out_h->size() ? (*out_h)[sup] : sup;
          PutLe64(&shape, ph);
        }
      }
      if (q >= se) return false;
      uint8_t ct = *q++;
      PutU8(&shape, ct);
      if (ct == 0x60) {
        for (int pr = 0; pr < 2; ++pr) {
          uint64_t vc = 0;
          size_t nvc = 0;
          if (!ReadUleb(q, se, &vc, &nvc)) return false;
          PutUleb(&shape, vc);
          q += nvc;
          for (uint64_t k = 0; k < vc; ++k) {
            if (!HashShapeValType(q, se, rec_base, *out_h, &shape)) {
              return false;
            }
          }
        }
      } else if (ct == 0x5F) {
        uint64_t fc = 0;
        size_t nfc = 0;
        if (!ReadUleb(q, se, &fc, &nfc)) return false;
        PutUleb(&shape, fc);
        q += nfc;
        for (uint64_t k = 0; k < fc; ++k) {
          if (q >= se) return false;
          if (*q == 0x78 || *q == 0x77) {
            PutU8(&shape, *q++);
          } else if (!HashShapeValType(q, se, rec_base, *out_h, &shape)) {
            return false;
          }
          if (q >= se) return false;
          PutU8(&shape, *q++);
        }
      } else if (ct == 0x5E) {
        if (q >= se) return false;
        if (*q == 0x78 || *q == 0x77) {
          PutU8(&shape, *q++);
        } else if (!HashShapeValType(q, se, rec_base, *out_h, &shape)) {
          return false;
        }
        if (q >= se) return false;
        PutU8(&shape, *q++);
      } else {
        return false;
      }
      out_h->push_back(HashBytes64(shape.data(), shape.size()));
    }
  }
  return q == se;
}

}  // namespace

bool IsWasmBinary(ConstBufferView image) {
  return image.size() >= sizeof(kWasmMagic) &&
         std::memcmp(image.begin(), kWasmMagic, sizeof(kWasmMagic)) == 0;
}

bool IsWasmRefs(ConstBufferView serialized_refs) {
  return serialized_refs.size() >= sizeof(kCawzMagic) &&
         std::memcmp(serialized_refs.begin(), kCawzMagic,
                     sizeof(kCawzMagic)) == 0;
}

status::Code SplitWasmBinary(ConstBufferView image,
                             std::vector<uint8_t>* skeleton,
                             std::vector<uint8_t>* serialized_refs) {
  if (!skeleton || !serialized_refs) return status::kStatusInvalidParam;
  skeleton->clear();
  serialized_refs->clear();
  if (!IsWasmBinary(image)) return status::kStatusInvalidOldImage;

  struct SecSpan {
    const uint8_t* raw;
    const uint8_t* b;
    const uint8_t* e;
    uint8_t id;
    uint8_t snb;
  };
  std::vector<SecSpan> secs;
  secs.reserve(16);

  const uint8_t* w = image.begin();
  const uint8_t* p = w + 8;
  const uint8_t* end = w + image.size();
  const uint8_t *type_b = nullptr, *type_e = nullptr;
  const uint8_t *imp_b = nullptr, *imp_e = nullptr;
  const uint8_t *func_b = nullptr, *func_e = nullptr;
  const uint8_t *glob_b = nullptr, *glob_e = nullptr;
  const uint8_t *code_b = nullptr, *code_e = nullptr;
  const uint8_t *data_b = nullptr, *data_e = nullptr;

  while (p < end) {
    if (secs.size() >= kMaxSections) return status::kStatusInvalidOldImage;
    const uint8_t* sr = p;
    uint8_t sid = *p++;
    if (sid > 13) return status::kStatusInvalidOldImage;
    uint64_t sl = 0;
    size_t sn = 0;
    if (!ReadUleb(p, end, &sl, &sn)) return status::kStatusInvalidOldImage;
    if (sl > static_cast<size_t>(end - p) - sn) {
      return status::kStatusInvalidOldImage;
    }
    const uint8_t* sb = p + sn;
    const uint8_t* se = sb + sl;
    secs.push_back({sr, sb, se, sid, static_cast<uint8_t>(sn)});
    if (sid == 1) {
      type_b = sb;
      type_e = se;
    } else if (sid == 2) {
      imp_b = sb;
      imp_e = se;
    } else if (sid == 3) {
      func_b = sb;
      func_e = se;
    } else if (sid == 6) {
      glob_b = sb;
      glob_e = se;
    } else if (sid == 10) {
      code_b = sb;
      code_e = se;
    } else if (sid == 11) {
      data_b = sb;
      data_e = se;
    }
    p = se;
  }
  if (p != end || secs.empty()) return status::kStatusInvalidOldImage;

  // Pass 1A: Passive/active Data segments (Section 11) for const String globals
  struct Slice {
    const uint8_t* ptr = nullptr;
    size_t len = 0;
  };
  std::vector<Slice> data_seg;
  if (data_b) {
    const uint8_t* q = data_b;
    uint64_t nd = 0;
    size_t nn = 0;
    if (ReadUleb(q, data_e, &nd, &nn) && nd <= 1048576) {
      q += nn;
      data_seg.reserve(static_cast<size_t>(nd));
      std::vector<uint8_t> dm;
      for (uint64_t i = 0; i < nd && q < data_e; ++i) {
        uint64_t fl = 0;
        size_t nfl = 0;
        if (!ReadUleb(q, data_e, &fl, &nfl)) break;
        q += nfl;
        if (fl == 0) {
          dm.clear();
          if (!ProcInstrSeq(q, data_e, &dm, nullptr, nullptr, true)) break;
        } else if (fl == 2) {
          uint64_t m = 0;
          size_t nm = 0;
          if (!ReadUleb(q, data_e, &m, &nm)) break;
          q += nm;
          dm.clear();
          if (!ProcInstrSeq(q, data_e, &dm, nullptr, nullptr, true)) break;
        } else if (fl != 1) {
          break;
        }
        uint64_t bl = 0;
        size_t nbl = 0;
        if (!ReadUleb(q, data_e, &bl, &nbl)) break;
        q += nbl;
        if (bl > static_cast<size_t>(data_e - q)) break;
        data_seg.push_back({q, static_cast<size_t>(bl)});
        q += bl;
      }
    }
  }

  // Pass 1B: Structural Type hashes (Section 1 — best-effort pre-pass)
  std::vector<uint64_t> th;
  if (type_b) {
    (void)ParseTypeHashes(type_b, type_e, &th);
  }

  // Pass 1C: Imported Functions & Globals (Section 2 — module.field name hash)
  std::vector<uint64_t> imp_fh;
  std::vector<uint64_t> imp_gh;
  if (imp_b) {
    const uint8_t* q = imp_b;
    uint64_t ni = 0;
    size_t nn = 0;
    if (ReadUleb(q, imp_e, &ni, &nn)) {
      q += nn;
      std::vector<uint8_t> dm;
      for (uint64_t i = 0; i < ni; ++i) {
        const uint8_t* name_start = q;
        uint64_t ml = 0, nl = 0;
        size_t n1 = 0, n2 = 0;
        if (!ReadUleb(q, imp_e, &ml, &n1) ||
            ml > static_cast<size_t>(imp_e - q) - n1) {
          break;
        }
        q += n1 + ml;
        if (!ReadUleb(q, imp_e, &nl, &n2) ||
            nl > static_cast<size_t>(imp_e - q) - n2) {
          break;
        }
        q += n2 + nl;
        uint64_t nh =
            HashBytes64(name_start, static_cast<size_t>(q - name_start));
        if (q >= imp_e) break;
        uint8_t kd = *q++;
        if (kd == 0) {
          uint64_t ti = 0;
          size_t nt = 0;
          if (!ReadUleb(q, imp_e, &ti, &nt)) break;
          q += nt;
          imp_fh.push_back(nh);
        } else if (kd == 1) {
          if (!ProcValType(q, imp_e, &dm, nullptr, nullptr)) break;
          uint64_t fl = 0, mn = 0;
          size_t nf = 0, nm = 0;
          if (!ReadUleb(q, imp_e, &fl, &nf)) break;
          q += nf;
          if (!ReadUleb(q, imp_e, &mn, &nm)) break;
          q += nm;
          if ((fl & 1) != 0) {
            uint64_t mx = 0;
            size_t nx = 0;
            if (!ReadUleb(q, imp_e, &mx, &nx)) break;
            q += nx;
          }
        } else if (kd == 2) {
          uint64_t fl = 0, mn = 0;
          size_t nf = 0, nm = 0;
          if (!ReadUleb(q, imp_e, &fl, &nf)) break;
          q += nf;
          if (!ReadUleb(q, imp_e, &mn, &nm)) break;
          q += nm;
          if ((fl & 1) != 0) {
            uint64_t mx = 0;
            size_t nx = 0;
            if (!ReadUleb(q, imp_e, &mx, &nx)) break;
            q += nx;
          }
        } else if (kd == 3) {
          dm.clear();
          if (!ProcValType(q, imp_e, &dm, nullptr, nullptr) || q >= imp_e) {
            break;
          }
          q++;
          imp_gh.push_back(nh);
        } else if (kd == 4) {
          if (q >= imp_e) break;
          q++;
          uint64_t ti = 0;
          size_t nt = 0;
          if (!ReadUleb(q, imp_e, &ti, &nt)) break;
          q += nt;
        } else {
          break;
        }
      }
    }
  }

  // Pass 1D: Global constant DAG hashes (Section 6 + Section 11 UTF bytes)
  EncCtx g_ec;
  g_ec.sym[0].BuildForward(imp_fh);
  g_ec.sym[1].BuildForward(th);
  g_ec.sym[2].BuildForward(imp_gh);

  std::vector<uint64_t> gh = imp_gh;
  if (glob_b) {
    const uint8_t* q = glob_b;
    uint64_t ng = 0;
    size_t nn = 0;
    if (ReadUleb(q, glob_e, &ng, &nn)) {
      q += nn;
      std::vector<uint8_t> gbuf;
      gbuf.reserve(256);
      for (uint64_t i = 0; i < ng; ++i) {
        gbuf.clear();
        g_ec.ord_stream.clear();
        g_ec.lit_stream.clear();
        g_ec.pad_tmp.clear();
        g_ec.data_seg_refs.clear();
        g_ec.site_idx = 0;
        g_ec.last_pad_site = 0;
        g_ec.pad_cnt = 0;
        g_ec.prev_i32 = 0;
        g_ec.prev_mem = 0;
        if (!ProcValType(q, glob_e, &gbuf, &g_ec, nullptr) || q >= glob_e) {
          break;
        }
        PutU8(&gbuf, *q++);
        if (!ProcInstrSeq(q, glob_e, &gbuf, &g_ec, nullptr, true)) {
          break;
        }
        for (uint64_t d1 : g_ec.data_seg_refs) {
          if (d1 < data_seg.size() &&
              data_seg[static_cast<size_t>(d1)].len <= 4096) {
            PutBytes(&gbuf, data_seg[static_cast<size_t>(d1)].ptr,
                     data_seg[static_cast<size_t>(d1)].len);
          }
        }
        uint64_t g_hash = HashBytes64(gbuf.data(), gbuf.size());
        gh.push_back(g_hash);
        g_ec.sym[2].PushHash(g_hash);
      }
    }
  }

  // Pass 1E: Function hashes (Section 3 Signature Hash + Local Declarations)
  std::vector<uint64_t> fh = imp_fh;
  if (code_b) {
    const uint8_t* q = code_b;
    uint64_t nf = 0;
    size_t nn = 0;
    if (!ReadUleb(q, code_e, &nf, &nn)) return status::kStatusInvalidOldImage;
    q += nn;
    const uint8_t* fq = func_b;
    if (fq) {
      uint64_t fnf = 0;
      size_t fnn = 0;
      if (ReadUleb(fq, func_e, &fnf, &fnn)) fq += fnn;
    }
    std::vector<uint8_t> fbuf;
    fbuf.reserve(256);
    for (uint64_t i = 0; i < nf; ++i) {
      uint64_t bsz = 0;
      size_t nbs = 0;
      if (!ReadUleb(q, code_e, &bsz, &nbs) ||
          bsz > static_cast<size_t>(code_e - q) - nbs) {
        return status::kStatusInvalidOldImage;
      }
      fbuf.clear();
      g_ec.ord_stream.clear();
      g_ec.lit_stream.clear();
      g_ec.pad_tmp.clear();
      g_ec.site_idx = 0;
      g_ec.last_pad_site = 0;
      g_ec.pad_cnt = 0;
      if (fq && fq < func_e) {
        uint64_t tidx = 0;
        size_t nt = 0;
        if (ReadUleb(fq, func_e, &tidx, &nt)) {
          fq += nt;
          uint64_t t_sh = tidx < th.size() ? th[static_cast<size_t>(tidx)]
                                           : tidx;
          PutLe64(&fbuf, t_sh);
        }
      }
      const uint8_t* lp = q + nbs;
      const uint8_t* le = lp + bsz;
      uint64_t nd = 0;
      size_t nb2 = 0;
      if (ReadUleb(lp, le, &nd, &nb2)) {
        PutBytes(&fbuf, lp, nb2);
        lp += nb2;
        for (uint64_t d = 0; d < nd; ++d) {
          uint64_t cnt = 0;
          size_t nc = 0;
          if (!ReadUleb(lp, le, &cnt, &nc)) break;
          PutBytes(&fbuf, lp, nc);
          lp += nc;
          if (!ProcValType(lp, le, &fbuf, &g_ec, nullptr)) break;
        }
      }
      fh.push_back(HashBytes64(fbuf.data(), fbuf.size()));
      q += nbs + bsz;
    }
  }

  EncCtx ec;
  ec.sym[0].BuildForward(fh);
  ec.sym[1].BuildForward(th);
  ec.sym[2].BuildForward(gh);
  ec.ord_stream.reserve(16384);
  ec.lit_stream.reserve(16384);
  ec.pad_tmp.reserve(1024);

  skeleton->reserve(image.size() + image.size() / 8);
  PutBytes(skeleton, w, 8);
  std::vector<uint8_t> code_orig_nbs;
  std::vector<uint8_t> sec_meta;
  sec_meta.reserve(secs.size());
  size_t rewritten_sections = 0;

  for (const SecSpan& sec : secs) {
    uint8_t sid = sec.id;
    const uint8_t* sb = sec.b;
    const uint8_t* se = sec.e;
    if (sid == 6 || sid == 9 || sid == 10) {
      size_t save_sk = skeleton->size();
      size_t save_ord = ec.ord_stream.size();
      size_t save_lit = ec.lit_stream.size();
      size_t save_site = ec.site_idx;
      size_t save_lps = ec.last_pad_site;
      size_t save_pc = ec.pad_cnt;
      size_t save_pt = ec.pad_tmp.size();
      size_t save_nbs = code_orig_nbs.size();
      int64_t save_pi = ec.prev_i32;
      int64_t save_pm = ec.prev_mem;

      PutU8(skeleton, sid);
      size_t len_pos = skeleton->size();
      PutLe32(skeleton, 0);
      size_t s0 = skeleton->size();
      bool ok = true;

      if (sid == 6) {
        const uint8_t* q = sb;
        uint64_t ng = 0;
        size_t nn = 0;
        ok = ReadUleb(q, se, &ng, &nn);
        if (ok) {
          PutBytes(skeleton, q, nn);
          q += nn;
          for (uint64_t g = 0; g < ng && ok; ++g) {
            if (!ProcValType(q, se, skeleton, &ec, nullptr) || q >= se) {
              ok = false;
              break;
            }
            PutU8(skeleton, *q++);
            if (!ProcInstrSeq(q, se, skeleton, &ec, nullptr, true)) {
              ok = false;
              break;
            }
          }
          if (q != se) ok = false;
        }
      } else if (sid == 9) {
        const uint8_t* q = sb;
        uint64_t nseg = 0;
        size_t nn = 0;
        ok = ReadUleb(q, se, &nseg, &nn);
        if (ok) {
          PutBytes(skeleton, q, nn);
          q += nn;
          for (uint64_t k = 0; k < nseg && ok; ++k) {
            uint64_t fl = 0;
            size_t nfl = 0;
            if (!ReadUleb(q, se, &fl, &nfl)) {
              ok = false;
              break;
            }
            PutBytes(skeleton, q, nfl);
            q += nfl;
            if (fl == 0 || fl == 2) {
              if (fl == 2) {
                uint64_t tidx = 0;
                size_t ntidx = 0;
                if (!ReadUleb(q, se, &tidx, &ntidx)) {
                  ok = false;
                  break;
                }
                PutBytes(skeleton, q, ntidx);
                q += ntidx;
              }
              if (!ProcInstrSeq(q, se, skeleton, &ec, nullptr, true)) {
                ok = false;
                break;
              }
              if (fl == 2) {
                if (q >= se) {
                  ok = false;
                  break;
                }
                PutU8(skeleton, *q++);
              }
              uint64_t fc = 0;
              size_t nfc = 0;
              if (!ReadUleb(q, se, &fc, &nfc)) {
                ok = false;
                break;
              }
              PutBytes(skeleton, q, nfc);
              q += nfc;
              for (uint64_t j = 0; j < fc; ++j) {
                uint64_t fi = 0;
                size_t nfi = 0;
                if (!ReadUleb(q, se, &fi, &nfi)) {
                  ok = false;
                  break;
                }
                EmitSymRef(skeleton, &ec, 0, false, fi, nfi);
                q += nfi;
              }
            } else if (fl == 1 || fl == 3) {
              if (q >= se) {
                ok = false;
                break;
              }
              PutU8(skeleton, *q++);
              uint64_t fc = 0;
              size_t nfc = 0;
              if (!ReadUleb(q, se, &fc, &nfc)) {
                ok = false;
                break;
              }
              PutBytes(skeleton, q, nfc);
              q += nfc;
              for (uint64_t j = 0; j < fc; ++j) {
                uint64_t fi = 0;
                size_t nfi = 0;
                if (!ReadUleb(q, se, &fi, &nfi)) {
                  ok = false;
                  break;
                }
                EmitSymRef(skeleton, &ec, 0, false, fi, nfi);
                q += nfi;
              }
            } else if (fl == 4 || fl == 6) {
              if (fl == 6) {
                uint64_t tidx = 0;
                size_t ntidx = 0;
                if (!ReadUleb(q, se, &tidx, &ntidx)) {
                  ok = false;
                  break;
                }
                PutBytes(skeleton, q, ntidx);
                q += ntidx;
              }
              if (!ProcInstrSeq(q, se, skeleton, &ec, nullptr, true)) {
                ok = false;
                break;
              }
              if (fl == 6 && !ProcValType(q, se, skeleton, &ec, nullptr)) {
                ok = false;
                break;
              }
              uint64_t fc = 0;
              size_t nfc = 0;
              if (!ReadUleb(q, se, &fc, &nfc)) {
                ok = false;
                break;
              }
              PutBytes(skeleton, q, nfc);
              q += nfc;
              for (uint64_t j = 0; j < fc && ok; ++j) {
                ok = ProcInstrSeq(q, se, skeleton, &ec, nullptr, true);
              }
            } else if (fl == 5 || fl == 7) {
              if (!ProcValType(q, se, skeleton, &ec, nullptr)) {
                ok = false;
                break;
              }
              uint64_t fc = 0;
              size_t nfc = 0;
              if (!ReadUleb(q, se, &fc, &nfc)) {
                ok = false;
                break;
              }
              PutBytes(skeleton, q, nfc);
              q += nfc;
              for (uint64_t j = 0; j < fc && ok; ++j) {
                ok = ProcInstrSeq(q, se, skeleton, &ec, nullptr, true);
              }
            } else {
              ok = false;
            }
          }
          if (q != se) ok = false;
        }
      } else if (sid == 10) {
        const uint8_t* q = sb;
        uint64_t nf = 0;
        size_t nn = 0;
        ok = ReadUleb(q, se, &nf, &nn);
        if (ok) {
          PutBytes(skeleton, q, nn);
          q += nn;
          for (uint64_t fi = 0; fi < nf && ok; ++fi) {
            uint64_t bsz = 0;
            size_t nbs = 0;
            if (!ReadUleb(q, se, &bsz, &nbs) ||
                bsz > static_cast<size_t>(se - q) - nbs) {
              ok = false;
              break;
            }
            size_t fp = skeleton->size();
            PutLe32(skeleton, 0);
            size_t fs0 = skeleton->size();
            if (!ProcFunc(q + nbs, q + nbs + bsz, skeleton, &ec, nullptr)) {
              ok = false;
              break;
            }
            uint32_t flen = static_cast<uint32_t>(skeleton->size() - fs0);
            PatchLe32(skeleton, fp, flen);
            PutU8(&code_orig_nbs, static_cast<uint8_t>(nbs));
            q += nbs + bsz;
          }
          if (q != se) ok = false;
        }
      }

      if (!ok) {
        skeleton->resize(save_sk);
        ec.ord_stream.resize(save_ord);
        ec.lit_stream.resize(save_lit);
        ec.site_idx = save_site;
        ec.last_pad_site = save_lps;
        ec.pad_cnt = save_pc;
        ec.pad_tmp.resize(save_pt);
        code_orig_nbs.resize(save_nbs);
        ec.prev_i32 = save_pi;
        ec.prev_mem = save_pm;
        PutBytes(skeleton, sec.raw, static_cast<size_t>(se - sec.raw));
        PutU8(&sec_meta, 0);
      } else {
        uint32_t clen = static_cast<uint32_t>(skeleton->size() - s0);
        PatchLe32(skeleton, len_pos, clen);
        PutU8(&sec_meta, sec.snb);
        rewritten_sections++;
      }
    } else {
      PutBytes(skeleton, sec.raw, static_cast<size_t>(se - sec.raw));
      PutU8(&sec_meta, 0);
    }
  }

  if (rewritten_sections == 0) {
    skeleton->clear();
    return status::kStatusInvalidOldImage;
  }

  serialized_refs->reserve(16384 + ec.ord_stream.size() + ec.lit_stream.size());
  PutBytes(serialized_refs, kCawzMagic, sizeof(kCawzMagic));
  PutUleb(serialized_refs, sec_meta.size());
  PutBytes(serialized_refs, sec_meta.data(), sec_meta.size());
  for (int k = 0; k < 3; ++k) {
    PutUleb(serialized_refs, ec.sym[k].n);
    for (uint16_t t : ec.sym[k].tag) {
      PutLe16(serialized_refs, t);
    }
  }
  PutUleb(serialized_refs, code_orig_nbs.size());
  PutBytes(serialized_refs, code_orig_nbs.data(), code_orig_nbs.size());
  PutUleb(serialized_refs, ec.pad_cnt);
  PutUleb(serialized_refs, ec.pad_tmp.size());
  PutBytes(serialized_refs, ec.pad_tmp.data(), ec.pad_tmp.size());
  PutUleb(serialized_refs, ec.ord_stream.size());
  PutBytes(serialized_refs, ec.ord_stream.data(), ec.ord_stream.size());
  PutUleb(serialized_refs, ec.lit_stream.size());
  PutBytes(serialized_refs, ec.lit_stream.data(), ec.lit_stream.size());

  std::vector<uint8_t> verified;
  if (MergeWasmBinary(
          ConstBufferView(skeleton->data(), skeleton->size()),
          ConstBufferView(serialized_refs->data(), serialized_refs->size()),
          &verified) != status::kStatusSuccess ||
      verified.size() != image.size() ||
      std::memcmp(verified.data(), image.begin(), image.size()) != 0) {
    skeleton->clear();
    serialized_refs->clear();
    return status::kStatusInvalidOldImage;
  }

  return status::kStatusSuccess;
}

status::Code MergeWasmBinary(ConstBufferView skeleton,
                             ConstBufferView serialized_refs,
                             std::vector<uint8_t>* output) {
  if (!output) return status::kStatusInvalidParam;
  output->clear();
  if (!IsWasmBinary(skeleton) || !IsWasmRefs(serialized_refs)) {
    return status::kStatusPatchReadError;
  }

  const uint8_t* rp = serialized_refs.begin() + sizeof(kCawzMagic);
  const uint8_t* re = serialized_refs.end();
  uint64_t n_sec = 0;
  size_t nb = 0;
  if (!ReadUleb(rp, re, &n_sec, &nb) || n_sec > kMaxSections) {
    return status::kStatusPatchReadError;
  }
  rp += nb;
  if (n_sec > static_cast<size_t>(re - rp)) {
    return status::kStatusPatchReadError;
  }
  const uint8_t* sec_meta = rp;
  rp += n_sec;

  DecCtx dc;
  for (int k = 0; k < 3; ++k) {
    uint64_t n = 0;
    if (!ReadUleb(rp, re, &n, &nb)) return status::kStatusPatchReadError;
    rp += nb;
    if (n > static_cast<size_t>(re - rp) / 2) {
      return status::kStatusPatchReadError;
    }
    std::vector<uint16_t> tags(static_cast<size_t>(n));
    for (size_t i = 0; i < static_cast<size_t>(n); ++i) {
      if (!ReadLe16(rp, re, &tags[i])) return status::kStatusPatchReadError;
    }
    dc.sym[k].BuildInverse(tags);
  }

  uint64_t n_nbs = 0;
  if (!ReadUleb(rp, re, &n_nbs, &nb)) return status::kStatusPatchReadError;
  rp += nb;
  if (n_nbs > static_cast<size_t>(re - rp)) {
    return status::kStatusPatchReadError;
  }
  const uint8_t* code_nbs = rp;
  rp += n_nbs;

  uint64_t pad_cnt = 0, pad_len = 0;
  if (!ReadUleb(rp, re, &pad_cnt, &nb)) return status::kStatusPatchReadError;
  rp += nb;
  if (!ReadUleb(rp, re, &pad_len, &nb)) return status::kStatusPatchReadError;
  rp += nb;
  if (pad_len > static_cast<size_t>(re - rp)) {
    return status::kStatusPatchReadError;
  }
  dc.pad_p = rp;
  dc.pad_end = rp + pad_len;
  dc.pad_rem = static_cast<size_t>(pad_cnt);
  if (!AdvancePad(&dc)) return status::kStatusPatchReadError;
  rp += pad_len;

  uint64_t ord_len = 0;
  if (!ReadUleb(rp, re, &ord_len, &nb)) return status::kStatusPatchReadError;
  rp += nb;
  if (ord_len > static_cast<size_t>(re - rp)) {
    return status::kStatusPatchReadError;
  }
  dc.ord_p = rp;
  dc.ord_end = rp + ord_len;
  rp += ord_len;

  uint64_t lit_len = 0;
  if (!ReadUleb(rp, re, &lit_len, &nb)) return status::kStatusPatchReadError;
  rp += nb;
  if (lit_len > static_cast<size_t>(re - rp)) {
    return status::kStatusPatchReadError;
  }
  dc.lit_p = rp;
  dc.lit_end = rp + lit_len;
  rp += lit_len;
  if (rp != re) return status::kStatusPatchReadError;

  output->reserve(skeleton.size());
  PutBytes(output, skeleton.begin(), 8);
  const uint8_t* sp = skeleton.begin() + 8;
  const uint8_t* se = skeleton.end();
  size_t nbs_idx = 0;
  std::vector<uint8_t> sec_buf;
  sec_buf.reserve(65536);

  for (size_t s = 0; s < static_cast<size_t>(n_sec); ++s) {
    if (sp >= se) return status::kStatusPatchReadError;
    uint8_t meta = sec_meta[s];
    if (meta == 0) {
      uint8_t sid = *sp++;
      uint64_t sl = 0;
      size_t sn = 0;
      if (!ReadUleb(sp, se, &sl, &sn) ||
          sl > static_cast<size_t>(se - sp) - sn) {
        return status::kStatusPatchReadError;
      }
      PutU8(output, sid);
      PutBytes(output, sp, sn + static_cast<size_t>(sl));
      sp += sn + sl;
    } else {
      if (meta > 10) return status::kStatusPatchReadError;
      uint8_t sid = *sp++;
      uint32_t clen = 0;
      if (!ReadLe32(sp, se, &clen) || clen > static_cast<size_t>(se - sp)) {
        return status::kStatusPatchReadError;
      }
      const uint8_t* sb = sp;
      const uint8_t* send = sp + clen;
      sp = send;
      sec_buf.clear();

      if (sid == 6) {
        const uint8_t* q = sb;
        uint64_t ng = 0;
        size_t nn = 0;
        if (!ReadUleb(q, send, &ng, &nn)) return status::kStatusPatchReadError;
        PutBytes(&sec_buf, q, nn);
        q += nn;
        for (uint64_t g = 0; g < ng; ++g) {
          if (!ProcValType(q, send, &sec_buf, nullptr, &dc) || q >= send) {
            return status::kStatusPatchReadError;
          }
          PutU8(&sec_buf, *q++);
          if (!ProcInstrSeq(q, send, &sec_buf, nullptr, &dc, true)) {
            return status::kStatusPatchReadError;
          }
        }
        if (q != send) return status::kStatusPatchReadError;
      } else if (sid == 9) {
        const uint8_t* q = sb;
        uint64_t nseg = 0;
        size_t nn = 0;
        if (!ReadUleb(q, send, &nseg, &nn)) {
          return status::kStatusPatchReadError;
        }
        PutBytes(&sec_buf, q, nn);
        q += nn;
        for (uint64_t k = 0; k < nseg; ++k) {
          uint64_t fl = 0;
          size_t nfl = 0;
          if (!ReadUleb(q, send, &fl, &nfl)) {
            return status::kStatusPatchReadError;
          }
          PutBytes(&sec_buf, q, nfl);
          q += nfl;
          if (fl == 0 || fl == 2) {
            if (fl == 2) {
              uint64_t tidx = 0;
              size_t ntidx = 0;
              if (!ReadUleb(q, send, &tidx, &ntidx)) {
                return status::kStatusPatchReadError;
              }
              PutBytes(&sec_buf, q, ntidx);
              q += ntidx;
            }
            if (!ProcInstrSeq(q, send, &sec_buf, nullptr, &dc, true)) {
              return status::kStatusPatchReadError;
            }
            if (fl == 2) {
              if (q >= send) return status::kStatusPatchReadError;
              PutU8(&sec_buf, *q++);
            }
            uint64_t fc = 0;
            size_t nfc = 0;
            if (!ReadUleb(q, send, &fc, &nfc)) {
              return status::kStatusPatchReadError;
            }
            PutBytes(&sec_buf, q, nfc);
            q += nfc;
            for (uint64_t j = 0; j < fc; ++j) {
              if (!ReadSymRef(q, send, &dc, 0, false, &sec_buf)) {
                return status::kStatusPatchReadError;
              }
            }
          } else if (fl == 1 || fl == 3) {
            if (q >= send) return status::kStatusPatchReadError;
            PutU8(&sec_buf, *q++);
            uint64_t fc = 0;
            size_t nfc = 0;
            if (!ReadUleb(q, send, &fc, &nfc)) {
              return status::kStatusPatchReadError;
            }
            PutBytes(&sec_buf, q, nfc);
            q += nfc;
            for (uint64_t j = 0; j < fc; ++j) {
              if (!ReadSymRef(q, send, &dc, 0, false, &sec_buf)) {
                return status::kStatusPatchReadError;
              }
            }
          } else if (fl == 4 || fl == 6) {
            if (fl == 6) {
              uint64_t tidx = 0;
              size_t ntidx = 0;
              if (!ReadUleb(q, send, &tidx, &ntidx)) {
                return status::kStatusPatchReadError;
              }
              PutBytes(&sec_buf, q, ntidx);
              q += ntidx;
            }
            if (!ProcInstrSeq(q, send, &sec_buf, nullptr, &dc, true)) {
              return status::kStatusPatchReadError;
            }
            if (fl == 6 && !ProcValType(q, send, &sec_buf, nullptr, &dc)) {
              return status::kStatusPatchReadError;
            }
            uint64_t fc = 0;
            size_t nfc = 0;
            if (!ReadUleb(q, send, &fc, &nfc)) {
              return status::kStatusPatchReadError;
            }
            PutBytes(&sec_buf, q, nfc);
            q += nfc;
            for (uint64_t j = 0; j < fc; ++j) {
              if (!ProcInstrSeq(q, send, &sec_buf, nullptr, &dc, true)) {
                return status::kStatusPatchReadError;
              }
            }
          } else if (fl == 5 || fl == 7) {
            if (!ProcValType(q, send, &sec_buf, nullptr, &dc)) {
              return status::kStatusPatchReadError;
            }
            uint64_t fc = 0;
            size_t nfc = 0;
            if (!ReadUleb(q, send, &fc, &nfc)) {
              return status::kStatusPatchReadError;
            }
            PutBytes(&sec_buf, q, nfc);
            q += nfc;
            for (uint64_t j = 0; j < fc; ++j) {
              if (!ProcInstrSeq(q, send, &sec_buf, nullptr, &dc, true)) {
                return status::kStatusPatchReadError;
              }
            }
          } else {
            return status::kStatusPatchReadError;
          }
        }
        if (q != send) return status::kStatusPatchReadError;
      } else if (sid == 10) {
        const uint8_t* q = sb;
        uint64_t nf = 0;
        size_t nn = 0;
        if (!ReadUleb(q, send, &nf, &nn)) {
          return status::kStatusPatchReadError;
        }
        PutBytes(&sec_buf, q, nn);
        q += nn;
        std::vector<uint8_t> fbody;
        fbody.reserve(4096);
        for (uint64_t fi = 0; fi < nf; ++fi) {
          uint32_t flen = 0;
          if (!ReadLe32(q, send, &flen) ||
              flen > static_cast<size_t>(send - q) || nbs_idx >= n_nbs) {
            return status::kStatusPatchReadError;
          }
          fbody.clear();
          if (!ProcFunc(q, q + flen, &fbody, nullptr, &dc)) {
            return status::kStatusPatchReadError;
          }
          uint8_t orig_nbs = code_nbs[nbs_idx++];
          if (orig_nbs == 0 || orig_nbs > 10 ||
              MinUlebLen(fbody.size()) > orig_nbs) {
            return status::kStatusPatchReadError;
          }
          PutUlebPadded(&sec_buf, fbody.size(), orig_nbs);
          PutBytes(&sec_buf, fbody.data(), fbody.size());
          q += flen;
        }
        if (q != send) return status::kStatusPatchReadError;
      } else {
        return status::kStatusPatchReadError;
      }

      if (MinUlebLen(sec_buf.size()) > meta) {
        return status::kStatusPatchReadError;
      }
      PutU8(output, sid);
      PutUlebPadded(output, sec_buf.size(), meta);
      PutBytes(output, sec_buf.data(), sec_buf.size());
    }
  }
  if (sp != se || nbs_idx != n_nbs || dc.ord_p != dc.ord_end ||
      dc.lit_p != dc.lit_end || dc.pad_p != dc.pad_end || dc.pad_rem != 0 ||
      dc.next_pad_site != static_cast<size_t>(-1)) {
    return status::kStatusPatchReadError;
  }
  return status::kStatusSuccess;
}

}  // namespace zucchini
