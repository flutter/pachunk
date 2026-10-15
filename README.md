# Pachunk

Content-defined chunking, binary disassembly, and Zero-CAS delta patching engine (see [flutter/rfc#33](https://github.com/flutter/rfc/pull/33)).

## Repository Layout

```text
├── BUILD.bazel           # Root Bazel targets
├── MODULE.bazel          # Bazel module configuration ("pachunk")
├── pachunk/              # Dart package (CLI, compression engine, Zero-CAS client, FFI, tests)
├── third_party/          # Vendored C libraries
│   ├── libdeflate/       # libdeflate v1.23 (zero-copy deflate/inflate & CRC32/Adler32)
│   └── zstd/             # Zstandard v1.5.7 (compression & FastCover dictionary training)
├── tool/                 # CLI wrapper scripts & commit ingestion harness
└── zucchini/             # C++20 binary disassembler & ZREFS\x02 Global SoA splitter
```

## Architecture Overview

1. **Tri-Path Ingestion Dispatcher (`pachunk/lib/tri_path_dispatcher.dart`)**:
   - **Path A (Raw FastCDC)**: 64-bit gear-hash content-defined chunking (`FastCDC`) with `XXH3_128` content addressing.
   - **Path B (Deterministic Archive Unrolling)**: Unpacks ZIP/JAR/TAR.GZ/TAR.XZ containers via `libdeflate`, chunks inner entries independently, and records deterministic reconstruction headers.
   - **Path C (Executable Disassembly)**: Splits ELF, Mach-O, PE/COFF, DWARF, PDB, and Android DEX binaries into 7 homogeneous reference streams (`ZREFS\x02` Global Structure-of-Arrays) via `libzucchini` before FastCDC and Zstandard compression.
2. **Packfiles & Columnar Manifests (`pachunk/lib/common/`)**:
   - **`FLPK` v1 Packfiles**: Contiguous 256 KB superblocks with 24-byte `PackEntry` index records and optional Zstandard dictionaries.
   - **`FLMF` v3 FlatBuffer Manifests**: Zero-copy memory-mapped release manifests.
3. **Zero-CAS Client Engine (`pachunk/lib/client/`)**:
   - Reconstructs target releases directly from local baseline files (using APFS `clonefile` copy-on-write where supported) and coalesced HTTP Range requests against remote `.pack` files without maintaining a local chunk database.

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
