import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../manifest_model.dart';
import '../tri_path_dispatcher.dart';
import 'manifest_flatbuffer.dart';

/// Utility to read, write, and convert release manifests between
/// FlatBuffer (.fb, .fb.zst) and JSON (.json) formats.
class ManifestConverter {
  static bool _isCompressedManifest(Uint8List bytes) {
    final isZstd =
        bytes.length >= 4 &&
        bytes[0] == 0x28 &&
        bytes[1] == 0xB5 &&
        bytes[2] == 0x2F &&
        bytes[3] == 0xFD;
    final isGzip = bytes.length >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B;
    return isZstd || isGzip;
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
  static ReleaseManifest load(String filePath) {
    final file = File(filePath);
    if (!file.existsSync()) {
      throw FileSystemException('Manifest file not found', filePath);
    }

    final bytes = file.readAsBytesSync();
    if (bytes.isEmpty) {
      throw FormatException('Manifest file is empty', filePath);
    }

    if (_isCompressedManifest(bytes)) {
      final decompressed = TriPathDispatcher.decompressZstd(bytes);
      return ManifestFlatBuffer.deserialize(decompressed);
    }

    if (_isJsonPayload(bytes)) {
      return ReleaseManifest.fromJsonString(utf8.decode(bytes));
    }

    try {
      return ManifestFlatBuffer.deserialize(bytes);
    } catch (_) {
      return ReleaseManifest.fromJsonString(utf8.decode(bytes));
    }
  }

  /// Saves a [ReleaseManifest] into FlatBuffer (.fb / .fb.zst) or JSON format depending on file extension.
  static void save(ReleaseManifest manifest, String targetPath) {
    final file = File(targetPath);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }

    final lower = targetPath.toLowerCase();
    if (lower.endsWith('.json')) {
      file.writeAsStringSync(manifest.toPrettyJson());
    } else if (lower.endsWith('.fb') || lower.endsWith('.fbs')) {
      file.writeAsBytesSync(ManifestFlatBuffer.serialize(manifest));
    } else {
      // Default to compressed FlatBuffer (.fb.zst, .zst, or other/legacy extensions)
      final fbBytes = ManifestFlatBuffer.serialize(manifest);
      file.writeAsBytesSync(TriPathDispatcher.compressZstd(fbBytes));
    }
  }

  /// Converts a manifest file directly from [sourcePath] to [targetPath].
  static void convert(String sourcePath, String targetPath) {
    final manifest = load(sourcePath);
    save(manifest, targetPath);
  }
}
