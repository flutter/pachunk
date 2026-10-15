import 'dart:ffi';
import 'dart:io' as io;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../src/ffi/posix_ffi.dart';
import 'schema.dart';

/// Represents an off-heap native memory buffer allocated via [calloc] or [malloc].
///
/// Off-heap memory resides in native C/OS heap memory outside the Dart GC heap,
/// preventing heap spikes, GC pauses, and heap exhaustion limits when processing
/// multi-hundred-megabyte archives and binaries.
class OffHeapBuffer {
  final Pointer<Uint8> pointer;
  final int length;
  bool _isFreed = false;

  /// Allocates an off-heap buffer of [length] bytes.
  ///
  /// If [zeroMemory] is `true`, memory is zero-initialized via [calloc].
  /// Otherwise, uninitialized native memory is allocated via [malloc].
  OffHeapBuffer(this.length, {bool zeroMemory = true})
    : pointer = length > 0
          ? (zeroMemory ? calloc<Uint8>(length) : malloc<Uint8>(length))
          : nullptr {
    _checkLength(length);
  }

  /// Wraps an existing native [pointer] of [length] bytes.
  OffHeapBuffer.fromPointer(this.pointer, this.length) {
    _checkLength(length);
  }

  /// Creates an [OffHeapBuffer] by reconstructing from a native memory [address]
  /// and [length] bytes.
  factory OffHeapBuffer.fromAddress(int address, int length) {
    _checkLength(length);
    if (address == 0 || length == 0) {
      return OffHeapBuffer.fromPointer(nullptr, 0);
    }
    return OffHeapBuffer.fromPointer(
      Pointer<Uint8>.fromAddress(address),
      length,
    );
  }

  /// Creates an [OffHeapBuffer] by allocating off-heap memory and copying [bytes] into it.
  factory OffHeapBuffer.fromBytes(Uint8List bytes, {bool zeroMemory = false}) {
    if (bytes.isEmpty) {
      return OffHeapBuffer.fromPointer(nullptr, 0);
    }
    final buf = OffHeapBuffer(bytes.length, zeroMemory: zeroMemory);
    buf.asTypedList().setAll(0, bytes);
    return buf;
  }

  /// Creates an [OffHeapBuffer] by reading the entire contents of [file] directly
  /// into native off-heap memory.
  ///
  /// Throws an [io.FileSystemException] if the file shrinks while it is being
  /// read, so callers never observe uninitialized native memory.
  factory OffHeapBuffer.fromFile(io.File file) {
    final length = file.lengthSync();
    if (length <= 0) {
      return OffHeapBuffer.fromPointer(nullptr, 0);
    }
    final raf = file.openSync(mode: io.FileMode.read);
    try {
      return OffHeapBuffer.fromRandomAccessFile(raf, 0, length, file.path);
    } finally {
      raf.closeSync();
    }
  }

  /// Reads exactly [length] bytes starting at [offset] in [raf] into a new
  /// uninitialized off-heap buffer.
  ///
  /// Throws an [io.FileSystemException] (attributed to [path]) on a short read
  /// after freeing the partially filled buffer.
  factory OffHeapBuffer.fromRandomAccessFile(
    io.RandomAccessFile raf,
    int offset,
    int length, [
    String? path,
  ]) {
    final buf = OffHeapBuffer(length, zeroMemory: false);
    try {
      raf.setPositionSync(offset);
      final view = buf.asTypedList();
      int bytesRead = 0;
      while (bytesRead < length) {
        final count = raf.readIntoSync(view, bytesRead, length);
        if (count <= 0) break;
        bytesRead += count;
      }
      if (bytesRead != length) {
        throw io.FileSystemException(
          'Short read in OffHeapBuffer.fromFile: expected $length bytes, '
          'got $bytesRead',
          path ?? raf.path,
        );
      }
      return buf;
    } catch (_) {
      buf.free();
      rethrow;
    }
  }

  /// Throws an [ArgumentError] if [length] is negative.
  static void _checkLength(int length) {
    if (length < 0) {
      throw ArgumentError.value(
        length,
        'length',
        'Buffer length must be non-negative',
      );
    }
  }

  /// The raw 64-bit/pointer integer address in process virtual memory.
  int get address => pointer.address;

  /// Returns a zero-copy [Uint8List] view over the off-heap native memory.
  Uint8List asTypedList() {
    if (_isFreed) throw StateError('OffHeapBuffer has already been freed');
    if (length == 0 || pointer == nullptr) return Uint8List(0);
    return pointer.asTypedList(length);
  }

  /// Whether this buffer has been freed.
  bool get isFreed => _isFreed;

  /// Frees the underlying off-heap memory buffer.
  void free() {
    if (_isFreed) return;
    _isFreed = true;
    if (pointer != nullptr) {
      malloc.free(pointer);
    }
  }

  /// Frees the `package:ffi` [malloc]-allocated native memory at [address]
  /// without wrapping it in a Dart-heap [OffHeapBuffer]. A zero [address] is
  /// a no-op.
  static void freeAddress(int address) {
    if (address != 0) malloc.free(Pointer<Uint8>.fromAddress(address));
  }
}

/// Represents a zero-copy pointer slice to native memory for a CAS chunk.
class OffHeapChunkRef {
  final int address;
  final int length;

  /// Whether [address] is the start of its own `package:ffi` `malloc`
  /// allocation that [free] may release.
  ///
  /// This is `false` for interior slices of a shared slab (such as the refs
  /// created by [OffHeapChunkTable.fromMap]); calling [free] on such a ref is
  /// a no-op, because passing an interior pointer to `free()` corrupts the
  /// native heap.
  final bool isStandaloneAllocation;

  const OffHeapChunkRef(
    this.address,
    this.length, {
    this.isStandaloneAllocation = true,
  });

  Uint8List asTypedList() {
    if (address == 0 || length == 0) return Uint8List(0);
    return Pointer<Uint8>.fromAddress(address).asTypedList(length);
  }

  /// Frees the native allocation at [address] if this ref owns a standalone
  /// allocation; otherwise does nothing.
  void free() {
    if (isStandaloneAllocation) OffHeapBuffer.freeAddress(address);
  }
}

/// Indexes off-heap chunk pointers in place and packs any remaining Dart-heap
/// [Uint8List] chunks into a shared native memory slab to eliminate inter-isolate
/// deep copies across SendPort messages.
class OffHeapChunkTable {
  final OffHeapBuffer buffer;
  final Map<String, OffHeapChunkRef> chunkMap;
  final Map<int, int> _ownedAddressSizes;
  int _currentAllocatedBytes;
  int _bytesFreedSinceLastTrim = 0;

  int get currentAllocatedBytes => _currentAllocatedBytes;
  int get slabLength => buffer.length;
  int get ownedChunkCount => _ownedAddressSizes.length;
  Map<String, OffHeapChunkRef> get offsets => chunkMap;

  OffHeapChunkTable._(
    this.buffer,
    this.chunkMap,
    this._ownedAddressSizes,
    this._currentAllocatedBytes,
  );

  factory OffHeapChunkTable.fromOffHeapMap(
    Map<String, OffHeapChunkRef> offHeapChunks, {
    bool evictFromSourceMap = false,
    Set<String>? retainKeys,
  }) => OffHeapChunkTable.fromMap(
    null,
    offHeapChunks: offHeapChunks,
    evictFromSourceMap: evictFromSourceMap,
    retainKeys: retainKeys,
  );

  /// Builds a table indexing [offHeapChunks] in place and packing
  /// [memoryChunks] not already present into a single native slab.
  ///
  /// When [evictFromSourceMap] is `true`, entries whose keys are not in
  /// [retainKeys] are removed from both source maps and the table takes
  /// ownership of their native allocations. Duplicate (non-canonical) native
  /// buffers for the same hash are freed immediately. Source maps are only
  /// mutated after the slab has been allocated, so an allocation failure
  /// leaves the caller's maps (and ownership) untouched.
  factory OffHeapChunkTable.fromMap(
    Map<String, Uint8List>? memoryChunks, {
    Map<String, OffHeapChunkRef>? offHeapChunks,
    bool evictFromSourceMap = false,
    Set<String>? retainKeys,
  }) {
    final builder = _ChunkTableBuilder(retainKeys);
    if (offHeapChunks != null) {
      builder.indexOffHeapEntries(offHeapChunks, evict: evictFromSourceMap);
    }
    final slab = builder.packDartChunksToSlab(
      builder.collectUniqueDartChunks(memoryChunks),
    );
    if (evictFromSourceMap) {
      builder.evictOffHeapSource(offHeapChunks);
      builder.evictMemorySource(memoryChunks);
    }
    return OffHeapChunkTable._(
      slab,
      builder.map,
      builder.ownedAddressSizes,
      slab.length + builder.totalReferencedBytes,
    );
  }

  /// Releases an individual owned off-heap chunk buffer as soon as its last consumer finishes.
  void releaseChunkAddress(int address) {
    if (address == 0) return;
    final len = _ownedAddressSizes.remove(address);
    if (len == null) return;
    _currentAllocatedBytes = math.max(0, _currentAllocatedBytes - len);
    OffHeapBuffer.freeAddress(address);
    _bytesFreedSinceLastTrim += len;
    if (_bytesFreedSinceLastTrim >= 64 * 1024 * 1024) {
      _bytesFreedSinceLastTrim = 0;
      PosixFfi.trimNativeHeap(0);
    }
  }

  void free() {
    buffer.free();
    _ownedAddressSizes.keys.forEach(OffHeapBuffer.freeAddress);
    _ownedAddressSizes.clear();
    _currentAllocatedBytes = 0;
    _bytesFreedSinceLastTrim = 0;
    PosixFfi.trimNativeHeap(0);
  }
}

/// Accumulates the state of [OffHeapChunkTable.fromMap] so each phase stays a
/// small, single-purpose step.
class _ChunkTableBuilder {
  _ChunkTableBuilder(this.retainKeys)
    : cleanRetain = retainKeys?.map(cleanHashPrefix).toSet() ?? const {};

  final Set<String>? retainKeys;
  final Set<String> cleanRetain;
  final map = <String, OffHeapChunkRef>{};
  final ownedAddressSizes = <int, int>{};
  final referencedAddressSizes = <int, int>{};
  final retainedAddresses = <int>{};

  /// Distinct native buffers that duplicate an already-indexed hash. They are
  /// never referenced by the table and are freed on eviction.
  final aliasAddresses = <int>{};

  int get totalReferencedBytes =>
      referencedAddressSizes.values.fold(0, (sum, len) => sum + len);

  bool isKeyRetained(String key) =>
      cleanRetain.contains(cleanHashPrefix(key)) ||
      (retainKeys?.contains(key) ?? false);

  /// Registers [ref] under [key] and every canonical prefix form of [clean].
  void registerRef(String key, String clean, OffHeapChunkRef ref) {
    map[key] = ref;
    map[clean] = ref;
    map['xxh128:$clean'] = ref;
    map['xxh3:$clean'] = ref;
    map['sha256:$clean'] = ref;
  }

  void indexOffHeapEntries(
    Map<String, OffHeapChunkRef> chunks, {
    required bool evict,
  }) {
    for (final MapEntry(:key, value: ref) in chunks.entries) {
      if (ref.address == 0 && ref.length > 0) continue;
      final clean = cleanHashPrefix(key);
      final canonical = _canonicalFor(clean, ref);
      registerRef(key, clean, canonical);
      if (canonical.address != 0) {
        referencedAddressSizes[canonical.address] = canonical.length;
      }
      if (isKeyRetained(key)) {
        _retain(ref);
        _retain(canonical);
      } else if (evict) {
        _own(ref, canonical);
      }
    }
    retainedAddresses.forEach(ownedAddressSizes.remove);
    aliasAddresses.removeAll(retainedAddresses);
  }

  OffHeapChunkRef _canonicalFor(String clean, OffHeapChunkRef ref) {
    final existing = map[clean];
    final usable =
        existing != null && (existing.address != 0 || existing.length == 0);
    return usable ? existing : ref;
  }

  void _retain(OffHeapChunkRef ref) {
    if (ref.address != 0) retainedAddresses.add(ref.address);
  }

  void _own(OffHeapChunkRef ref, OffHeapChunkRef canonical) {
    if (canonical.address != 0) {
      ownedAddressSizes[canonical.address] = canonical.length;
    }
    if (ref.address != 0 && ref.address != canonical.address) {
      aliasAddresses.add(ref.address);
    }
  }

  /// Returns the Dart-heap chunks (keyed by clean hash) not already indexed.
  Map<String, Uint8List> collectUniqueDartChunks(
    Map<String, Uint8List>? memoryChunks,
  ) {
    final unique = <String, Uint8List>{};
    if (memoryChunks == null) return unique;
    for (final MapEntry(:key, :value) in memoryChunks.entries) {
      final clean = cleanHashPrefix(key);
      if (!map.containsKey(clean)) unique.putIfAbsent(clean, () => value);
    }
    return unique;
  }

  /// Copies [unique] chunks into one native slab and indexes slab-interior
  /// refs (which must never be passed to `free()`).
  OffHeapBuffer packDartChunksToSlab(Map<String, Uint8List> unique) {
    final totalBytes = unique.values.fold(0, (sum, b) => sum + b.length);
    final slab = OffHeapBuffer(totalBytes, zeroMemory: false);
    final view = slab.asTypedList();
    var offset = 0;
    for (final MapEntry(key: clean, value: bytes) in unique.entries) {
      final ref = bytes.isEmpty
          ? const OffHeapChunkRef(0, 0)
          : OffHeapChunkRef(
              slab.address + offset,
              bytes.length,
              isStandaloneAllocation: false,
            );
      view.setAll(offset, bytes);
      registerRef(clean, clean, ref);
      offset += bytes.length;
    }
    return slab;
  }

  /// Removes non-retained entries from [chunks] (ownership moved to the
  /// table) and frees duplicate alias buffers nobody references any more.
  void evictOffHeapSource(Map<String, OffHeapChunkRef>? chunks) {
    chunks?.removeWhere(
      (key, ref) =>
          !isKeyRetained(key) && !retainedAddresses.contains(ref.address),
    );
    final orphans = aliasAddresses.where(
      (addr) =>
          !referencedAddressSizes.containsKey(addr) &&
          !ownedAddressSizes.containsKey(addr),
    );
    orphans.forEach(OffHeapBuffer.freeAddress);
    aliasAddresses.clear();
  }

  void evictMemorySource(Map<String, Uint8List>? memoryChunks) {
    memoryChunks?.removeWhere((key, _) => !isKeyRetained(key));
  }
}
