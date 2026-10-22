# Pachunk

Content-defined chunking, binary disassembly, and Zero-CAS delta patching engine (see [flutter/rfc#33](https://github.com/flutter/rfc/pull/33)).

## Repository Layout

```text
├── BUILD.bazel           # Root Bazel targets
├── MODULE.bazel          # Bazel module configuration ("pachunk")
├── pachunk/              # Dart package (CLI, compression engine, Zero-CAS client, FFI, tests)
│   └── example/          # Example CI script (ingest_flutter_sdk.dart)
├── third_party/          # Vendored C libraries
│   ├── libdeflate/       # libdeflate v1.23 (zero-copy deflate/inflate & CRC32/Adler32)
│   └── zstd/             # Zstandard v1.5.7 (compression & FastCover dictionary training)
└── zucchini/             # C++20 binary disassembler & ZREFS\x02 Global SoA splitter
```

## Architecture Overview

1. **Tri-Path Ingestion Dispatcher (`pachunk/lib/tri_path_dispatcher.dart`)**:
   - **Path A (Raw FastCDC)**: 64-bit gear-hash content-defined chunking (`FastCDC`) with `XXH3_128` content addressing.
   - **Path B (Deterministic Archive Unrolling)**: Unpacks ZIP/JAR/TAR.GZ/TAR.XZ containers via `libdeflate`, chunks inner entries independently, and records deterministic reconstruction headers.
   - **Path C (Executable Disassembly)**: Splits ELF, Mach-O, PE/COFF, DWARF, PDB, and Android DEX binaries into 7 homogeneous reference streams (`ZREFS\x02` Global Structure-of-Arrays) via `libzucchini` before FastCDC and Zstandard compression.
2. **Packfiles & Columnar Manifests (`pachunk/lib/common/`)**:
   - **`FLPK` v1 Packfiles**: Contiguous 256 KB superblocks with 24-byte `PackEntry` index records and optional Zstandard dictionaries.
   - **`FLMF` v3 FlatBuffer Manifests**: Zero-copy memory-mapped release manifests compressed with Zstandard Level 19+ (`btultra2`).
   - **Per-Chunk Codec & Zstd Level Tradeoffs**:
     - **Why `Zstd L15` (`ZSTD_btopt`) + `112 KiB` dictionary is the per-chunk sweet spot**: On independent `4–24 KiB` FastCDC chunks, `Zstd L15` already performs backward-optimal parsing across each chunk; `L19`/`L22 --ultra` double CI CPU (`93.9s -> 192.4s` on `linux-x64`) for `< 0.5%` gain (`-0.96 MB`) because `libzstd` clamps `windowLog` to `chunk.length`.
     - **Why alternative codecs (`Deflate`, `LZMA2/XZ`, `Brotli`) are not used for chunks**: On `8 KiB` (`C8K`) SDK chunks (`222.75 MB` at `636 MB/s` 1T decompression with Zstd-15), `libdeflate L12` / `zlib L9` are `+17.7 MB` / `+24.0 MB` larger; `LZMA2/XZ preset 6` is both larger on `8 KiB` (`+6.31 MB`) and `4 KiB` (`+19.49 MB`) chunks and `7.2x` slower to decompress (`88 MB/s`); and `Brotli q11` (`-3.15 MB`) requires `11.7x` more CI CPU (`1,100.6s`) at `2.6x` slower decompression (`241 MB/s`).
     - **`libzstd` `256 KiB` Dictionary Cliff**: Stock `ZSTD_createCDict` at L15 silently downgrades from `ZSTD_btopt` (`minMatch = 3`) to `ZSTD_btlazy2` (`minMatch = 5`) when `dictSize > 256 KiB`; any dictionary `> 256 KiB` must use `ZSTD_createCDict_advanced` to pin `ZSTD_btopt`.
3. **Zero-CAS Client Engine (`pachunk/lib/client/`)**:
   - Reconstructs target releases directly from local baseline files (using APFS `clonefile` copy-on-write where supported) and coalesced HTTP/2 Range requests (`64 B` default gap threshold) against remote `.pack` files without maintaining a local chunk database.

## Building Native Libraries & Running Tests

Build the native dynamic libraries (`libzucchini`, `libzstd`, `libdeflate`) with Bazel:

```bash
bazel build //zucchini:all //third_party/zstd:all //third_party/libdeflate:all
```

Run static analysis and the test suite from `pachunk/`:

```bash
cd pachunk
dart pub get
dart analyze
dart test
```

## CLI Usage

```bash
# Unified CLI entrypoint
cd pachunk
dart run bin/pachunk.dart --help

# Pack / ingest commands
dart run bin/pachunk.dart pack --help

# Client patch / sync commands
dart run bin/pachunk.dart patch --help
```
