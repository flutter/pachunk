#undef NDEBUG
#include <cassert>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "base/numerics/checked_math.h"
#include "base/numerics/safe_conversions.h"
#include "zucchini_api.h"

int main() {
  printf("Running Zucchini C-API edge case tests...\n");

  // 1. Null pointers
  {
    int res = zucchini_gen(nullptr, 0, nullptr, 0, nullptr, nullptr);
    assert(res != 0);

    size_t size = 0;
    res = zucchini_gen(nullptr, 0, nullptr, 0, nullptr, &size);
    assert(res != 0);

    uint8_t* out = nullptr;
    res = zucchini_gen(nullptr, 0, nullptr, 0, &out, nullptr);
    assert(res != 0);

    res = zucchini_apply(nullptr, 0, nullptr, 0, nullptr, nullptr);
    assert(res != 0);
  }

  // 2. Both empty (0 bytes)
  {
    uint8_t* patch = nullptr;
    size_t patch_size = 0;
    int res = zucchini_gen(nullptr, 0, nullptr, 0, &patch, &patch_size);
    assert(res == 0);
    assert(patch != nullptr);
    assert(patch_size > 0);

    uint8_t* new_out = nullptr;
    size_t new_size = 123;
    int apply_res = zucchini_apply(nullptr, 0, patch, patch_size, &new_out, &new_size);
    printf("apply_res for 0-byte = %d\n", apply_res);
    assert(apply_res == 0);
    assert(new_size == 0);
    if (new_out) free(new_out);
    free(patch);
  }

  // 3. Old empty, New non-empty
  {
    const uint8_t new_data[] = "Hello World! Testing new content.";
    size_t new_len = sizeof(new_data);

    uint8_t* patch = nullptr;
    size_t patch_size = 0;
    int res = zucchini_gen(nullptr, 0, new_data, new_len, &patch, &patch_size);
    assert(res == 0);
    assert(patch != nullptr);
    assert(patch_size > 0);

    uint8_t* new_out = nullptr;
    size_t new_size = 0;
    int apply_res = zucchini_apply(nullptr, 0, patch, patch_size, &new_out, &new_size);
    assert(apply_res == 0);
    assert(new_size == new_len);
    assert(new_out != nullptr);
    assert(std::memcmp(new_out, new_data, new_len) == 0);
    free(new_out);
    free(patch);
  }

  // 4. Old non-empty, New empty
  {
    const uint8_t old_data[] = "Old content that gets deleted in new.";
    size_t old_len = sizeof(old_data);

    uint8_t* patch = nullptr;
    size_t patch_size = 0;
    int res = zucchini_gen(old_data, old_len, nullptr, 0, &patch, &patch_size);
    assert(res == 0);
    assert(patch != nullptr);
    assert(patch_size > 0);

    uint8_t* new_out = nullptr;
    size_t new_size = 999;
    int apply_res = zucchini_apply(old_data, old_len, patch, patch_size, &new_out, &new_size);
    assert(apply_res == 0);
    assert(new_size == 0);
    if (new_out) free(new_out);
    free(patch);
  }

  // 5. Identical data
  {
    const uint8_t data[] = "Identical data between old and new.";
    size_t len = sizeof(data);

    uint8_t* patch = nullptr;
    size_t patch_size = 0;
    int res = zucchini_gen(data, len, data, len, &patch, &patch_size);
    assert(res == 0);
    assert(patch != nullptr);
    assert(patch_size > 0);

    uint8_t* new_out = nullptr;
    size_t new_size = 0;
    int apply_res = zucchini_apply(data, len, patch, patch_size, &new_out, &new_size);
    assert(apply_res == 0);
    assert(new_size == len);
    assert(new_out != nullptr);
    assert(std::memcmp(new_out, data, len) == 0);
    free(new_out);
    free(patch);
  }

  // 6. Corrupt / invalid patch data
  {
    const uint8_t old_data[] = "Some old data";
    const uint8_t garbage_patch[] = {0x00, 0x11, 0x22, 0x33, 0x44, 0x55};

    uint8_t* new_out = nullptr;
    size_t new_size = 0;
    int apply_res = zucchini_apply(old_data, sizeof(old_data), garbage_patch,
                                   sizeof(garbage_patch), &new_out, &new_size);
    assert(apply_res != 0);
    assert(new_out == nullptr);
    assert(new_size == 0);
  }

  // 7. Wrong old data provided to apply
  {
    const uint8_t old_data_1[] = "Original old data";
    const uint8_t old_data_2[] = "Tampered old data";
    const uint8_t new_data[] = "Target new data";

    uint8_t* patch = nullptr;
    size_t patch_size = 0;
    int res = zucchini_gen(old_data_1, sizeof(old_data_1), new_data, sizeof(new_data), &patch, &patch_size);
    assert(res == 0);

    uint8_t* new_out = nullptr;
    size_t new_size = 0;
    int apply_res = zucchini_apply(old_data_2, sizeof(old_data_2), patch, patch_size, &new_out, &new_size);
    assert(apply_res != 0);
    assert(new_out == nullptr);
    free(patch);
  }

  // 8. In-place split and merge round-trip
  {
    if (zucchini_split_in_place(nullptr, 0, nullptr, nullptr) == 0) std::abort();
    if (zucchini_merge_in_place(nullptr, 0, nullptr, 0) == 0) std::abort();

    std::vector<uint8_t> elf(1024, 0);
    elf[0] = 0x7F;
    elf[1] = 'E';
    elf[2] = 'L';
    elf[3] = 'F';
    elf[4] = 2;  // ELFCLASS64
    elf[5] = 1;  // ELFDATA2LSB
    elf[6] = 1;  // EV_CURRENT
    uint16_t e_type = 2;
    uint16_t e_machine = 62;  // EM_X86_64
    uint32_t e_version = 1;
    uint64_t e_phoff = 64;
    uint64_t e_shoff = 128;
    uint16_t e_ehsize = 64;
    uint16_t e_phentsize = 56;
    uint16_t e_phnum = 1;
    uint16_t e_shentsize = 64;
    uint16_t e_shnum = 3;
    uint16_t e_shstrndx = 2;
    std::memcpy(&elf[16], &e_type, 2);
    std::memcpy(&elf[18], &e_machine, 2);
    std::memcpy(&elf[20], &e_version, 4);
    std::memcpy(&elf[32], &e_phoff, 8);
    std::memcpy(&elf[40], &e_shoff, 8);
    std::memcpy(&elf[52], &e_ehsize, 2);
    std::memcpy(&elf[54], &e_phentsize, 2);
    std::memcpy(&elf[56], &e_phnum, 2);
    std::memcpy(&elf[58], &e_shentsize, 2);
    std::memcpy(&elf[60], &e_shnum, 2);
    std::memcpy(&elf[62], &e_shstrndx, 2);

    // Section 1: .symtab (SHT_SYMTAB = 2) at offset 512, size 48
    uint32_t sh1_name = 1;
    uint32_t sh1_type = 2;
    uint64_t sh1_offset = 512;
    uint64_t sh1_size = 48;
    std::memcpy(&elf[128 + 64 + 0], &sh1_name, 4);
    std::memcpy(&elf[128 + 64 + 4], &sh1_type, 4);
    std::memcpy(&elf[128 + 64 + 24], &sh1_offset, 8);
    std::memcpy(&elf[128 + 64 + 32], &sh1_size, 8);

    // Section 2: .shstrtab (SHT_STRTAB = 3) at offset 600, size 16
    uint32_t sh2_name = 9;
    uint32_t sh2_type = 3;
    uint64_t sh2_offset = 600;
    uint64_t sh2_size = 32;
    std::memcpy(&elf[128 + 128 + 0], &sh2_name, 4);
    std::memcpy(&elf[128 + 128 + 4], &sh2_type, 4);
    std::memcpy(&elf[128 + 128 + 24], &sh2_offset, 8);
    std::memcpy(&elf[128 + 128 + 32], &sh2_size, 8);
    std::memcpy(&elf[600], "\0.symtab\0.shstrtab\0", 19);

    // Symbol entry 1 at 512 + 24: st_shndx = 1, st_value = 0x401234
    uint16_t st_shndx = 1;
    uint64_t st_value = 0x401234ULL;
    std::memcpy(&elf[512 + 24 + 6], &st_shndx, 2);
    std::memcpy(&elf[512 + 24 + 8], &st_value, 8);

    std::vector<uint8_t> buf = elf;
    uint8_t* refs_out = nullptr;
    size_t refs_size = 0;
    int split_res =
        zucchini_split_in_place(buf.data(), buf.size(), &refs_out, &refs_size);
    if (split_res != 0 || refs_out == nullptr || refs_size == 0) std::abort();
    // Ensure in-place skeleton zeroed the symbol value
    uint64_t skel_val = 0;
    std::memcpy(&skel_val, &buf[512 + 24 + 8], 8);
    if (skel_val != 0) std::abort();

    int merge_res =
        zucchini_merge_in_place(buf.data(), buf.size(), refs_out, refs_size);
    if (merge_res != 0 || buf != elf) std::abort();
    free(refs_out);
  }

  // 9. CheckedNumeric, Checked*Fallback, and safe_conversions edge cases
  {
    int64_t i64_res = 0;
    uint64_t u64_res = 0;
    uint32_t u32_res = 0;
    int8_t i8_res = 0;

    // CheckedAddFallback
    assert(base::internal::CheckedAddFallback(INT64_MIN, int64_t{-1}, &i64_res));
    assert(!base::internal::CheckedAddFallback(INT64_MIN, int64_t{0}, &i64_res) &&
           i64_res == INT64_MIN);
    assert(!base::internal::CheckedAddFallback(INT64_MIN, int64_t{1}, &i64_res) &&
           i64_res == INT64_MIN + 1);
    assert(base::internal::CheckedAddFallback(UINT64_MAX, uint64_t{1}, &u64_res));
    assert(!base::internal::CheckedAddFallback(UINT64_MAX, uint64_t{0}, &u64_res) &&
           u64_res == UINT64_MAX);
    assert(!base::internal::CheckedAddFallback(UINT64_MAX, int64_t{-1}, &u64_res) &&
           u64_res == UINT64_MAX - 1);
    assert(base::internal::CheckedAddFallback(int64_t{-1}, uint64_t{0}, &u32_res));
    assert(base::internal::CheckedAddFallback(int64_t{127}, int64_t{1}, &i8_res));
    assert(base::internal::CheckedAddFallback(int64_t{-128}, int64_t{-1}, &i8_res));
    assert(base::internal::CheckedAddFallback(uint64_t{0xFFFFFFFFULL}, uint64_t{1},
                                              &u32_res));

    // CheckedSubFallback
    assert(base::internal::CheckedSubFallback(INT64_MIN, int64_t{1}, &i64_res));
    assert(!base::internal::CheckedSubFallback(INT64_MIN, int64_t{0}, &i64_res) &&
           i64_res == INT64_MIN);
    assert(!base::internal::CheckedSubFallback(INT64_MIN, int64_t{-1}, &i64_res) &&
           i64_res == INT64_MIN + 1);
    assert(base::internal::CheckedSubFallback(int64_t{0}, INT64_MIN, &i64_res));
    assert(!base::internal::CheckedSubFallback(int64_t{0}, INT64_MIN, &u64_res) &&
           u64_res == (1ULL << 63));
    assert(base::internal::CheckedSubFallback(uint64_t{0}, uint64_t{1}, &u64_res));
    assert(!base::internal::CheckedSubFallback(uint64_t{0}, int64_t{-1}, &u32_res) &&
           u32_res == 1);
    assert(base::internal::CheckedSubFallback(int64_t{-128}, int64_t{1}, &i8_res));
    assert(base::internal::CheckedSubFallback(uint64_t{1ULL << 32}, uint64_t{0},
                                              &u32_res));

    // CheckedMulFallback
    assert(base::internal::CheckedMulFallback(INT64_MIN, int64_t{-1}, &i64_res));
    assert(!base::internal::CheckedMulFallback(INT64_MIN, int64_t{1}, &i64_res) &&
           i64_res == INT64_MIN);
    assert(!base::internal::CheckedMulFallback(INT64_MIN, int64_t{0}, &i64_res) &&
           i64_res == 0);
    assert(base::internal::CheckedMulFallback(UINT64_MAX, uint64_t{2}, &u64_res));
    assert(base::internal::CheckedMulFallback(UINT64_MAX, int64_t{-1}, &i64_res));
    assert(base::internal::CheckedMulFallback(int64_t{16}, int64_t{8}, &i8_res));
    assert(!base::internal::CheckedMulFallback(int64_t{-16}, int64_t{8}, &i8_res) &&
           i8_res == -128);
    assert(base::internal::CheckedMulFallback(uint64_t{0x10000ULL},
                                              uint64_t{0x10000ULL}, &u32_res));

    // Narrowing constructors & operator- validity propagation
    assert(!base::CheckedNumeric<uint32_t>(uint64_t{1ULL << 32}).IsValid());
    assert(!base::CheckedNumeric<int8_t>(ptrdiff_t{151}).IsValid());
    assert(!(10u - base::CheckedNumeric<uint32_t>(0, false)).IsValid());

    // Wide LHS in operator-(T, CheckedNumeric<U>) succeeds when difference fits
    auto wide_sub =
        uint64_t{5000000000ULL} - base::CheckedNumeric<uint32_t>(2000000000u);
    assert(wide_sub.IsValid() && wide_sub.ValueOrDie() == 3000000000u);
    auto signed_wide_sub =
        uint32_t{3000000000u} - base::CheckedNumeric<int32_t>(2000000000);
    assert(signed_wide_sub.IsValid() &&
           signed_wide_sub.ValueOrDie() == 1000000000);

    // CheckedNumeric + / - / * CheckedNumeric and compound assignment
    base::CheckedNumeric<uint32_t> cn_a(100u);
    base::CheckedNumeric<uint32_t> cn_b(25u);
    assert((cn_a + cn_b).IsValid() && (cn_a + cn_b).ValueOrDie() == 125u);
    assert((cn_a - cn_b).IsValid() && (cn_a - cn_b).ValueOrDie() == 75u);
    assert((cn_a * cn_b).IsValid() && (cn_a * cn_b).ValueOrDie() == 2500u);
    cn_a += cn_b;
    cn_a -= base::CheckedNumeric<uint32_t>(5u);
    cn_a *= base::CheckedNumeric<uint32_t>(2u);
    assert(cn_a.IsValid() && cn_a.ValueOrDie() == 240u);
    cn_a += base::CheckedNumeric<uint32_t>(0u, false);
    assert(!cn_a.IsValid());

    base::CheckedNumeric<uint64_t> wide_val(uint64_t{1ULL << 32});
    base::CheckedNumeric<uint32_t> narrowed_from_checked(wide_val);
    assert(!narrowed_from_checked.IsValid());

    base::CheckedNumeric<uint32_t> valid_u32(200u);
    assert(!valid_u32.AssignIfValid<int8_t>(&i8_res));
    assert(base::CheckedNumeric<uint32_t>(100u).AssignIfValid<int8_t>(&i8_res) &&
           i8_res == 100);

    // char / bool support in CheckedNumeric & safe_conversions
    assert(base::CheckedNumeric<uint32_t>(true).ValueOrDie() == 1u);
    assert(base::CheckedNumeric<char>('A').ValueOrDie() == 'A');
    assert(base::IsValueInRangeForNumericType<char>(65));
    assert(!base::IsValueInRangeForNumericType<bool>(2));
    assert(base::IsValueInRangeForNumericType<bool>(1));
    assert(base::saturated_cast<char>(10000) == std::numeric_limits<char>::max());
    assert(!base::saturated_cast<bool>(-3));
    assert(!base::saturated_cast<bool>(0));
    assert(base::saturated_cast<bool>(3));

    // safe_conversions
    assert(!base::IsValueInRangeForNumericType<uint32_t>(int64_t{-1}));
    assert(!base::IsValueInRangeForNumericType<uint32_t>(uint64_t{1ULL << 32}));
    assert(base::IsValueInRangeForNumericType<uint32_t>(uint64_t{0xFFFFFFFFULL}));
    assert(base::saturated_cast<uint8_t>(-10) == 0);
    assert(base::saturated_cast<uint8_t>(300) == 255);
    assert(base::saturated_cast<int8_t>(200) == 127);
    assert(base::saturated_cast<int8_t>(-200) == -128);

    // Oversized (>= kOffsetBound) inputs return error code instead of aborting
    {
      uint8_t dummy = 0;
      uint8_t* out_p = reinterpret_cast<uint8_t*>(0x1);
      size_t out_s = 99;
      const size_t kAtOffsetBound = 0x7FFFFFFFu;
      assert(zucchini_gen(&dummy, kAtOffsetBound, &dummy, 1, &out_p, &out_s) != 0);
      assert(out_p == nullptr && out_s == 0);
      assert(zucchini_apply(&dummy, kAtOffsetBound, &dummy, 1, &out_p, &out_s) != 0);
      out_p = reinterpret_cast<uint8_t*>(0x1);
      out_s = 99;
      assert(zucchini_split_in_place(nullptr, 10, &out_p, &out_s) != 0);
      assert(out_p == nullptr && out_s == 0);
    }
  }

  // 10. Overflowing ULEB128 length (0xFFFFFFFFFFFFFFFF) in DWARF .debug_info
  {
    std::vector<uint8_t> elf(1024, 0);
    elf[0] = 0x7F;
    elf[1] = 'E';
    elf[2] = 'L';
    elf[3] = 'F';
    elf[4] = 2;  // ELFCLASS64
    elf[5] = 1;  // ELFDATA2LSB
    elf[6] = 1;  // EV_CURRENT
    uint16_t e_type = 2;
    uint16_t e_machine = 62;  // EM_X86_64
    uint32_t e_version = 1;
    uint64_t e_phoff = 64;
    uint64_t e_shoff = 128;
    uint16_t e_ehsize = 64;
    uint16_t e_phentsize = 56;
    uint16_t e_phnum = 1;
    uint16_t e_shentsize = 64;
    uint16_t e_shnum = 5;
    uint16_t e_shstrndx = 2;
    std::memcpy(&elf[16], &e_type, 2);
    std::memcpy(&elf[18], &e_machine, 2);
    std::memcpy(&elf[20], &e_version, 4);
    std::memcpy(&elf[32], &e_phoff, 8);
    std::memcpy(&elf[40], &e_shoff, 8);
    std::memcpy(&elf[52], &e_ehsize, 2);
    std::memcpy(&elf[54], &e_phentsize, 2);
    std::memcpy(&elf[56], &e_phnum, 2);
    std::memcpy(&elf[58], &e_shentsize, 2);
    std::memcpy(&elf[60], &e_shnum, 2);
    std::memcpy(&elf[62], &e_shstrndx, 2);

    // Section 1: .symtab (SHT_SYMTAB = 2) at offset 512, size 48
    uint32_t sh1_name = 1;
    uint32_t sh1_type = 2;
    uint64_t sh1_offset = 512;
    uint64_t sh1_size = 48;
    std::memcpy(&elf[128 + 64 + 0], &sh1_name, 4);
    std::memcpy(&elf[128 + 64 + 4], &sh1_type, 4);
    std::memcpy(&elf[128 + 64 + 24], &sh1_offset, 8);
    std::memcpy(&elf[128 + 64 + 32], &sh1_size, 8);

    // Section 2: .shstrtab (SHT_STRTAB = 3) at offset 600, size 64
    uint32_t sh2_name = 9;
    uint32_t sh2_type = 3;
    uint64_t sh2_offset = 600;
    uint64_t sh2_size = 64;
    std::memcpy(&elf[128 + 128 + 0], &sh2_name, 4);
    std::memcpy(&elf[128 + 128 + 4], &sh2_type, 4);
    std::memcpy(&elf[128 + 128 + 24], &sh2_offset, 8);
    std::memcpy(&elf[128 + 128 + 32], &sh2_size, 8);
    const char kShstrtab[] =
        "\0.symtab\0.shstrtab\0.debug_abbrev\0.debug_info\0";
    std::memcpy(&elf[600], kShstrtab, sizeof(kShstrtab));

    // Section 3: .debug_abbrev (SHT_PROGBITS = 1) at offset 700, size 8
    uint32_t sh3_name = 19;
    uint32_t sh3_type = 1;
    uint64_t sh3_offset = 700;
    uint64_t sh3_size = 8;
    std::memcpy(&elf[128 + 192 + 0], &sh3_name, 4);
    std::memcpy(&elf[128 + 192 + 4], &sh3_type, 4);
    std::memcpy(&elf[128 + 192 + 24], &sh3_offset, 8);
    std::memcpy(&elf[128 + 192 + 32], &sh3_size, 8);
    const uint8_t kAbbrev[8] = {
        0x01,        // abbrev code 1
        0x2E,        // DW_TAG_subprogram
        0x00,        // no children
        0x02, 0x18,  // DW_AT_location, DW_FORM_exprloc
        0x00, 0x00,  // end of attributes
        0x00         // end of abbrev table
    };
    std::memcpy(&elf[700], kAbbrev, sizeof(kAbbrev));

    // Section 4: .debug_info (SHT_PROGBITS = 1) at offset 720, size 32
    // CU header (11 bytes) + code 1 (1 byte) + 10-byte ULEB128 (0xFFFFFFFFFFFFFFFF)
    // + trailing DW_OP_addr bytes (10 bytes)
    uint32_t sh4_name = 33;
    uint32_t sh4_type = 1;
    uint64_t sh4_offset = 720;
    uint64_t sh4_size = 32;
    std::memcpy(&elf[128 + 256 + 0], &sh4_name, 4);
    std::memcpy(&elf[128 + 256 + 4], &sh4_type, 4);
    std::memcpy(&elf[128 + 256 + 24], &sh4_offset, 8);
    std::memcpy(&elf[128 + 256 + 32], &sh4_size, 8);
    uint32_t cu_len = 28;
    uint16_t dwarf_ver = 4;
    uint32_t abbrev_off = 0;
    uint8_t addr_sz = 8;
    std::memcpy(&elf[720], &cu_len, 4);
    std::memcpy(&elf[724], &dwarf_ver, 2);
    std::memcpy(&elf[726], &abbrev_off, 4);
    elf[730] = addr_sz;
    elf[731] = 0x01;  // DIE abbrev code 1
    const uint8_t kMaxUleb128[10] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
                                     0xFF, 0xFF, 0xFF, 0xFF, 0x01};
    std::memcpy(&elf[732], kMaxUleb128, sizeof(kMaxUleb128));
    elf[742] = 0x03;  // DW_OP_addr

    // Symbol entry 1 at 512 + 24: st_shndx = 1, st_value = 0x401234
    uint16_t st_shndx = 1;
    uint64_t st_value = 0x401234ULL;
    std::memcpy(&elf[512 + 24 + 6], &st_shndx, 2);
    std::memcpy(&elf[512 + 24 + 8], &st_value, 8);

    std::vector<uint8_t> buf = elf;
    uint8_t* refs_out = nullptr;
    size_t refs_size = 0;
    int split_in_place_res =
        zucchini_split_in_place(buf.data(), buf.size(), &refs_out, &refs_size);
    assert(split_in_place_res == 0);
    assert(refs_out != nullptr && refs_size > 0);
    free(refs_out);

    uint8_t* skel_out = nullptr;
    size_t skel_size = 0;
    refs_out = nullptr;
    refs_size = 0;
    int split_res = zucchini_split(elf.data(), elf.size(), &skel_out,
                                   &skel_size, &refs_out, &refs_size);
    assert(split_res == 0);
    assert(skel_out != nullptr && refs_out != nullptr);
    free(skel_out);
    free(refs_out);

    // Also verify a stream of DW_FORM_indirect (0x16) bytes terminates cleanly
    std::vector<uint8_t> elf_indirect = elf;
    elf_indirect[704] = 0x16;  // DW_FORM_indirect in .debug_abbrev
    std::memset(&elf_indirect[732], 0x16, 20);  // stream of 0x16 in .debug_info
    skel_out = nullptr;
    skel_size = 0;
    refs_out = nullptr;
    refs_size = 0;
    split_res = zucchini_split(elf_indirect.data(), elf_indirect.size(),
                               &skel_out, &skel_size, &refs_out, &refs_size);
    assert(split_res == 0);
    assert(skel_out != nullptr && refs_out != nullptr);
    free(skel_out);
    free(refs_out);
  }

  printf("All edge case tests PASSED successfully!\n");
  return 0;
}
