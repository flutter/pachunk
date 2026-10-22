// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "components/zucchini/wasm_zucchini.h"

#undef NDEBUG
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "components/zucchini/zucchini_api.h"
#include "components/zucchini/zucchini_split.h"

namespace {

void PutUleb(std::vector<uint8_t>* out, uint64_t v) {
  do {
    uint8_t b = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    if (v != 0) b |= 0x80;
    out->push_back(b);
  } while (v != 0);
}

void PutUlebPadded(std::vector<uint8_t>* out, uint64_t v, size_t n) {
  for (size_t i = 0; i < n; ++i) {
    uint8_t b = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    if (i + 1 < n) b |= 0x80;
    out->push_back(b);
  }
}

void PutSleb(std::vector<uint8_t>* out, int64_t v) {
  bool more = true;
  while (more) {
    uint8_t b = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    more = !((v == 0 && (b & 0x40) == 0) || (v == -1 && (b & 0x40) != 0));
    if (more) b |= 0x80;
    out->push_back(b);
  }
}

void AddSection(std::vector<uint8_t>* wasm,
                uint8_t id,
                const std::vector<uint8_t>& body,
                size_t pad_len = 0) {
  wasm->push_back(id);
  if (pad_len > 0) {
    PutUlebPadded(wasm, body.size(), pad_len);
  } else {
    PutUleb(wasm, body.size());
  }
  wasm->insert(wasm->end(), body.begin(), body.end());
}

// Builds a non-GC linear-memory Wasm module (with 5-byte padded relocation
// LEB128s, SIMD 0xFD v128 ops, Element table, and shifted indices).
std::vector<uint8_t> BuildLinearWasmModule(size_t extra_imports,
                                           int64_t rodata_delta) {
  std::vector<uint8_t> w = {0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00};

  // Section 1: Type (1 func type () -> i32)
  std::vector<uint8_t> sec_type;
  PutUleb(&sec_type, 1);
  sec_type.insert(sec_type.end(), {0x60, 0x00, 0x01, 0x7F});
  AddSection(&w, 1, sec_type);

  // Section 2: Import (1 + extra_imports imported funcs)
  std::vector<uint8_t> sec_imp;
  PutUleb(&sec_imp, 1 + extra_imports);
  for (size_t i = 0; i < 1 + extra_imports; ++i) {
    char fname[32];
    int flen = std::snprintf(fname, sizeof(fname), "imp_%zu", i);
    PutUleb(&sec_imp, 3);
    sec_imp.insert(sec_imp.end(), {'e', 'n', 'v'});
    PutUleb(&sec_imp, static_cast<uint64_t>(flen));
    sec_imp.insert(sec_imp.end(), fname, fname + flen);
    sec_imp.push_back(0x00);
    PutUleb(&sec_imp, 0);
  }
  AddSection(&w, 2, sec_imp);

  // Section 3: Function (8 functions)
  const size_t n_funcs = 8;
  std::vector<uint8_t> sec_func;
  PutUleb(&sec_func, n_funcs);
  for (size_t i = 0; i < n_funcs; ++i) PutUleb(&sec_func, 0);
  AddSection(&w, 3, sec_func);

  // Section 4: Table
  AddSection(&w, 4, {0x01, 0x70, 0x00, 0x10});
  // Section 5: Memory
  AddSection(&w, 5, {0x01, 0x00, 0x02});

  // Section 6: Global (2 globals)
  std::vector<uint8_t> sec_glob;
  PutUleb(&sec_glob, 2);
  sec_glob.insert(sec_glob.end(), {0x7F, 0x01, 0x41});
  PutSleb(&sec_glob, 0x10000 + rodata_delta);
  sec_glob.push_back(0x0B);
  sec_glob.insert(sec_glob.end(), {0x7F, 0x00, 0x41});
  PutSleb(&sec_glob, 0x20000 + rodata_delta);
  sec_glob.push_back(0x0B);
  AddSection(&w, 6, sec_glob, 5);  // Explicitly test non-canonical 5B section!

  // Section 9: Element segment with function indices
  std::vector<uint8_t> sec_elem;
  PutUleb(&sec_elem, 1);
  PutUleb(&sec_elem, 0);
  sec_elem.insert(sec_elem.end(), {0x41, 0x00, 0x0B});
  PutUleb(&sec_elem, 2);
  PutUleb(&sec_elem, 1 + extra_imports + 1);
  PutUleb(&sec_elem, 1 + extra_imports + 2);
  AddSection(&w, 9, sec_elem);

  // Section 10: Code (includes non-canonical 5B padded LEB128 + SIMD 0xFD)
  std::vector<uint8_t> sec_code;
  PutUleb(&sec_code, n_funcs);
  for (size_t i = 0; i < n_funcs; ++i) {
    std::vector<uint8_t> fb;
    PutUleb(&fb, 1);
    PutUleb(&fb, 1);
    fb.push_back(0x7B);  // v128 local
    // global.get 1
    fb.push_back(0x23);
    PutUlebPadded(&fb, 1, 5);  // Test non-canonical 5-byte ULEB128 preservation!
    // i32.load align=2 offset=(4096 + rodata_delta + i*16)
    fb.push_back(0x28);
    PutUleb(&fb, 2);
    PutUleb(&fb, static_cast<uint64_t>(4096 + rodata_delta + i * 16));
    // SIMD v128.const + i32x4.extract_lane 0
    fb.push_back(0xFD);
    PutUleb(&fb, 12);
    for (int lane = 0; lane < 16; ++lane) {
      fb.push_back(static_cast<uint8_t>((i + lane) & 0xFF));
    }
    fb.push_back(0xFD);
    PutUleb(&fb, 21);
    fb.push_back(0);
    fb.push_back(0x6A);  // i32.add
    // Direct call to shifted function index
    fb.push_back(0x10);
    PutUlebPadded(&fb, 1 + extra_imports + ((i + 1) % n_funcs), 5);
    fb.push_back(0x6A);  // i32.add
    fb.push_back(0x0B);  // end

    PutUlebPadded(&sec_code, fb.size(), (i % 2 == 0) ? 5 : 2);
    sec_code.insert(sec_code.end(), fb.begin(), fb.end());
  }
  AddSection(&w, 10, sec_code, 5);
  return w;
}

// Builds a WasmGC (`dart2wasm`-style) module with rec groups, struct/array GC
// types, passive UTF string data segments, Global const DAG, and shifted types.
std::vector<uint8_t> BuildWasmGcModule(size_t extra_types,
                                       int64_t cid_shift) {
  std::vector<uint8_t> w = {0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00};

  // Section 1: WasmGC recursive group with extra inserted struct types
  std::vector<uint8_t> sec_type;
  PutUleb(&sec_type, 1);  // 1 rec group
  sec_type.push_back(0x4E);
  const size_t total_sub = 3 + extra_types;
  PutUleb(&sec_type, total_sub);
  for (size_t e = 0; e < extra_types; ++e) {
    sec_type.insert(sec_type.end(), {0x4F, 0x00, 0x5F, 0x01, 0x7F, 0x00});
  }
  const size_t str_arr_idx = extra_types + 0;
  const size_t obj_idx = extra_types + 1;
  const size_t fn_idx = extra_types + 2;
  // [str_arr_idx] array (mut i16)
  sec_type.insert(sec_type.end(), {0x4F, 0x00, 0x5E, 0x77, 0x01});
  // [obj_idx] struct { i32 cid, (ref str_arr_idx) label }
  sec_type.insert(sec_type.end(), {0x50, 0x00, 0x5F, 0x02, 0x7F, 0x00, 0x64});
  PutSleb(&sec_type, static_cast<int64_t>(str_arr_idx));
  sec_type.push_back(0x00);
  // [fn_idx] func (ref null obj_idx) -> i32
  sec_type.insert(sec_type.end(), {0x4F, 0x00, 0x60, 0x01, 0x63});
  PutSleb(&sec_type, static_cast<int64_t>(obj_idx));
  sec_type.insert(sec_type.end(), {0x01, 0x7F});
  AddSection(&w, 1, sec_type);

  // Section 3: Function (4 WasmGC functions)
  std::vector<uint8_t> sec_func;
  PutUleb(&sec_func, 4);
  for (int i = 0; i < 4; ++i) PutUleb(&sec_func, fn_idx);
  AddSection(&w, 3, sec_func);

  // Section 12: DataCount (1 passive segment)
  AddSection(&w, 12, {0x01});

  // Section 6: WasmGC const Global DAG (array.new_data + struct.new)
  std::vector<uint8_t> sec_glob;
  PutUleb(&sec_glob, 2);
  // Global 0: const string array from passive segment 0
  sec_glob.push_back(0x64);
  PutSleb(&sec_glob, static_cast<int64_t>(str_arr_idx));
  sec_glob.insert(sec_glob.end(), {0x00, 0x41, 0x00, 0x41, 0x05, 0xFB});
  PutUleb(&sec_glob, 9);
  PutUleb(&sec_glob, str_arr_idx);
  PutUleb(&sec_glob, 0);
  sec_glob.push_back(0x0B);
  // Global 1: const object referencing Global 0
  sec_glob.push_back(0x64);
  PutSleb(&sec_glob, static_cast<int64_t>(obj_idx));
  sec_glob.insert(sec_glob.end(), {0x00, 0x41});
  PutSleb(&sec_glob, 120 + cid_shift);
  sec_glob.insert(sec_glob.end(), {0x23, 0x00, 0xFB});
  PutUleb(&sec_glob, 0);  // struct.new obj_idx
  PutUleb(&sec_glob, obj_idx);
  sec_glob.push_back(0x0B);
  AddSection(&w, 6, sec_glob);

  // Section 10: WasmGC Code (struct.get, ref.test, global.get, call)
  std::vector<uint8_t> sec_code;
  PutUleb(&sec_code, 4);
  for (int i = 0; i < 4; ++i) {
    std::vector<uint8_t> fb;
    PutUleb(&fb, 0);
    // local.get 0 -> ref.is_null -> if (result i32) ... else ... end
    fb.insert(fb.end(), {0x20, 0x00, 0xD1, 0x04, 0x7F});
    fb.push_back(0x23);
    PutUleb(&fb, 1);
    fb.push_back(0xFB);
    PutUleb(&fb, 2);  // struct.get obj_idx 0
    PutUleb(&fb, obj_idx);
    PutUleb(&fb, 0);
    fb.push_back(0x05);  // else
    fb.insert(fb.end(), {0x20, 0x00, 0xFB});
    PutUleb(&fb, 20);  // ref.test <heaptype s33>
    PutSleb(&fb, static_cast<int64_t>(obj_idx));
    fb.push_back(0x42);  // dart2wasm dispatch-table row offset (1B -> 2B SLEB)
    PutSleb(&fb, 16 + cid_shift * 20 + i);
    fb.push_back(0x42);  // Extreme 64-bit bitmask (`INT64_MAX`, inline flg=0)
    PutSleb(&fb, 0x7FFFFFFFFFFFFFFFLL);
    fb.push_back(0x84);  // i64.or -> i32.wrap_i64 (0xA7)
    fb.push_back(0xA7);
    fb.push_back(0x6A);  // i32.add with ref.test result
    // Extreme signed 64-bit delta swing (INT64_MAX -> INT64_MIN -> INT64_MAX)
    // exercising unsigned two's-complement wrap-around on literal deltas.
    fb.push_back(0x41);
    PutSleb(&fb, 0x7FFFFFFFFFFFFFFFLL);
    fb.push_back(0x1A);  // drop
    fb.push_back(0x41);
    PutSleb(&fb, static_cast<int64_t>(0x8000000000000000ULL));
    fb.push_back(0x1A);  // drop
    fb.push_back(0x41);
    PutSleb(&fb, 500 + cid_shift + i);
    fb.push_back(0x6A);
    fb.push_back(0x0B);
    fb.push_back(0x0B);
    PutUleb(&sec_code, fb.size());
    sec_code.insert(sec_code.end(), fb.begin(), fb.end());
  }
  AddSection(&w, 10, sec_code);

  // Section 11: Passive UTF-16LE string data segment
  std::vector<uint8_t> sec_data = {
      0x01, 0x01, 0x0A, 'H', 0, 'e', 0, 'l', 0, 'l', 0, 'o', 0};
  AddSection(&w, 11, sec_data);
  return w;
}

void VerifyBitExactRoundTrip(const std::vector<uint8_t>& wasm) {
  // 1. Direct C++ SplitBinary / MergeBinary API
  std::vector<uint8_t> skel, refs, merged;
  assert(zucchini::SplitBinary(
             zucchini::ConstBufferView(wasm.data(), wasm.size()), &skel,
             &refs) == zucchini::status::kStatusSuccess);
  assert(!skel.empty());
  assert(zucchini::IsWasmRefs(
      zucchini::ConstBufferView(refs.data(), refs.size())));
  assert(zucchini::MergeBinary(
             zucchini::ConstBufferView(skel.data(), skel.size()),
             zucchini::ConstBufferView(refs.data(), refs.size()),
             &merged) == zucchini::status::kStatusSuccess);
  assert(merged == wasm);

  // 2. C FFI API (`zucchini_split` / `zucchini_merge` / `zucchini_free`)
  uint8_t* c_skel = nullptr;
  size_t c_skel_sz = 0;
  uint8_t* c_refs = nullptr;
  size_t c_refs_sz = 0;
  assert(zucchini_split(wasm.data(), wasm.size(), &c_skel, &c_skel_sz, &c_refs,
                        &c_refs_sz) == 0);
  uint8_t* c_out = nullptr;
  size_t c_out_sz = 0;
  assert(zucchini_merge(c_skel, c_skel_sz, c_refs, c_refs_sz, &c_out,
                        &c_out_sz) == 0);
  assert(c_out_sz == wasm.size());
  assert(std::memcmp(c_out, wasm.data(), wasm.size()) == 0);

  // 3. Exhaustive byte-by-byte truncation safety across EVERY non-empty prefix
  for (size_t cut = 1; cut < c_refs_sz; ++cut) {
    uint8_t* bad_out = nullptr;
    size_t bad_sz = 0;
    assert(zucchini_merge(c_skel, c_skel_sz, c_refs, cut, &bad_out, &bad_sz) !=
           0);
  }
  for (size_t cut = 0; cut < c_skel_sz; ++cut) {
    uint8_t* bad_out = nullptr;
    size_t bad_sz = 0;
    assert(zucchini_merge(c_skel, cut, c_refs, c_refs_sz, &bad_out, &bad_sz) !=
           0);
  }

  zucchini_free(c_skel);
  zucchini_free(c_refs);
  zucchini_free(c_out);
}

}  // namespace

int main() {
  const auto linear_v1 = BuildLinearWasmModule(2, 0);
  const auto linear_v2 = BuildLinearWasmModule(19, 4096);
  VerifyBitExactRoundTrip(linear_v1);
  VerifyBitExactRoundTrip(linear_v2);

  // Verify Code section skeleton invariance across shifted imports + rodata!
  std::vector<uint8_t> sk1, rf1, sk2, rf2;
  assert(zucchini::SplitWasmBinary(
             zucchini::ConstBufferView(linear_v1.data(), linear_v1.size()),
             &sk1, &rf1) == zucchini::status::kStatusSuccess);
  assert(zucchini::SplitWasmBinary(
             zucchini::ConstBufferView(linear_v2.data(), linear_v2.size()),
             &sk2, &rf2) == zucchini::status::kStatusSuccess);
  // The normalized Code section tail in sk1 and sk2 must match byte-for-byte!
  assert(sk1.size() > 64 && sk2.size() > 64);
  assert(std::memcmp(sk1.data() + sk1.size() - 64,
                     sk2.data() + sk2.size() - 64, 64) == 0);

  const auto gc_v1 = BuildWasmGcModule(0, 0);
  const auto gc_v2 = BuildWasmGcModule(25, 37);
  VerifyBitExactRoundTrip(gc_v1);
  VerifyBitExactRoundTrip(gc_v2);

  std::vector<uint8_t> gsk1, grf1, gsk2, grf2;
  assert(zucchini::SplitWasmBinary(
             zucchini::ConstBufferView(gc_v1.data(), gc_v1.size()), &gsk1,
             &grf1) == zucchini::status::kStatusSuccess);
  assert(zucchini::SplitWasmBinary(
             zucchini::ConstBufferView(gc_v2.data(), gc_v2.size()), &gsk2,
             &grf2) == zucchini::status::kStatusSuccess);
  // Normalized WasmGC Code + Data tail matches identically despite +25 types &
  // shifted ClassIDs!
  assert(std::memcmp(gsk1.data() + gsk1.size() - 48,
                     gsk2.data() + gsk2.size() - 48, 48) == 0);

  // Malformed Wasm with magic header followed by garbage must fail cleanly
  // without crashing or mutating caller memory.
  std::vector<uint8_t> garbage = {0x00, 0x61, 0x73, 0x6D, 0x01,
                                  0x00, 0x00, 0x00, 0xFF, 0x7F,
                                  0xAA, 0x55, 0x99, 0x11};
  std::vector<uint8_t> g_copy = garbage;
  assert(zucchini::SplitBinaryInPlace(
             zucchini::MutableBufferView(garbage.data(), garbage.size()),
             &rf1) == zucchini::status::kStatusInvalidOldImage);
  assert(garbage == g_copy);
  assert(zucchini::SplitBinary(
             zucchini::ConstBufferView(garbage.data(), garbage.size()), &sk1,
             &rf1) == zucchini::status::kStatusInvalidOldImage);

  // Spec-invalid 10-byte overlong LEB128s (10-byte i64.const ending in 0x7E
  // and 10-byte memarg offset ending in 0x7F) must never produce a split that
  // merges to different bytes: either the section is preserved verbatim and
  // merges bit-exactly, or SplitWasmBinary rejects the module cleanly.
  {
    std::vector<uint8_t> overlong_sleb = linear_v1;
    std::vector<uint8_t> bad_func = {
        0x00,  // 0 locals
        0x42,  // i64.const followed by 10-byte SLEB ending in 0x7E
        0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7E,
        0xA7,  // i32.wrap_i64
        0x0B   // end
    };
    std::vector<uint8_t> bad_code;
    PutUleb(&bad_code, 1);
    PutUleb(&bad_code, bad_func.size());
    bad_code.insert(bad_code.end(), bad_func.begin(), bad_func.end());
    AddSection(&overlong_sleb, 10, bad_code);
    std::vector<uint8_t> o_skel, o_refs, o_merged;
    auto st = zucchini::SplitWasmBinary(
        zucchini::ConstBufferView(overlong_sleb.data(), overlong_sleb.size()),
        &o_skel, &o_refs);
    if (st == zucchini::status::kStatusSuccess) {
      assert(zucchini::MergeWasmBinary(
                 zucchini::ConstBufferView(o_skel.data(), o_skel.size()),
                 zucchini::ConstBufferView(o_refs.data(), o_refs.size()),
                 &o_merged) == zucchini::status::kStatusSuccess);
      assert(o_merged == overlong_sleb);
    }

    std::vector<uint8_t> overlong_uleb = linear_v1;
    std::vector<uint8_t> bad_mem_func = {
        0x00,        // 0 locals
        0x41, 0x00,  // i32.const 0
        0x28, 0x02,  // i32.load align=2, 10-byte memarg offset ending in 0x7F
        0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7F,
        0x0B         // end
    };
    std::vector<uint8_t> bad_mem_code;
    PutUleb(&bad_mem_code, 1);
    PutUleb(&bad_mem_code, bad_mem_func.size());
    bad_mem_code.insert(bad_mem_code.end(), bad_mem_func.begin(),
                        bad_mem_func.end());
    AddSection(&overlong_uleb, 10, bad_mem_code);
    o_skel.clear();
    o_refs.clear();
    o_merged.clear();
    st = zucchini::SplitWasmBinary(
        zucchini::ConstBufferView(overlong_uleb.data(), overlong_uleb.size()),
        &o_skel, &o_refs);
    if (st == zucchini::status::kStatusSuccess) {
      assert(zucchini::MergeWasmBinary(
                 zucchini::ConstBufferView(o_skel.data(), o_skel.size()),
                 zucchini::ConstBufferView(o_refs.data(), o_refs.size()),
                 &o_merged) == zucchini::status::kStatusSuccess);
      assert(o_merged == overlong_uleb);
    }
  }

  // Test A: Section 9 active multi-table element segments (fl == 2 and fl == 6)
  // must be rewritten (normalized) rather than falling back to raw bytes.
  {
    auto build_elem_2_6 = [](size_t extra_imports) {
      std::vector<uint8_t> w = {0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00};
      std::vector<uint8_t> sec_type;
      PutUleb(&sec_type, 1);
      sec_type.insert(sec_type.end(), {0x60, 0x00, 0x01, 0x7F});
      AddSection(&w, 1, sec_type);

      std::vector<uint8_t> sec_imp;
      PutUleb(&sec_imp, 1 + extra_imports);
      for (size_t i = 0; i < 1 + extra_imports; ++i) {
        char fn[32];
        int flen = std::snprintf(fn, sizeof(fn), "fn_%zu", i);
        PutUleb(&sec_imp, 1);
        sec_imp.push_back('m');
        PutUleb(&sec_imp, static_cast<uint64_t>(flen));
        sec_imp.insert(sec_imp.end(), fn, fn + flen);
        sec_imp.push_back(0x00);
        PutUleb(&sec_imp, 0);
      }
      AddSection(&w, 2, sec_imp);

      std::vector<uint8_t> sec_func;
      PutUleb(&sec_func, 2);
      PutUleb(&sec_func, 0);
      PutUleb(&sec_func, 0);
      AddSection(&w, 3, sec_func);

      // Section 9 with 2 segments: fl == 2 and fl == 6
      std::vector<uint8_t> sec_elem;
      PutUleb(&sec_elem, 2);
      // Segment 0: fl == 2 (tableidx=1, offset expr, elemkind=0x00, 1 funcidx)
      PutUleb(&sec_elem, 2);
      PutUleb(&sec_elem, 1);
      sec_elem.insert(sec_elem.end(), {0x41, 0x00, 0x0B});
      sec_elem.push_back(0x00);
      PutUleb(&sec_elem, 1);
      PutUleb(&sec_elem, 1 + extra_imports);
      // Segment 1: fl == 6 (tableidx=1, offset expr, reftype=0x70, 1 ref.func)
      PutUleb(&sec_elem, 6);
      PutUleb(&sec_elem, 1);
      sec_elem.insert(sec_elem.end(), {0x41, 0x01, 0x0B});
      sec_elem.push_back(0x70);
      PutUleb(&sec_elem, 1);
      sec_elem.push_back(0xD2);  // ref.func
      PutUleb(&sec_elem, 1 + extra_imports + 1);
      sec_elem.push_back(0x0B);
      AddSection(&w, 9, sec_elem);

      std::vector<uint8_t> sec_code;
      PutUleb(&sec_code, 2);
      for (int i = 0; i < 2; ++i) {
        std::vector<uint8_t> fb = {0x00, 0x41, static_cast<uint8_t>(i), 0x0B};
        PutUleb(&sec_code, fb.size());
        sec_code.insert(sec_code.end(), fb.begin(), fb.end());
      }
      AddSection(&w, 10, sec_code);
      return w;
    };

    const auto e1 = build_elem_2_6(1);
    const auto e2 = build_elem_2_6(12);
    VerifyBitExactRoundTrip(e1);
    VerifyBitExactRoundTrip(e2);
    std::vector<uint8_t> esk1, erf1, esk2, erf2;
    assert(zucchini::SplitWasmBinary(
               zucchini::ConstBufferView(e1.data(), e1.size()), &esk1, &erf1) ==
           zucchini::status::kStatusSuccess);
    assert(zucchini::SplitWasmBinary(
               zucchini::ConstBufferView(e2.data(), e2.size()), &esk2, &erf2) ==
           zucchini::status::kStatusSuccess);
    // Section 9 is the 4th section (index 3 in sec_meta, at byte offset 6 + 3
    // of erf1: 5B kCawzMagic + 1B n_sec=5). Its sec_meta entry must be non-zero
    // and the normalized Section 9 + Section 10 tail must match byte-for-byte!
    assert(erf1.size() > 10 && erf1[6 + 3] != 0);
    assert(erf2.size() > 10 && erf2[6 + 3] != 0);
    assert(esk1.size() > 36 && esk2.size() > 36);
    assert(std::memcmp(esk1.data() + esk1.size() - 36,
                       esk2.data() + esk2.size() - 36, 36) == 0);
  }

  // Test B: Legacy EH `try` (0x06) + `delegate` (0x18), `try_table` (0x1F),
  // `br_table` (0x0E), and Atomics (0xFE) depth balancing & round-trip.
  {
    std::vector<uint8_t> w = {0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00};
    std::vector<uint8_t> sec_type = {0x01, 0x60, 0x00, 0x01, 0x7F};
    AddSection(&w, 1, sec_type);
    AddSection(&w, 3, {0x01, 0x00});
    std::vector<uint8_t> fb = {
        0x00,                    // 0 locals
        0x02, 0x40,              // block (void) -> depth=1
        0x06, 0x40,              // try (void) -> depth=2
        0x0E, 0x01, 0x00, 0x00,  // br_table [0] 0
        0x18, 0x00,              // delegate 0 (closes try -> depth=1)
        0x1F, 0x40, 0x01, 0x00, 0x00, 0x00,  // try_table -> depth=2
        0x0B,                                // end try_table -> depth=1
        0x0B,                                // end block -> depth=0
        0x41, 0x00,                          // i32.const 0
        0xFE, 0x10, 0x02, 0x00,              // i32.atomic.load align=2 offset=0
        0x0B                                 // end func (at depth=0)
    };
    std::vector<uint8_t> sec_code;
    PutUleb(&sec_code, 1);
    PutUleb(&sec_code, fb.size());
    sec_code.insert(sec_code.end(), fb.begin(), fb.end());
    AddSection(&w, 10, sec_code);
    VerifyBitExactRoundTrip(w);
  }

  // Test C: Pass 1D Global initializer with 0xFB 0x09 bytes inside an
  // i32.const SLEB128 immediate must NOT false-trigger passive data inclusion.
  {
    auto build_glob_imm = [](uint8_t data_byte) {
      std::vector<uint8_t> w = {0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00};
      AddSection(&w, 1, {0x01, 0x60, 0x00, 0x01, 0x7F});
      AddSection(&w, 3, {0x01, 0x00});
      AddSection(&w, 12, {0x01});
      // Section 6: Global 0 has i32.const whose SLEB bytes contain 0xFB, 0x09,
      // 0x00 (e.g. byte0=0xFB, byte1=0x89, byte2=0x00 -> wait: 0xFB has MSB=1,
      // next byte 0x09 has MSB=0, which is a valid 2-byte SLEB128 = 1275!).
      std::vector<uint8_t> sec_glob = {
          0x02,
          0x7F, 0x00, 0x41, 0xFB, 0x09, 0x0B,
          0x7F, 0x00, 0x23, 0x00, 0x0B  // Global 1: global.get 0
      };
      AddSection(&w, 6, sec_glob);
      std::vector<uint8_t> sec_code = {0x01, 0x04, 0x00, 0x23, 0x01, 0x0B};
      AddSection(&w, 10, sec_code);
      std::vector<uint8_t> sec_data = {0x01, 0x01, 0x01, data_byte};
      AddSection(&w, 11, sec_data);
      return w;
    };
    const auto g_a = build_glob_imm('A');
    const auto g_b = build_glob_imm('Z');
    std::vector<uint8_t> sk_a, rf_a, sk_b, rf_b;
    assert(zucchini::SplitWasmBinary(
               zucchini::ConstBufferView(g_a.data(), g_a.size()), &sk_a,
               &rf_a) == zucchini::status::kStatusSuccess);
    assert(zucchini::SplitWasmBinary(
               zucchini::ConstBufferView(g_b.data(), g_b.size()), &sk_b,
               &rf_b) == zucchini::status::kStatusSuccess);
    // Global 0's tag in rf_a and rf_b must be identical because Global 0 is an
    // i32.const (1275), NOT an array.new_data referencing passive segment 0!
    assert(rf_a == rf_b);
  }

  // Test D: Unknown 0xFD SIMD sub-opcode (> 0x114) must be rejected.
  {
    std::vector<uint8_t> w = {0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00};
    AddSection(&w, 1, {0x01, 0x60, 0x00, 0x00});
    AddSection(&w, 3, {0x01, 0x00});
    std::vector<uint8_t> fb = {0x00, 0xFD};
    PutUleb(&fb, 0x200);  // Invalid SIMD sub-opcode > 0x114
    fb.push_back(0x0B);
    std::vector<uint8_t> sec_code;
    PutUleb(&sec_code, 1);
    PutUleb(&sec_code, fb.size());
    sec_code.insert(sec_code.end(), fb.begin(), fb.end());
    AddSection(&w, 10, sec_code);
    std::vector<uint8_t> bad_sk, bad_rf;
    assert(zucchini::SplitWasmBinary(
               zucchini::ConstBufferView(w.data(), w.size()), &bad_sk,
               &bad_rf) == zucchini::status::kStatusInvalidOldImage);
  }

  // Test E: Pre-pass resilience when Section 1 has an unknown future type tag
  // after valid types: Section 10 still normalizes and round-trips cleanly.
  {
    std::vector<uint8_t> w = {0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00};
    // Section 1 declares 2 types, second has unknown future tag 0x5D.
    AddSection(&w, 1, {0x02, 0x60, 0x00, 0x01, 0x7F, 0x5D, 0x00});
    AddSection(&w, 3, {0x01, 0x00});
    AddSection(&w, 10, {0x01, 0x05, 0x00, 0x41, 0x80, 0x02, 0x0B});
    VerifyBitExactRoundTrip(w);
  }

  // Test F: MergeWasmBinary rejects narrower orig_nbs than MinUlebLen(fbody)
  // and survives single-byte bit-flip fuzzing on skeleton and serialized_refs.
  {
    std::vector<uint8_t> w = {0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00};
    AddSection(&w, 1, {0x01, 0x60, 0x00, 0x00});
    AddSection(&w, 3, {0x01, 0x00});
    // Function body >= 128 bytes (requires 2-byte ULEB size).
    std::vector<uint8_t> fb(140, 0x01);  // 139 NOPs
    fb[0] = 0x00;                        // 0 locals
    fb.back() = 0x0B;                    // end
    std::vector<uint8_t> sec_code;
    PutUleb(&sec_code, 1);
    PutUleb(&sec_code, fb.size());
    sec_code.insert(sec_code.end(), fb.begin(), fb.end());
    AddSection(&w, 10, sec_code);

    std::vector<uint8_t> sk, rf, out;
    assert(zucchini::SplitWasmBinary(
               zucchini::ConstBufferView(w.data(), w.size()), &sk, &rf) ==
           zucchini::status::kStatusSuccess);
    // Find code_orig_nbs (value 2) in rf and corrupt it to 1 (too narrow for
    // 140-byte function body).
    bool found_and_rejected = false;
    for (size_t i = 4; i < rf.size(); ++i) {
      if (rf[i] == 2) {
        std::vector<uint8_t> bad_rf = rf;
        bad_rf[i] = 1;
        if (zucchini::MergeWasmBinary(
                zucchini::ConstBufferView(sk.data(), sk.size()),
                zucchini::ConstBufferView(bad_rf.data(), bad_rf.size()),
                &out) == zucchini::status::kStatusPatchReadError) {
          found_and_rejected = true;
          break;
        }
      }
    }
    assert(found_and_rejected);

    // Deterministic bit-flip fuzzing across skeleton and serialized_refs
    for (size_t i = 0; i < grf1.size(); i += 3) {
      std::vector<uint8_t> mutated_rf = grf1;
      mutated_rf[i] ^= 0x5A;
      std::vector<uint8_t> fuzz_out;
      (void)zucchini::MergeWasmBinary(
          zucchini::ConstBufferView(gsk1.data(), gsk1.size()),
          zucchini::ConstBufferView(mutated_rf.data(), mutated_rf.size()),
          &fuzz_out);
    }
    for (size_t i = 0; i < gsk1.size(); i += 5) {
      std::vector<uint8_t> mutated_sk = gsk1;
      mutated_sk[i] ^= 0xA5;
      std::vector<uint8_t> fuzz_out;
      (void)zucchini::MergeWasmBinary(
          zucchini::ConstBufferView(mutated_sk.data(), mutated_sk.size()),
          zucchini::ConstBufferView(grf1.data(), grf1.size()), &fuzz_out);
    }
  }

  std::printf("ALL WASM + WASMGC ZUCCHINI C++ UNIT TESTS PASSED!\n");
  return 0;
}
