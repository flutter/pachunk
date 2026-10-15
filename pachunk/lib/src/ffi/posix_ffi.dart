import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _ChmodNative = Int32 Function(Pointer<Utf8> path, Uint32 mode);
typedef _ChmodDart = int Function(Pointer<Utf8> path, int mode);
typedef _MallocTrimNative = Int32 Function(IntPtr pad);
typedef LinuxMallocTrimFn = int Function(int pad);
typedef _MallocZonePressureReliefNative = IntPtr Function(
  Pointer<Void> zone,
  IntPtr goal,
);
typedef MacosPressureReliefFn = int Function(Pointer<Void> zone, int goal);
typedef _HeapMinNative = Int32 Function();
typedef WindowsHeapMinFn = int Function();
typedef _GetProcessHeapNative = Pointer<Void> Function();
typedef WindowsGetProcessHeapFn = Pointer<Void> Function();
typedef _HeapCompactNative = IntPtr Function(
  Pointer<Void> hHeap,
  Uint32 dwFlags,
);
typedef WindowsHeapCompactFn = int Function(Pointer<Void> hHeap, int dwFlags);

/// Direct in-process POSIX filesystem and cross-platform native allocator operations via dart:ffi.
///
/// Eliminates subprocess fork/execve overhead for chmod operations and reclaims
/// freed off-heap C arenas across Linux (`glibc`), macOS (`libmalloc`), and Windows (CRT / Win32 Heap).
class PosixFfi {
  static final _ChmodDart? _chmod = () {
    if (Platform.isWindows) return null;
    try {
      final lib = DynamicLibrary.process();
      return lib.lookupFunction<_ChmodNative, _ChmodDart>('chmod');
    } catch (_) {
      return null;
    }
  }();

  static final LinuxMallocTrimFn? _mallocTrim = () {
    if (!Platform.isLinux) return null;
    return lookupLinuxMallocTrim();
  }();

  static final MacosPressureReliefFn? _mallocZonePressureRelief = () {
    if (!Platform.isMacOS) return null;
    return lookupMacosPressureRelief();
  }();

  static final WindowsHeapMinFn? _heapMin = () {
    if (!Platform.isWindows) return null;
    for (final dll in const ['ucrtbase.dll', 'msvcrt.dll']) {
      try {
        final lib = DynamicLibrary.open(dll);
        return lib.lookupFunction<_HeapMinNative, WindowsHeapMinFn>('_heapmin');
      } catch (_) {}
    }
    return null;
  }();

  static final WindowsGetProcessHeapFn? _getProcessHeap = () {
    if (!Platform.isWindows) return null;
    try {
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      return kernel32
          .lookupFunction<_GetProcessHeapNative, WindowsGetProcessHeapFn>(
            'GetProcessHeap',
          );
    } catch (_) {
      return null;
    }
  }();

  static final WindowsHeapCompactFn? _heapCompact = () {
    if (!Platform.isWindows) return null;
    try {
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      return kernel32.lookupFunction<_HeapCompactNative, WindowsHeapCompactFn>(
        'HeapCompact',
      );
    } catch (_) {
      return null;
    }
  }();

  /// Resolves `malloc_trim` from the current process, returning `null` if unavailable (e.g. `musl` libc).
  static LinuxMallocTrimFn? lookupLinuxMallocTrim({
    LinuxMallocTrimFn Function()? lookup,
  }) {
    try {
      if (lookup != null) return lookup();
      final lib = DynamicLibrary.process();
      return lib.lookupFunction<_MallocTrimNative, LinuxMallocTrimFn>(
        'malloc_trim',
      );
    } catch (_) {
      return null;
    }
  }

  /// Resolves `malloc_zone_pressure_relief` from the current process on macOS (`libmalloc`).
  static MacosPressureReliefFn? lookupMacosPressureRelief({
    MacosPressureReliefFn Function()? lookup,
  }) {
    try {
      if (lookup != null) return lookup();
      final lib = DynamicLibrary.process();
      return lib.lookupFunction<
        _MallocZonePressureReliefNative,
        MacosPressureReliefFn
      >('malloc_zone_pressure_relief');
    } catch (_) {
      return null;
    }
  }

  /// Direct in-process POSIX chmod(2) via DynamicLibrary.process().
  ///
  /// Returns 0 on success (and unconditionally on Windows, where POSIX modes
  /// do not apply), or -1 on error, when `chmod` cannot be resolved, or when
  /// [path] contains an embedded NUL byte (which would silently truncate the
  /// C string and target a different file).
  static int chmod(String path, int mode) {
    final chmodFn = _chmod;
    if (chmodFn == null) return Platform.isWindows ? 0 : -1;
    if (path.contains('\x00')) return -1;
    final cPath = path.toNativeUtf8();
    try {
      return chmodFn(cPath, mode);
    } catch (_) {
      return -1;
    } finally {
      calloc.free(cPath);
    }
  }

  /// Platform-parameterized native heap trim helper exposed for deterministic unit testing.
  ///
  /// - `linux`: invokes `malloc_trim(pad)` (`glibc`), returning `false` on `musl` where the symbol is absent.
  /// - `macos`: invokes `malloc_zone_pressure_relief(nullptr, pad)` (`libmalloc`).
  /// - `windows`: invokes `_heapmin()` (`ucrtbase.dll` / `msvcrt.dll`) and `HeapCompact(GetProcessHeap(), 0)` (`kernel32.dll`).
  ///
  /// On Linux and macOS, returns `true` when the trim routine was resolved and
  /// ran without throwing (both report "bytes released" rather than an error
  /// status, so their result carries no failure signal).
  static bool trimNativeHeapForOs(
    String operatingSystem, {
    int pad = 0,
    LinuxMallocTrimFn? linuxMallocTrim,
    LinuxMallocTrimFn Function()? linuxLookup,
    MacosPressureReliefFn? macosPressureRelief,
    MacosPressureReliefFn Function()? macosLookup,
    WindowsHeapMinFn? windowsHeapMin,
    WindowsGetProcessHeapFn? windowsGetProcessHeap,
    WindowsHeapCompactFn? windowsHeapCompact,
  }) {
    final normalizedPad = pad < 0 ? 0 : pad;
    return switch (operatingSystem) {
      'linux' => _trimLinux(
        linuxMallocTrim ??
            (linuxLookup == null
                ? null
                : lookupLinuxMallocTrim(lookup: linuxLookup)),
        normalizedPad,
      ),
      'macos' => _trimMacos(
        macosPressureRelief ??
            (macosLookup == null
                ? null
                : lookupMacosPressureRelief(lookup: macosLookup)),
        normalizedPad,
      ),
      'windows' => _trimWindows(
        windowsHeapMin,
        windowsGetProcessHeap,
        windowsHeapCompact,
      ),
      _ => false,
    };
  }

  /// Runs [action], returning `false` if it throws.
  static bool _runGuarded(bool Function() action) {
    try {
      return action();
    } catch (_) {
      return false;
    }
  }

  static bool _trimLinux(LinuxMallocTrimFn? mallocTrim, int pad) {
    if (mallocTrim == null) return false;
    return _runGuarded(() {
      mallocTrim(pad);
      return true;
    });
  }

  static bool _trimMacos(MacosPressureReliefFn? pressureRelief, int pad) {
    if (pressureRelief == null) return false;
    return _runGuarded(() {
      pressureRelief(nullptr, pad);
      return true;
    });
  }

  /// Returns `true` if `_heapmin` succeeded or `HeapCompact` reported a
  /// non-zero largest free block.
  static bool _trimWindows(
    WindowsHeapMinFn? heapMin,
    WindowsGetProcessHeapFn? getProcessHeap,
    WindowsHeapCompactFn? heapCompact,
  ) {
    final heapMinOk = heapMin != null && _runGuarded(() => heapMin() == 0);
    final compactOk =
        getProcessHeap != null &&
        heapCompact != null &&
        _runGuarded(() {
          final hHeap = getProcessHeap();
          return hHeap != nullptr && heapCompact(hHeap, 0) > 0;
        });
    return heapMinOk || compactOk;
  }

  /// Releases free native off-heap allocator pages back to the OS kernel across Linux, macOS, and Windows.
  static bool trimNativeHeap([int pad = 0]) {
    return trimNativeHeapForOs(
      Platform.operatingSystem,
      pad: pad,
      linuxMallocTrim: _mallocTrim,
      macosPressureRelief: _mallocZonePressureRelief,
      windowsHeapMin: _heapMin,
      windowsGetProcessHeap: _getProcessHeap,
      windowsHeapCompact: _heapCompact,
    );
  }

  /// Releases free memory from native malloc arenas back to the OS kernel across Linux, macOS, and Windows.
  static int mallocTrim([int pad = 0]) {
    if (Platform.isLinux) {
      if (_mallocTrim == null) return 0;
      try {
        return _mallocTrim!(pad < 0 ? 0 : pad);
      } catch (_) {
        return 0;
      }
    }
    return trimNativeHeap(pad) ? 1 : 0;
  }
}
