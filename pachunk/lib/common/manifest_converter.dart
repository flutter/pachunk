import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../manifest_model.dart';
import '../tri_path_dispatcher.dart';
import 'component_filter.dart';
import 'manifest_flatbuffer.dart';
import 'project_profile.dart';
import 'sharded_manifest_codec.dart';

/// Utility to read, write, and convert release manifests between
/// FlatBuffer (.fb, .fb.zst) and JSON (.json) formats.
class ManifestConverter {
  static bool _isStandardZstdFrame(Uint8List bytes) {
    return bytes.length >= 4 &&
        bytes[0] == 0x28 &&
        bytes[1] == 0xB5 &&
        bytes[2] == 0x2F &&
        bytes[3] == 0xFD;
  }

  static bool _isGzip(Uint8List bytes) {
    return bytes.length >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B;
  }

  static bool _isJsonPayload(Uint8List bytes) {
    for (int i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      if (b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D) continue;
      return b == 0x7B; // '{'
    }
    return false;
  }

  /// Loads a [ReleaseManifest] from any supported file format (.fb, .fb.zst, .json, .db).
  static ReleaseManifest load(
    String filePath, {
    ComponentFilter? filter,
    ProjectProfile? profile,
  }) {
    final file = File(filePath);
    if (!file.existsSync()) {
      throw FileSystemException('Manifest file not found', filePath);
    }

    final bytes = file.readAsBytesSync();
    return loadBytes(
      bytes,
      sourcePath: filePath,
      filter: filter,
      profile: profile,
    );
  }

  /// Loads a [ReleaseManifest] directly from [bytes], automatically identifying
  /// whether it is a sharded multi-frame `.fb.zst`, standard `.fb.zst`, `.fb`, or `.json`.
  static ReleaseManifest loadBytes(
    Uint8List bytes, {
    String? sourcePath,
    ComponentFilter? filter,
    ProjectProfile? profile,
  }) {
    if (bytes.isEmpty) {
      throw FormatException(
        'Manifest payload is empty',
        sourcePath ?? '<bytes>',
      );
    }

    if (ShardedManifestCodec.isSkippablePmsiFrame(bytes)) {
      return ShardedManifestCodec.decode(
        bytes,
        filter: filter,
        profile: profile,
      );
    }

    if (_isStandardZstdFrame(bytes)) {
      final decompressed = TriPathDispatcher.decompressZstd(bytes);
      final manifest = ManifestFlatBuffer.deserialize(decompressed);
      return _applyFilterIfPresent(manifest, filter, profile);
    }

    if (_isGzip(bytes)) {
      final decompressed = Uint8List.fromList(gzip.decode(bytes));
      final manifest = ManifestFlatBuffer.deserialize(decompressed);
      return _applyFilterIfPresent(manifest, filter, profile);
    }

    if (_isJsonPayload(bytes)) {
      final manifest = ReleaseManifest.fromJsonString(utf8.decode(bytes));
      return _applyFilterIfPresent(manifest, filter, profile);
    }

    try {
      final manifest = ManifestFlatBuffer.deserialize(bytes);
      return _applyFilterIfPresent(manifest, filter, profile);
    } catch (_) {
      final manifest = ReleaseManifest.fromJsonString(utf8.decode(bytes));
      return _applyFilterIfPresent(manifest, filter, profile);
    }
  }

  static ReleaseManifest _applyFilterIfPresent(
    ReleaseManifest manifest,
    ComponentFilter? filter,
    ProjectProfile? profile,
  ) {
    if (filter == null) return manifest;
    final effProfile = profile ?? ProjectProfile.detectForManifest(manifest);
    return effProfile.clientHooks.normalizeManifestForFilter(manifest, filter);
  }

  /// Saves a [ReleaseManifest] into FlatBuffer (.fb / .fb.zst) or JSON format depending on file extension.
  static void save(
    ReleaseManifest manifest,
    String targetPath, {
    int compressionLevel = 19,
    ProjectProfile? profile,
    bool sharded = true,
  }) {
    final file = File(targetPath);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }

    final lower = targetPath.toLowerCase();
    if (lower.endsWith('.json')) {
      file.writeAsStringSync(manifest.toPrettyJson());
    } else if (lower.endsWith('.fb') || lower.endsWith('.fbs')) {
      file.writeAsBytesSync(ManifestFlatBuffer.serialize(manifest));
    } else if (sharded) {
      final shardedBytes = ShardedManifestCodec.encode(
        manifest,
        compressionLevel: compressionLevel,
        profile: profile,
      );
      file.writeAsBytesSync(shardedBytes);
    } else {
      // Default to legacy monolithic compressed FlatBuffer
      final fbBytes = ManifestFlatBuffer.serialize(manifest);
      file.writeAsBytesSync(
        TriPathDispatcher.compressZstd(fbBytes, level: compressionLevel),
      );
    }
  }

  /// Converts a manifest file directly from [sourcePath] to [targetPath].
  static void convert(
    String sourcePath,
    String targetPath, {
    ProjectProfile? profile,
    bool sharded = true,
  }) {
    final manifest = load(sourcePath, profile: profile);
    save(manifest, targetPath, profile: profile, sharded: sharded);
  }
}
