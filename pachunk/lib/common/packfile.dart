import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'archive_util.dart' show ArchiveUtil;
import 'schema.dart';
export 'schema.dart' show BuildInfoBlock, FastCdcConfig, SourcePackageEntry;
import 'manifest_flatbuffer.dart';
import '../tri_path_dispatcher.dart';
import '../xxh3_128.dart';

/// Magic header bytes for Flutter Packfile format ('FPAC').
const List<int> kPackMagic = [0x46, 0x50, 0x41, 0x43]; // 'FPAC'

/// Fixed header size before Metadata / Table of Contents:
/// 4 bytes magic ('FPAC') + 4 bytes version + 4 bytes entry count N +
/// 4 bytes metadata size M + 4 bytes compressed TOC size T + 4 bytes flags.
const int kPackHeaderFixedSize = 24;

/// Packfile header flag: bit 0 indicates Chunk 0 is the shared Zstd dictionary (zdict).
const int kPackFlagHasZdict = 1 << 0;

/// Fixed byte size of each Table of Contents (TOC) entry (16 bytes hash + 8 bytes offset + 8 bytes length).
const int kPackTocEntrySize = 32;

/// Supported packfile format version.
const int kPackfileVersion = 1;

/// Maximum byte size accepted for each variable-length header section
/// (metadata and compressed TOC) when reading an untrusted packfile.
///
/// Bounds the allocation performed before the header is validated.
const int kMaxPackHeaderSectionBytes = 64 * 1024 * 1024;

/// Maximum compressed byte length accepted for a single TOC chunk entry when
/// reading an untrusted packfile.
const int kMaxPackChunkBytes = 512 * 1024 * 1024;

/// Represents an individual chunk entry in a Packfile's Table of Contents (TOC).
class PackEntry {
  /// 16-byte raw XXH3 128-bit digest BLOB of the uncompressed chunk.
  final Uint8List hashBlob;

  /// Byte offset from the beginning of the packfile where chunk compressed payload begins.
  final int offset;

  /// Byte length of the chunk compressed payload in the packfile.
  final int length;

  PackEntry({
    required this.hashBlob,
    required this.offset,
    required this.length,
  }) {
    if (hashBlob.length != 16) {
      throw ArgumentError.value(
        hashBlob.length,
        'hashBlob',
        'PackEntry hash must be exactly 16 bytes',
      );
    }
  }

  /// Hexadecimal string representation of the 128-bit hash.
  String get hashHex => bytesToHex(hashBlob);

  /// Canonical prefixed hash string (`xxh128:...`).
  String get hashString => 'xxh128:$hashHex';

  @override
  String toString() => 'PackEntry($hashHex, offset: $offset, len: $length)';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PackEntry &&
          offset == other.offset &&
          length == other.length &&
          hashHex == other.hashHex;

  @override
  int get hashCode => Object.hash(hashHex, offset, length);
}

/// Parsed Packfile header and Table of Contents (TOC).
class PackfileHeader {
  final int version;
  final int entryCount;
  final int metadataSize;
  final int compressedTocSize;
  final int flags;
  final List<PackEntry> entries;
  final Map<String, PackEntry> _entryMap;
  final int headerSize;
  final List<SourcePackageEntry> sourcePackages;
  final Map<String, String> infoBlock;

  bool get hasZdict => (flags & kPackFlagHasZdict) != 0;

  PackfileHeader({
    required this.version,
    required this.entryCount,
    this.metadataSize = 0,
    required this.compressedTocSize,
    this.flags = 0,
    required this.entries,
    required this.headerSize,
    this.sourcePackages = const [],
    Map<String, String> infoBlock = const {},
  }) : infoBlock = Map<String, String>.unmodifiable(infoBlock),
       _entryMap = {
         for (final entry in entries) ...{
           entry.hashHex.toLowerCase(): entry,
           entry.hashString.toLowerCase(): entry,
           if (entry.hashString.startsWith('xxh128:'))
             'xxh3:${entry.hashHex.toLowerCase()}': entry,
         },
       };

  /// Looks up a TOC entry by raw 16-byte hash blob or hash string ('xxh128:...', hex).
  PackEntry? getEntry(String hashOrHex) {
    var key = hashOrHex.trim().toLowerCase();
    return _entryMap[key];
  }

  /// Looks up a TOC entry by raw 16-byte hash BLOB.
  PackEntry? getEntryByBlob(Uint8List hashBlob) {
    return getEntry(bytesToHex(hashBlob));
  }

  /// Checks if a chunk hash is contained in this packfile TOC.
  bool containsHash(String hashOrHex) => getEntry(hashOrHex) != null;

  /// Checks if a chunk hash BLOB is contained in this packfile TOC.
  bool containsHashBlob(Uint8List hashBlob) => getEntryByBlob(hashBlob) != null;

  @override
  String toString() =>
      'PackfileHeader(v$version, entries: $entryCount, meta: $metadataSize B, packages: ${sourcePackages.length}, infoKeys: ${infoBlock.length}, compressedToc: $compressedTocSize B, headerSize: $headerSize B)';
}

typedef _PreparedPackLayout = ({
  Uint8List headerPrefix,
  int baseOffset,
  int totalFileBytes,
  int totalPayloadSize,
  List<int> payloadRelativeOffsets,
  List<Uint8List> resolvedCompressed,
  Map<String, PackEntry> offsets,
});

typedef _OrderedPackChunks = ({
  List<Uint8List> resolvedCompressed,
  List<int> payloadRelativeOffsets,
  int totalPayloadSize,
});

typedef _PackProgress = void Function(
  int completedChunks,
  int totalChunks,
  int bytesWritten,
  int totalBytes,
  String stage,
);

typedef _FixedPackHeader = ({
  int version,
  int entryCount,
  int metadataSize,
  int compressedTocSize,
  int flags,
  int expectedHeaderSize,
});

/// Constructs and emits binary `.pack` files with `FPAC` header, compressed TOC, and compressed chunk payloads.
class PackfileWriter {
  final int version;
  Uint8List? dict;
  Uint8List? dictHashBlob;
  List<SourcePackageEntry> sourcePackages;
  Map<String, String> infoBlock;
  _PreparedPackLayout? _cachedLayout;
  final List<
    ({
      Uint8List hashBlob,
      Uint8List? rawData,
      Uint8List? compressedData,
      File? sourceFile,
    })
  >
  _chunks = [];
  final Set<String> _seenHashes = {};

  PackfileWriter({
    this.version = kPackfileVersion,
    this.dict,
    this.dictHashBlob,
    this.sourcePackages = const [],
    Map<String, String>? infoBlock,
  }) : infoBlock = infoBlock != null
           ? Map<String, String>.unmodifiable(infoBlock)
           : const {} {
    if (dict != null && dict!.isNotEmpty) {
      setDictionary(dict!, dictHash: dictHashBlob);
    }
  }

  /// Sets the upstream archive `(name, wireBytes)` table to embed in the `FPAC` header metadata.
  void setSourcePackages(List<SourcePackageEntry> packages) {
    _cachedLayout = null;
    sourcePackages = List<SourcePackageEntry>.unmodifiable(packages);
  }

  /// Sets the build & format parameter metadata to embed in the `FPAC` header.
  void setInfoBlock(Map<String, String> info) {
    _cachedLayout = null;
    infoBlock = Map<String, String>.unmodifiable(info);
  }

  Uint8List _serializeMetadata() => BuildMetadataFlatBuffer.serialize(
    infoBlock: infoBlock,
    sourcePackages: sourcePackages,
  );

  /// Sets the trained dictionary for micro-chunk compression.
  /// If set, the dictionary is automatically positioned as Chunk 0 (index 0).
  void setDictionary(Uint8List dictionary, {Uint8List? dictHash}) {
    _cachedLayout = null;
    dict = dictionary;
    final hBlob = dictHash ?? xxh3_128(dictionary).toBytes();
    dictHashBlob = hBlob;
    final hex = bytesToHex(hBlob);

    if (_chunks.isNotEmpty && bytesToHex(_chunks.first.hashBlob) == hex) {
      return;
    }

    if (_seenHashes.contains(hex)) {
      final idx = _chunks.indexWhere((c) => bytesToHex(c.hashBlob) == hex);
      if (idx > 0) {
        final existing = _chunks.removeAt(idx);
        _chunks.insert(0, existing);
      }
    } else {
      _seenHashes.add(hex);
      _chunks.insert(0, (
        hashBlob: hBlob,
        rawData: dictionary,
        compressedData: TriPathDispatcher.compressZstd(dictionary),
        sourceFile: null,
      ));
    }
  }

  /// Total number of unique chunks queued for packing.
  int get count => _chunks.length;

  /// Adds a chunk to the packfile. Duplicate chunk hashes are safely ignored.
  void addChunk(
    Uint8List hashBlob,
    Uint8List? data, {
    Uint8List? compressedData,
    File? sourceFile,
  }) {
    if (hashBlob.length != 16) {
      throw ArgumentError.value(
        hashBlob.length,
        'hashBlob',
        'Chunk hash must be exactly 16 bytes',
      );
    }
    if (data == null && compressedData == null && sourceFile == null) {
      throw ArgumentError(
        'addChunk called for ${bytesToHex(hashBlob)} without rawData, compressedData, or sourceFile',
      );
    }
    final hex = bytesToHex(hashBlob);
    if (_seenHashes.add(hex)) {
      _cachedLayout = null;
      _chunks.add((
        hashBlob: hashBlob,
        rawData: compressedData != null ? null : data,
        compressedData: compressedData,
        sourceFile: sourceFile,
      ));
    }
  }

  /// Adds a chunk by computing its 128-bit XXH3 digest.
  void addChunkByData(Uint8List data) {
    final digest = xxh3_128(data);
    addChunk(digest.toBytes(), data);
  }

  static void _writeFixedHeader(
    Uint8List target, {
    required int version,
    required int entryCount,
    required int metadataSize,
    required int compressedTocSize,
    required int flags,
  }) {
    final bd = ByteData.sublistView(target, 0, kPackHeaderFixedSize);
    target[0] = kPackMagic[0];
    target[1] = kPackMagic[1];
    target[2] = kPackMagic[2];
    target[3] = kPackMagic[3];
    bd.setUint32(4, version, Endian.little);
    bd.setUint32(8, entryCount, Endian.little);
    bd.setUint32(12, metadataSize, Endian.little);
    bd.setUint32(16, compressedTocSize, Endian.little);
    bd.setUint32(20, flags, Endian.little);
  }

  _PreparedPackLayout _prepareLayout({_PackProgress? onProgress}) {
    final cached = _cachedLayout;
    if (cached != null) return cached;

    final metadataBytes = _serializeMetadata();
    final flags = (dict != null && dict!.isNotEmpty) ? kPackFlagHasZdict : 0;

    // 1-2. Resolve compressed payloads and relative payload offsets.
    final ordered = _validateAndOrderChunks();

    // 3-5. Compress the TOC, assemble the aligned header prefix, and build the
    // canonical hash -> PackEntry index.
    final layout = _serializeTocAndIndex(
      metadataBytes: metadataBytes,
      flags: flags,
      ordered: ordered,
      onProgress: onProgress,
    );
    _cachedLayout = layout;
    return layout;
  }

  /// Resolves the compressed payload of every queued chunk (in insertion order,
  /// with the dictionary at index 0 when present) and computes each payload's
  /// offset relative to the start of the payload region.
  _OrderedPackChunks _validateAndOrderChunks() {
    final n = _chunks.length;
    final dictHex = dictHashBlob != null ? bytesToHex(dictHashBlob!) : null;
    final resolvedCompressed = <Uint8List>[
      for (int i = 0; i < n; i++) _resolveCompressedChunk(i, dictHex),
    ];

    final payloadRelativeOffsets = List<int>.filled(n, 0);
    int curRel = 0;
    for (int i = 0; i < n; i++) {
      payloadRelativeOffsets[i] = curRel;
      curRel += resolvedCompressed[i].length;
    }
    return (
      resolvedCompressed: resolvedCompressed,
      payloadRelativeOffsets: payloadRelativeOffsets,
      totalPayloadSize: curRel,
    );
  }

  /// Returns the compressed payload of chunk [index], compressing raw data
  /// (from memory or its source file) on demand.
  ///
  /// The dictionary chunk itself is compressed without the dictionary; all
  /// other chunks use the dictionary when one is configured.
  Uint8List _resolveCompressedChunk(int index, String? dictHex) {
    final chunk = _chunks[index];
    final precompressed = chunk.compressedData;
    if (precompressed != null) return precompressed;

    final source = chunk.sourceFile;
    final raw = source != null && source.existsSync()
        ? source.readAsBytesSync()
        : chunk.rawData;
    if (raw == null) {
      throw StateError(
        'Packfile chunk ${bytesToHex(chunk.hashBlob)} has no rawData, sourceFile, or compressedData',
      );
    }
    final isDictChunk =
        (dictHex != null && bytesToHex(chunk.hashBlob) == dictHex) ||
        (index == 0 && dict != null && dict == raw);
    if (isDictChunk) return TriPathDispatcher.compressZstd(raw);

    final activeDict = dict;
    return (activeDict != null && activeDict.isNotEmpty)
        ? TriPathDispatcher.compressZstd(raw, dict: activeDict)
        : TriPathDispatcher.compressZstd(raw);
  }

  /// Serializes the compressed TOC and aligned header prefix for [ordered]
  /// chunks and builds the canonical hash -> [PackEntry] lookup table.
  _PreparedPackLayout _serializeTocAndIndex({
    required Uint8List metadataBytes,
    required int flags,
    required _OrderedPackChunks ordered,
    _PackProgress? onProgress,
  }) {
    final n = ordered.resolvedCompressed.length;
    if (n == 0) {
      final totalSize = kPackHeaderFixedSize + metadataBytes.length;
      return (
        headerPrefix: _assembleHeaderPrefix(
          totalSize: totalSize,
          entryCount: 0,
          metadataBytes: metadataBytes,
          compressedToc: Uint8List(0),
          flags: flags,
        ),
        baseOffset: totalSize,
        totalFileBytes: totalSize,
        totalPayloadSize: 0,
        payloadRelativeOffsets: const <int>[],
        resolvedCompressed: const <Uint8List>[],
        offsets: const <String, PackEntry>{},
      );
    }

    onProgress?.call(
      0,
      n,
      0,
      ordered.totalPayloadSize,
      'Compressing packfile TOC ($n entries)...',
    );

    final (:baseOffset, :compressedToc) = _compressTocWithStableBase(
      metadataBytes.length,
      ordered,
    );
    return (
      headerPrefix: _assembleHeaderPrefix(
        totalSize: baseOffset,
        entryCount: n,
        metadataBytes: metadataBytes,
        compressedToc: compressedToc,
        flags: flags,
      ),
      baseOffset: baseOffset,
      totalFileBytes: baseOffset + ordered.totalPayloadSize,
      totalPayloadSize: ordered.totalPayloadSize,
      payloadRelativeOffsets: ordered.payloadRelativeOffsets,
      resolvedCompressed: ordered.resolvedCompressed,
      offsets: _buildOffsetIndex(baseOffset, ordered),
    );
  }

  /// Fills [toc] with one 32-byte entry per chunk, with absolute offsets
  /// relative to [baseOffset].
  void _populateToc(Uint8List toc, int baseOffset, _OrderedPackChunks ordered) {
    final tocByteData = ByteData.sublistView(toc);
    for (int i = 0; i < ordered.resolvedCompressed.length; i++) {
      final tocPos = i * kPackTocEntrySize;
      toc.setRange(tocPos, tocPos + 16, _chunks[i].hashBlob);
      tocByteData.setUint64(
        tocPos + 16,
        baseOffset + ordered.payloadRelativeOffsets[i],
        Endian.little,
      );
      tocByteData.setUint64(
        tocPos + 24,
        ordered.resolvedCompressed[i].length,
        Endian.little,
      );
    }
  }

  /// Constructs the TOC with a stable 64-byte aligned `baseOffset`.
  ///
  /// The compressed TOC size depends on the offsets it encodes, so the base
  /// offset is iterated until the compressed TOC fits before it.
  ({int baseOffset, Uint8List compressedToc}) _compressTocWithStableBase(
    int metadataLength,
    _OrderedPackChunks ordered,
  ) {
    final uncompressedToc = Uint8List(
      ordered.resolvedCompressed.length * kPackTocEntrySize,
    );
    _populateToc(uncompressedToc, 0, ordered);
    final estimatedComp = TriPathDispatcher.compressZstd(uncompressedToc);

    int minBase =
        kPackHeaderFixedSize + metadataLength + estimatedComp.length + 32;
    int baseOffset = (minBase + 63) & ~63;

    for (int iter = 0; iter < 5; iter++) {
      _populateToc(uncompressedToc, baseOffset, ordered);
      final compressedToc = TriPathDispatcher.compressZstd(uncompressedToc);
      final neededBase =
          kPackHeaderFixedSize + metadataLength + compressedToc.length;
      if (neededBase <= baseOffset) {
        return (baseOffset: baseOffset, compressedToc: compressedToc);
      }
      minBase = neededBase + 32;
      baseOffset = (minBase + 63) & ~63;
    }
    throw StateError(
      'Packfile TOC base offset failed to converge for ${ordered.resolvedCompressed.length} entries',
    );
  }

  /// Assembles the aligned header prefix (24B fixed header + metadata +
  /// compressed TOC + zero-padding to [totalSize]).
  Uint8List _assembleHeaderPrefix({
    required int totalSize,
    required int entryCount,
    required Uint8List metadataBytes,
    required Uint8List compressedToc,
    required int flags,
  }) {
    final headerPrefix = Uint8List(totalSize);
    _writeFixedHeader(
      headerPrefix,
      version: version,
      entryCount: entryCount,
      metadataSize: metadataBytes.length,
      compressedTocSize: compressedToc.length,
      flags: flags,
    );
    final tocStart = kPackHeaderFixedSize + metadataBytes.length;
    headerPrefix.setRange(kPackHeaderFixedSize, tocStart, metadataBytes);
    headerPrefix.setRange(
      tocStart,
      tocStart + compressedToc.length,
      compressedToc,
    );
    return headerPrefix;
  }

  /// Builds the canonical hash -> [PackEntry] lookup table keyed by bare hex,
  /// `xxh128:` and `xxh3:` prefixed hashes.
  Map<String, PackEntry> _buildOffsetIndex(
    int baseOffset,
    _OrderedPackChunks ordered,
  ) {
    final Map<String, PackEntry> offsets = {};
    for (int i = 0; i < ordered.resolvedCompressed.length; i++) {
      final chunk = _chunks[i];
      final entry = PackEntry(
        hashBlob: chunk.hashBlob,
        offset: baseOffset + ordered.payloadRelativeOffsets[i],
        length: ordered.resolvedCompressed[i].length,
      );
      final hex = bytesToHex(chunk.hashBlob);
      offsets[hex] = entry;
      offsets['xxh128:$hex'] = entry;
      offsets['xxh3:$hex'] = entry;
    }
    return Map<String, PackEntry>.unmodifiable(offsets);
  }

  /// Computes the total byte size of the completed packfile.
  int computeTotalSize() => _prepareLayout().totalFileBytes;

  /// Computes the byte offsets and lengths of all chunks in the resulting packfile
  /// without requiring serialization to disk, enabling Zero-TOC manifest generation.
  Map<String, PackEntry> computeOffsets() => _prepareLayout().offsets;

  /// Serializes the entire packfile into a continuous in-memory [Uint8List].
  Uint8List toBytes() {
    final layout = _prepareLayout();
    if (layout.resolvedCompressed.isEmpty) {
      return Uint8List.fromList(layout.headerPrefix);
    }

    final buffer = Uint8List(layout.totalFileBytes);
    buffer.setRange(0, layout.headerPrefix.length, layout.headerPrefix);

    for (int i = 0; i < layout.resolvedCompressed.length; i++) {
      final compData = layout.resolvedCompressed[i];
      final offset = layout.baseOffset + layout.payloadRelativeOffsets[i];
      buffer.setRange(offset, offset + compData.length, compData);
    }

    return buffer;
  }

  /// Writes the packfile synchronously to [file], reusing any previously prepared
  /// layout and compressed chunks from [computeOffsets].
  ///
  /// The packfile is streamed to a sibling temporary file, flushed, and then
  /// atomically renamed over [file], so an interrupted write never leaves a
  /// truncated packfile at [file].
  void writeToSync(
    File file, {
    void Function(
      int completedChunks,
      int totalChunks,
      int bytesWritten,
      int totalBytes,
      String stage,
    )?
    onProgress,
  }) {
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }

    final layout = _prepareLayout(onProgress: onProgress);
    final tmpFile = File(
      p.join(
        file.parent.path,
        '.${p.basename(file.path)}.tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}',
      ),
    );
    try {
      _streamLayoutSync(tmpFile, layout, onProgress);
      ArchiveUtil.atomicRenameWithTombstone(tmpFile, file);
    } catch (_) {
      _deleteQuietly(tmpFile);
      rethrow;
    }
  }

  /// Streams the header prefix and all compressed payloads of [layout] to
  /// [target], then flushes and closes it.
  static void _streamLayoutSync(
    File target,
    _PreparedPackLayout layout,
    _PackProgress? onProgress,
  ) {
    final raf = target.openSync(mode: FileMode.write);
    try {
      raf.writeFromSync(layout.headerPrefix);
      _writePayloadsSync(raf, layout, onProgress);
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
  }

  static void _writePayloadsSync(
    RandomAccessFile raf,
    _PreparedPackLayout layout,
    _PackProgress? onProgress,
  ) {
    final n = layout.resolvedCompressed.length;
    final totalBytes = layout.totalFileBytes;
    if (n == 0) {
      onProgress?.call(0, 0, totalBytes, totalBytes, 'Empty packfile written');
      return;
    }

    int bytesWrittenSoFar = layout.headerPrefix.length;
    for (int i = 0; i < n; i++) {
      final compChunk = layout.resolvedCompressed[i];
      raf.writeFromSync(compChunk);
      bytesWrittenSoFar += compChunk.length;
      if (onProgress != null && ((i & 0x3FF) == 0 || i == n - 1)) {
        onProgress(
          i + 1,
          n,
          bytesWrittenSoFar,
          totalBytes,
          'Streaming chunks to disk (${i + 1}/$n)...',
        );
      }
    }

    onProgress?.call(
      n,
      n,
      totalBytes,
      totalBytes,
      'Finalizing packfile TOC index...',
    );
  }

  static void _deleteQuietly(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // Best effort: stale temp files are swept on engine startup.
    }
  }

  /// Writes the packfile asynchronously to [file].
  Future<void> writeToFile(File file) async {
    writeToSync(file);
  }

  /// Convenient helper to create a packfile directly from an iterable of chunks.
  static void createPackfileSync(
    File packFile,
    Iterable<({Uint8List hashBlob, Uint8List data})> chunks, {
    int version = kPackfileVersion,
    Uint8List? dict,
    List<SourcePackageEntry> sourcePackages = const [],
    Map<String, String>? infoBlock,
  }) {
    final writer = PackfileWriter(
      version: version,
      dict: dict,
      sourcePackages: sourcePackages,
      infoBlock: infoBlock,
    );
    for (final chunk in chunks) {
      writer.addChunk(chunk.hashBlob, chunk.data);
    }
    writer.writeToSync(packFile);
  }

  /// Convenient helper to create a packfile asynchronously from an iterable of chunks.
  static Future<void> createPackfile(
    File packFile,
    Iterable<({Uint8List hashBlob, Uint8List data})> chunks, {
    int version = kPackfileVersion,
    Uint8List? dict,
    List<SourcePackageEntry> sourcePackages = const [],
    Map<String, String>? infoBlock,
  }) async {
    final writer = PackfileWriter(
      version: version,
      dict: dict,
      sourcePackages: sourcePackages,
      infoBlock: infoBlock,
    );
    for (final chunk in chunks) {
      writer.addChunk(chunk.hashBlob, chunk.data);
    }
    await writer.writeToFile(packFile);
  }
}

/// Reads and parses Packfile (`FPAC`) headers, Table of Contents (TOC), and random-access chunk payloads.
class PackfileReader {
  static _FixedPackHeader _parseFixedHeader(Uint8List bytes) {
    if (bytes.length < kPackHeaderFixedSize) {
      throw FormatException(
        'Invalid packfile: byte length (${bytes.length}) less than header size ($kPackHeaderFixedSize)',
      );
    }

    if (bytes[0] != kPackMagic[0] ||
        bytes[1] != kPackMagic[1] ||
        bytes[2] != kPackMagic[2] ||
        bytes[3] != kPackMagic[3]) {
      throw const FormatException('Invalid packfile magic: expected "FPAC"');
    }

    final byteData = ByteData.sublistView(bytes, 0, kPackHeaderFixedSize);
    final version = byteData.getUint32(4, Endian.little);
    if (version != kPackfileVersion) {
      throw FormatException(
        'Unsupported packfile version: $version (expected $kPackfileVersion)',
      );
    }

    final entryCount = byteData.getUint32(8, Endian.little);
    final metadataSize = _checkSectionCap(
      'metadata',
      byteData.getUint32(12, Endian.little),
    );
    final compressedTocSize = _checkSectionCap(
      'compressed TOC',
      byteData.getUint32(16, Endian.little),
    );
    final flags = byteData.getUint32(20, Endian.little);

    return (
      version: version,
      entryCount: entryCount,
      metadataSize: metadataSize,
      compressedTocSize: compressedTocSize,
      flags: flags,
      expectedHeaderSize:
          kPackHeaderFixedSize + metadataSize + compressedTocSize,
    );
  }

  /// Rejects a header section [size] above [kMaxPackHeaderSectionBytes].
  static int _checkSectionCap(String section, int size) {
    if (size > kMaxPackHeaderSectionBytes) {
      throw FormatException(
        'Packfile $section size ($size bytes) exceeds maximum of $kMaxPackHeaderSectionBytes bytes',
      );
    }
    return size;
  }

  /// Whether a chunk at [offset] with [length] bytes is a valid, non-negative,
  /// non-overflowing range within the optional [fileLength].
  static bool _isEntryRangeValid(int offset, int length, int? fileLength) {
    final end = offset + length;
    return offset >= 0 &&
        length >= 0 &&
        length <= kMaxPackChunkBytes &&
        end >= offset &&
        (fileLength == null || end <= fileLength);
  }

  static FormatException _invalidEntryRange(
    String label,
    int offset,
    int length,
    int? fileLength,
  ) => FormatException(
    'Invalid packfile $label range: offset=$offset, length=$length'
    '${fileLength != null ? ', file length=$fileLength' : ''}',
  );

  /// Throws a [FormatException] unless [entry] lies within [fileLength] bytes.
  static void _checkEntryRange(PackEntry entry, int fileLength) {
    if (!_isEntryRangeValid(entry.offset, entry.length, fileLength)) {
      throw _invalidEntryRange(
        'chunk ${entry.hashHex}',
        entry.offset,
        entry.length,
        fileLength,
      );
    }
  }

  static ({
    Map<String, String> infoBlock,
    List<SourcePackageEntry> sourcePackages,
  })
  _decodeMetadataSlice(Uint8List bytes, int offset, int metadataSize) {
    if (metadataSize == 0) {
      return (
        infoBlock: const <String, String>{},
        sourcePackages: const <SourcePackageEntry>[],
      );
    }
    final metaBytes = Uint8List.sublistView(
      bytes,
      offset,
      offset + metadataSize,
    );
    return BuildMetadataFlatBuffer.deserialize(metaBytes);
  }

  /// Builds a TOC-less [PackfileHeader] from [fixed] and the metadata section
  /// starting at [metadataOffset] in [bytes].
  static PackfileHeader _buildMetadataOnlyHeader(
    _FixedPackHeader fixed,
    Uint8List bytes,
    int metadataOffset,
  ) {
    final meta = _decodeMetadataSlice(
      bytes,
      metadataOffset,
      fixed.metadataSize,
    );
    return PackfileHeader(
      version: fixed.version,
      entryCount: fixed.entryCount,
      metadataSize: fixed.metadataSize,
      compressedTocSize: fixed.compressedTocSize,
      flags: fixed.flags,
      entries: const [],
      headerSize: fixed.expectedHeaderSize,
      sourcePackages: meta.sourcePackages,
      infoBlock: meta.infoBlock,
    );
  }

  /// Decompresses and validates the TOC section of [bytes].
  static Uint8List _decompressToc(Uint8List bytes, _FixedPackHeader fixed) {
    final tocStart = kPackHeaderFixedSize + fixed.metadataSize;
    final compressedToc = Uint8List.sublistView(
      bytes,
      tocStart,
      tocStart + fixed.compressedTocSize,
    );
    final uncompressedToc = TriPathDispatcher.decompressZstd(compressedToc);
    if (identical(uncompressedToc, compressedToc)) {
      throw FormatException(
        'Failed to decompress packfile TOC: corrupted or invalid compressed stream (${fixed.compressedTocSize} bytes)',
      );
    }

    final expectedUncompressedTocSize = fixed.entryCount * kPackTocEntrySize;
    if (uncompressedToc.length != expectedUncompressedTocSize) {
      throw FormatException(
        'Decompressed TOC size mismatch: got ${uncompressedToc.length} bytes, expected exactly $expectedUncompressedTocSize for ${fixed.entryCount} entries',
      );
    }
    return uncompressedToc;
  }

  /// Decodes and bounds-checks all TOC entries in [bytes].
  ///
  /// When [fileLength] is known, every entry must also end within it.
  static List<PackEntry> _parseTocEntries(
    Uint8List bytes,
    _FixedPackHeader fixed, {
    int? fileLength,
  }) {
    final uncompressedToc = _decompressToc(bytes, fixed);
    final tocByteData = ByteData.sublistView(uncompressedToc);
    final List<PackEntry> entries = [];

    for (int i = 0; i < fixed.entryCount; i++) {
      final tocOffset = i * kPackTocEntrySize;
      final offset = tocByteData.getUint64(tocOffset + 16, Endian.little);
      final length = tocByteData.getUint64(tocOffset + 24, Endian.little);
      if (!_isEntryRangeValid(offset, length, fileLength)) {
        throw _invalidEntryRange('TOC entry $i', offset, length, fileLength);
      }
      final hashBlob = Uint8List.sublistView(
        uncompressedToc,
        tocOffset,
        tocOffset + 16,
      );
      entries.add(
        PackEntry(hashBlob: hashBlob, offset: offset, length: length),
      );
    }
    return entries;
  }

  /// Parses the [PackfileHeader] from in-memory bytes.
  /// [bytes] must contain at least the 24-byte header + metadata + compressed TOC.
  static PackfileHeader parseHeader(Uint8List bytes) =>
      _parseHeaderBytes(bytes);

  static PackfileHeader _parseHeaderBytes(Uint8List bytes, {int? fileLength}) {
    final fixed = _parseFixedHeader(bytes);
    if (bytes.length < fixed.expectedHeaderSize) {
      throw FormatException(
        'Truncated packfile header: has ${bytes.length} bytes, expected at least ${fixed.expectedHeaderSize} for metadata (${fixed.metadataSize} bytes) and compressed TOC (${fixed.compressedTocSize} bytes)',
      );
    }

    final meta = _decodeMetadataSlice(
      bytes,
      kPackHeaderFixedSize,
      fixed.metadataSize,
    );
    final entries = fixed.entryCount == 0
        ? const <PackEntry>[]
        : _parseTocEntries(bytes, fixed, fileLength: fileLength);

    return PackfileHeader(
      version: fixed.version,
      entryCount: fixed.entryCount,
      metadataSize: fixed.metadataSize,
      compressedTocSize: fixed.compressedTocSize,
      flags: fixed.flags,
      entries: entries,
      headerSize: fixed.expectedHeaderSize,
      sourcePackages: meta.sourcePackages,
      infoBlock: meta.infoBlock,
    );
  }

  /// Parses only the fixed header and uncompressed metadata from [bytes],
  /// without reading or decompressing the TOC ($O(1)$ inspection).
  static PackfileHeader parseMetadataOnly(Uint8List bytes) {
    final fixed = _parseFixedHeader(bytes);
    final minMetaBytes = kPackHeaderFixedSize + fixed.metadataSize;
    if (bytes.length < minMetaBytes) {
      throw FormatException(
        'Truncated packfile metadata: has ${bytes.length} bytes, expected at least $minMetaBytes',
      );
    }
    return _buildMetadataOnlyHeader(fixed, bytes, kPackHeaderFixedSize);
  }

  /// Parses the fixed header read from [path], rejecting short reads.
  static _FixedPackHeader _parseFixedFromRaf(
    Uint8List fixedBytes,
    String path,
  ) {
    if (fixedBytes.length < kPackHeaderFixedSize) {
      throw FormatException('Truncated packfile header in $path');
    }
    return _parseFixedHeader(fixedBytes);
  }

  /// Rejects a header [section] ending at [requiredBytes] beyond [fileLength],
  /// before any buffer for it is allocated.
  static void _checkFitsFile(
    int requiredBytes,
    int fileLength,
    String section,
    String path,
  ) {
    if (requiredBytes > fileLength) {
      throw FormatException(
        'Truncated packfile $section in $path: requires $requiredBytes bytes, file has $fileLength',
      );
    }
  }

  /// Returns [bytes] if it holds at least [expected] bytes.
  static Uint8List _requireRead(
    Uint8List bytes,
    int expected,
    String section,
    String path,
  ) {
    if (bytes.length < expected) {
      throw FormatException('Truncated packfile $section in $path');
    }
    return bytes;
  }

  /// Validates the fixed header read from a file of [fileLength] bytes and
  /// returns it once its metadata (and, with [includeToc], its TOC) is known
  /// to fit in the file.
  static _FixedPackHeader _planRafRead(
    Uint8List fixedBytes,
    int fileLength,
    String path, {
    required bool includeToc,
  }) {
    final fixed = _parseFixedFromRaf(fixedBytes, path);
    final requiredBytes = includeToc
        ? fixed.expectedHeaderSize
        : kPackHeaderFixedSize + fixed.metadataSize;
    _checkFitsFile(
      requiredBytes,
      fileLength,
      includeToc ? 'header/TOC' : 'metadata',
      path,
    );
    return fixed;
  }

  /// Joins [fixedBytes] and the [payloadBytes] read after them, and parses the
  /// full header with TOC entries bounded by [fileLength].
  static PackfileHeader _finishHeaderRead(
    Uint8List fixedBytes,
    Uint8List payloadBytes,
    _FixedPackHeader fixed,
    int fileLength,
    String path,
  ) {
    final remaining = fixed.expectedHeaderSize - kPackHeaderFixedSize;
    _requireRead(payloadBytes, remaining, 'header/TOC', path);
    final fullHeaderBytes = Uint8List(fixed.expectedHeaderSize)
      ..setRange(0, kPackHeaderFixedSize, fixedBytes)
      ..setRange(kPackHeaderFixedSize, fixed.expectedHeaderSize, payloadBytes);
    return _parseHeaderBytes(fullHeaderBytes, fileLength: fileLength);
  }

  /// Checks [chunkBytes] holds all of [entry] and decompresses it.
  static Uint8List _validateAndDecompressChunk(
    Uint8List chunkBytes,
    PackEntry entry,
    Uint8List? dict,
  ) {
    if (chunkBytes.length != entry.length) {
      throw StateError(
        'Failed to read full chunk ${entry.hashHex}: got ${chunkBytes.length} of ${entry.length} bytes',
      );
    }
    return TriPathDispatcher.decompressZstd(chunkBytes, dict: dict);
  }

  /// Reads only the header and metadata synchronously from a file without loading or decompressing the TOC.
  static PackfileHeader readMetadataFromFileSync(File file) {
    final raf = file.openSync(mode: FileMode.read);
    try {
      return readMetadataFromRafSync(raf);
    } finally {
      raf.closeSync();
    }
  }

  /// Reads only the header and metadata synchronously from an open [RandomAccessFile].
  static PackfileHeader readMetadataFromRafSync(RandomAccessFile raf) {
    raf.setPositionSync(0);
    final fixedBytes = raf.readSync(kPackHeaderFixedSize);
    final fixed = _planRafRead(
      fixedBytes,
      raf.lengthSync(),
      raf.path,
      includeToc: false,
    );
    final size = fixed.metadataSize;
    final metaBytes = size == 0 ? Uint8List(0) : raf.readSync(size);
    _requireRead(metaBytes, size, 'metadata', raf.path);
    return _buildMetadataOnlyHeader(fixed, metaBytes, 0);
  }

  /// Reads only the header and metadata asynchronously from a file without loading or decompressing the TOC.
  static Future<PackfileHeader> readMetadataFromFile(File file) async {
    final raf = await file.open(mode: FileMode.read);
    try {
      return await readMetadataFromRaf(raf);
    } finally {
      await raf.close();
    }
  }

  /// Reads only the header and metadata asynchronously from an open [RandomAccessFile].
  static Future<PackfileHeader> readMetadataFromRaf(
    RandomAccessFile raf,
  ) async {
    await raf.setPosition(0);
    final fixedBytes = await raf.read(kPackHeaderFixedSize);
    final fixed = _planRafRead(
      fixedBytes,
      await raf.length(),
      raf.path,
      includeToc: false,
    );
    final size = fixed.metadataSize;
    final metaBytes = size == 0 ? Uint8List(0) : await raf.read(size);
    _requireRead(metaBytes, size, 'metadata', raf.path);
    return _buildMetadataOnlyHeader(fixed, metaBytes, 0);
  }

  /// Reads [PackfileHeader] synchronously from a file.
  static PackfileHeader readHeaderFromFileSync(File file) {
    final raf = file.openSync(mode: FileMode.read);
    try {
      return readHeaderFromRafSync(raf);
    } finally {
      raf.closeSync();
    }
  }

  /// Reads [PackfileHeader] synchronously from an open [RandomAccessFile].
  static PackfileHeader readHeaderFromRafSync(RandomAccessFile raf) {
    raf.setPositionSync(0);
    final fileLength = raf.lengthSync();
    final fixedBytes = raf.readSync(kPackHeaderFixedSize);
    final fixed = _planRafRead(
      fixedBytes,
      fileLength,
      raf.path,
      includeToc: true,
    );
    final remaining = fixed.expectedHeaderSize - kPackHeaderFixedSize;
    final payloadBytes = remaining == 0
        ? Uint8List(0)
        : raf.readSync(remaining);
    return _finishHeaderRead(
      fixedBytes,
      payloadBytes,
      fixed,
      fileLength,
      raf.path,
    );
  }

  /// Reads [PackfileHeader] asynchronously from a file.
  static Future<PackfileHeader> readHeaderFromFile(File file) async {
    final raf = await file.open(mode: FileMode.read);
    try {
      return await readHeaderFromRaf(raf);
    } finally {
      await raf.close();
    }
  }

  /// Reads [PackfileHeader] asynchronously from an open [RandomAccessFile].
  static Future<PackfileHeader> readHeaderFromRaf(RandomAccessFile raf) async {
    await raf.setPosition(0);
    final fileLength = await raf.length();
    final fixedBytes = await raf.read(kPackHeaderFixedSize);
    final fixed = _planRafRead(
      fixedBytes,
      fileLength,
      raf.path,
      includeToc: true,
    );
    final remaining = fixed.expectedHeaderSize - kPackHeaderFixedSize;
    final payloadBytes = remaining == 0
        ? Uint8List(0)
        : await raf.read(remaining);
    return _finishHeaderRead(
      fixedBytes,
      payloadBytes,
      fixed,
      fileLength,
      raf.path,
    );
  }

  /// Extracts a chunk payload directly from in-memory [packBytes] and decompresses it.
  static Uint8List extractChunk(
    Uint8List packBytes,
    PackEntry entry, {
    Uint8List? dict,
  }) {
    _checkEntryRange(entry, packBytes.length);
    final compressedSlice = packBytes.sublist(
      entry.offset,
      entry.offset + entry.length,
    );
    return _validateAndDecompressChunk(compressedSlice, entry, dict);
  }

  /// Reads a single chunk synchronously from [RandomAccessFile] and decompresses it.
  static Uint8List readChunkFromRafSync(
    RandomAccessFile raf,
    PackEntry entry, {
    Uint8List? dict,
  }) {
    _checkEntryRange(entry, raf.lengthSync());
    raf.setPositionSync(entry.offset);
    final chunkBytes = raf.readSync(entry.length);
    return _validateAndDecompressChunk(chunkBytes, entry, dict);
  }

  /// Reads a single chunk asynchronously from [RandomAccessFile] and decompresses it.
  static Future<Uint8List> readChunkFromRaf(
    RandomAccessFile raf,
    PackEntry entry, {
    Uint8List? dict,
  }) async {
    _checkEntryRange(entry, await raf.length());
    await raf.setPosition(entry.offset);
    final chunkBytes = await raf.read(entry.length);
    return _validateAndDecompressChunk(chunkBytes, entry, dict);
  }
}
