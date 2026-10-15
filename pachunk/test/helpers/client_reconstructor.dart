import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/ffi/posix_ffi.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';
import 'package:pachunk/zucchini_process.dart';

class ReconstructionResult {
  final bool success;
  final String path;
  final int bytesWritten;
  final String? errorMessage;

  ReconstructionResult({
    required this.success,
    required this.path,
    required this.bytesWritten,
    this.errorMessage,
  });
}

class ClientReconstructor {
  final CasPool casPool;
  final Directory? blobDir;
  final Directory? refsDir;

  ClientReconstructor({required this.casPool, this.blobDir, this.refsDir});

  static String computeSha256(Uint8List bytes) {
    return 'sha256:${sha256.convert(bytes).toString()}';
  }

  static bool verifyHashMatch(Uint8List bytes, String expectedHash) {
    if (expectedHash.isEmpty) return true;
    final cleanExpected = cleanHashPrefix(expectedHash);
    if (expectedHash.startsWith('xxh128:') ||
        expectedHash.startsWith('xxh3:') ||
        (expectedHash.length == 32 && !expectedHash.startsWith('sha256:'))) {
      final actualHex = xxh3_128(bytes).toHex();
      return actualHex == cleanExpected;
    }
    final actual = computeSha256(bytes);
    return actual == expectedHash || cleanHashPrefix(actual) == cleanExpected;
  }

  Uint8List _readVerifiedChunks(
    List<ManifestChunk> chunks,
    String artifactPath, {
    String label = 'chunk',
  }) {
    final builder = BytesBuilder(copy: false);
    for (final chunkDef in chunks) {
      final chunkBytes = casPool.getChunk(chunkDef.hash);
      if (chunkBytes == null) {
        throw StateError(
          'Missing $label ${chunkDef.hash} in CAS pool for $artifactPath',
        );
      }
      if (!verifyHashMatch(chunkBytes, chunkDef.hash)) {
        throw StateError(
          'Chunk hash mismatch ($label) on $artifactPath: expected ${chunkDef.hash}',
        );
      }
      builder.add(chunkBytes);
    }
    return builder.takeBytes();
  }

  static Uint8List? _readFallbackFromDir(
    Directory? baseDir,
    String artifactPath,
    String suffix,
  ) {
    if (baseDir == null) return null;
    final safeRel = sanitizeRelativePath(baseDir.path, '$artifactPath$suffix');
    final directFile = File(safeRel);
    if (directFile.existsSync()) {
      return directFile.readAsBytesSync();
    }
    final baseName = p.basename(artifactPath);
    if (baseName.isNotEmpty && baseName != '.' && baseName != '..') {
      final safeBase = sanitizeRelativePath(baseDir.path, '$baseName$suffix');
      final baseFile = File(safeBase);
      if (baseFile.existsSync()) {
        return baseFile.readAsBytesSync();
      }
    }
    return null;
  }

  Uint8List? _loadCasOrDirFile({
    required String? hash,
    required Directory? fallbackDir,
    required String artifactPath,
    required String suffix,
  }) {
    if (hash != null && hash.isNotEmpty) {
      final fromCas = casPool.getByHash(hash);
      if (fromCas != null) return fromCas;
    }
    return _readFallbackFromDir(fallbackDir, artifactPath, suffix);
  }

  static List<ManifestArtifact> _childrenOfArchive(
    ReleaseManifest fullManifest,
    String archivePath,
  ) {
    return fullManifest.artifacts
        .where(
          (a) =>
              isArchivePath(a.path) &&
              decodeArchivePath(a.path).archivePath == archivePath,
        )
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
  }

  Uint8List _assembleArchive(
    ManifestArtifact artifact,
    ReleaseManifest? fullManifest,
    bool allowArchiveSizeMismatch,
  ) {
    if (fullManifest == null) {
      throw StateError(
        'Cannot reconstruct archive ${artifact.path} without fullManifest',
      );
    }
    final childArtifacts = _childrenOfArchive(fullManifest, artifact.path);
    final entries = <ArchiveEntry>[];
    for (final child in childArtifacts) {
      final childBytes = assembleArtifactBytes(
        artifact: child,
        fullManifest: fullManifest,
        allowArchiveSizeMismatch: allowArchiveSizeMismatch,
      );
      final decoded = decodeArchivePath(child.path);
      final safeInternalName = sanitizeArchiveEntryName(decoded.internalPath);
      if (safeInternalName == null) {
        throw ArgumentError.value(
          decoded.internalPath,
          'child.path',
          'Unsafe archive member path in ${artifact.path}',
        );
      }
      entries.add(
        ArchiveEntry(
          name: safeInternalName,
          data: childBytes,
          mode: child.mode ?? ArchiveEntry.kDefaultPosixMode,
        ),
      );
    }

    final archiveBytes = ArchiveUtil.createDeterministicZip(entries);
    _verifyPayload(
      archiveBytes,
      artifact,
      fullManifest: fullManifest,
      allowArchiveSizeMismatch: allowArchiveSizeMismatch,
    );
    return archiveBytes;
  }

  Uint8List? _resolveRawRefsBytes(
    ManifestArtifact artifact,
    NormalizationMetadata norm,
  ) {
    final refsChunks = norm.refsChunks;
    if (refsChunks != null && refsChunks.isNotEmpty) {
      return _readVerifiedChunks(
        refsChunks,
        artifact.path,
        label: 'B_refs chunk',
      );
    }

    final compressedRefs = _loadCasOrDirFile(
      hash: norm.refsHash,
      fallbackDir: refsDir,
      artifactPath: artifact.path,
      suffix: '.refs.zstd',
    );
    if (compressedRefs == null) {
      if (norm.refsHash.isEmpty) return null;
      throw StateError(
        'Reference metadata (${norm.refsHash}) not found in CAS pool for ${artifact.path}',
      );
    }
    if (norm.refsHash.isNotEmpty &&
        !verifyHashMatch(compressedRefs, norm.refsHash)) {
      throw StateError(
        'Refs hash mismatch on ${artifact.path}: expected ${norm.refsHash}',
      );
    }
    return TriPathDispatcher.decompressZstd(compressedRefs);
  }

  Uint8List _assembleNormalizedCdc(ManifestArtifact artifact) {
    final chunks = artifact.chunks;
    if (chunks == null || chunks.isEmpty) {
      throw StateError(
        'Missing chunk definitions for normalized_cdc artifact ${artifact.path}',
      );
    }
    final norm = artifact.normalization;
    if (norm == null) {
      throw StateError('Missing normalization metadata for ${artifact.path}');
    }

    final skeletonBytes = _readVerifiedChunks(chunks, artifact.path);
    if (norm.skeletonHash.isNotEmpty) {
      final actualSkelHash = computeSha256(skeletonBytes);
      if (actualSkelHash != norm.skeletonHash) {
        throw StateError(
          'Skeleton hash mismatch on ${artifact.path}: expected ${norm.skeletonHash}, got $actualSkelHash',
        );
      }
    }

    final rawRefs = _resolveRawRefsBytes(artifact, norm);
    if (rawRefs == null || rawRefs.isEmpty) {
      _verifyPayload(skeletonBytes, artifact);
      return skeletonBytes;
    }

    final mergeResult = ZucchiniRunner.mergeBytes(skeletonBytes, rawRefs);
    if (!mergeResult.success || mergeResult.outputBytes == null) {
      throw StateError(
        'zucchini merge failed on ${artifact.path}: ${mergeResult.errorMessage}',
      );
    }

    final targetBytes = mergeResult.outputBytes!;
    _verifyPayload(targetBytes, artifact);
    return targetBytes;
  }

  Uint8List _assembleCdc(ManifestArtifact artifact) {
    final chunks = artifact.chunks;
    if (chunks == null) {
      if (artifact.finalSize == 0) {
        final empty = Uint8List(0);
        _verifyPayload(empty, artifact);
        return empty;
      }
      throw StateError('Missing chunks for cdc artifact ${artifact.path}');
    }
    final targetBytes = _readVerifiedChunks(chunks, artifact.path);
    _verifyPayload(targetBytes, artifact);
    return targetBytes;
  }

  Uint8List _assembleBlob(ManifestArtifact artifact) {
    final expectedBlobHash = artifact.blob?.blobHash;
    final compressedBlob = _loadCasOrDirFile(
      hash: expectedBlobHash,
      fallbackDir: blobDir,
      artifactPath: artifact.path,
      suffix: '.zstd',
    );
    if (compressedBlob == null) {
      throw StateError(
        'Blob ($expectedBlobHash) not found in CAS pool for ${artifact.path}',
      );
    }
    if (expectedBlobHash != null &&
        expectedBlobHash.isNotEmpty &&
        !verifyHashMatch(compressedBlob, expectedBlobHash)) {
      throw StateError(
        'Blob hash mismatch on ${artifact.path}: expected $expectedBlobHash',
      );
    }

    final targetBytes = TriPathDispatcher.decompressZstd(compressedBlob);
    _verifyPayload(targetBytes, artifact);
    return targetBytes;
  }

  /// Assembles the bit-exact payload bytes for an artifact according to its routing_type.
  Uint8List assembleArtifactBytes({
    required ManifestArtifact artifact,
    ReleaseManifest? fullManifest,
    bool allowArchiveSizeMismatch = false,
  }) {
    return switch (artifact.route) {
      RoutingType.archive => _assembleArchive(
        artifact,
        fullManifest,
        allowArchiveSizeMismatch,
      ),
      RoutingType.normalizedCdc => _assembleNormalizedCdc(artifact),
      RoutingType.cdc => _assembleCdc(artifact),
      RoutingType.blob => _assembleBlob(artifact),
      RoutingType.dir || RoutingType.symlink => throw StateError(
        'Unknown routing type: ${artifact.routingType}',
      ),
    };
  }

  void _verifyArchiveMembers(
    Uint8List bytes,
    ManifestArtifact artifact,
    ReleaseManifest fullManifest,
  ) {
    final childArtifacts = _childrenOfArchive(fullManifest, artifact.path);
    if (childArtifacts.isEmpty) return;

    final unrolled = ArchiveUtil.unrollArchive(bytes);
    final entryMap = {for (final e in unrolled) e.name: e};
    for (final child in childArtifacts) {
      final rawInternal = decodeArchivePath(child.path).internalPath;
      final internalName = sanitizeArchiveEntryName(rawInternal) ?? rawInternal;
      final entry = entryMap[internalName];
      if (entry == null) {
        throw StateError(
          'Archive ${artifact.path} is missing expected member $internalName',
        );
      }
      if (entry.data.length != child.finalSize) {
        throw StateError(
          'Member size mismatch in ${artifact.path} for $internalName: expected ${child.finalSize}, got ${entry.data.length}',
        );
      }
      final entryHash = computeSha256(entry.data);
      if (entryHash != child.finalHash) {
        throw StateError(
          'Member hash mismatch in ${artifact.path} for $internalName: expected ${child.finalHash}, got $entryHash',
        );
      }
    }
  }

  void _verifyPayload(
    Uint8List bytes,
    ManifestArtifact artifact, {
    ReleaseManifest? fullManifest,
    bool allowArchiveSizeMismatch = false,
  }) {
    if (artifact.route == RoutingType.archive && allowArchiveSizeMismatch) {
      if (fullManifest != null) {
        _verifyArchiveMembers(bytes, artifact, fullManifest);
      }
      return;
    }

    if (bytes.length != artifact.finalSize) {
      throw StateError(
        'Size mismatch on ${artifact.path}: expected ${artifact.finalSize}, got ${bytes.length}',
      );
    }
    final actualHash = computeSha256(bytes);
    if (actualHash != artifact.finalHash) {
      throw StateError(
        'Hash mismatch on ${artifact.path}: expected ${artifact.finalHash}, got $actualHash',
      );
    }
  }

  static void _chmodIfApplicable(String path, int? mode) {
    if (mode != null && !Platform.isWindows) {
      try {
        PosixFfi.chmod(path, mode & 0x1FF);
      } catch (_) {}
    }
  }

  static ReconstructionResult _reconstructDirectory(
    ManifestArtifact artifact,
    Directory outputBaseDir,
  ) {
    final safeDirPath = sanitizeRelativePath(outputBaseDir.path, artifact.path);
    final destinationDir = Directory(safeDirPath);
    if (!destinationDir.existsSync()) {
      destinationDir.createSync(recursive: true);
    }
    _chmodIfApplicable(destinationDir.path, artifact.mode);
    return ReconstructionResult(
      success: true,
      path: artifact.path,
      bytesWritten: 0,
    );
  }

  static void _removeExistingLinkOrFile(String destPath) {
    if (FileSystemEntity.isLinkSync(destPath)) {
      try {
        Link(destPath).deleteSync();
      } catch (_) {}
    } else if (FileSystemEntity.isDirectorySync(destPath)) {
      throw StateError(
        'Cannot replace existing directory with symlink at $destPath',
      );
    } else if (FileSystemEntity.isFileSync(destPath)) {
      try {
        File(destPath).deleteSync();
      } catch (_) {}
    }
  }

  static ReconstructionResult _reconstructSymlink(
    ManifestArtifact artifact,
    Directory outputBaseDir,
  ) {
    final linkTarget = resolveSymlinkTarget(
      path: artifact.path,
      finalHash: artifact.finalHash,
      blobHash: artifact.blob?.blobHash,
    );
    final destPath = sanitizeRelativePath(
      outputBaseDir.path,
      artifact.path,
      symlinkTarget: linkTarget,
    );
    final destinationLink = Link(destPath);
    if (!destinationLink.parent.existsSync()) {
      destinationLink.parent.createSync(recursive: true);
    }
    _removeExistingLinkOrFile(destPath);
    destinationLink.createSync(linkTarget);
    return ReconstructionResult(
      success: true,
      path: artifact.path,
      bytesWritten: linkTarget.length,
    );
  }

  ReconstructionResult _reconstructRegularFile(
    ManifestArtifact artifact,
    Directory outputBaseDir,
    ReleaseManifest? fullManifest,
    bool allowArchiveSizeMismatch,
  ) {
    final safeFilePath = sanitizeRelativePath(
      outputBaseDir.path,
      artifact.path,
    );
    final destinationFile = File(safeFilePath);
    if (!destinationFile.parent.existsSync()) {
      destinationFile.parent.createSync(recursive: true);
    }

    final targetBytes = assembleArtifactBytes(
      artifact: artifact,
      fullManifest: fullManifest,
      allowArchiveSizeMismatch: allowArchiveSizeMismatch,
    );

    final tmpFile = File(
      '${destinationFile.path}.tmp_${DateTime.now().microsecondsSinceEpoch}',
    );
    tmpFile.writeAsBytesSync(targetBytes);
    atomicRenameWithTombstone(tmpFile, destinationFile);
    _chmodIfApplicable(destinationFile.path, artifact.mode);

    return ReconstructionResult(
      success: true,
      path: artifact.path,
      bytesWritten: targetBytes.length,
    );
  }

  /// Reconstructs a single artifact from the manifest and writes it to the destination file.
  Future<ReconstructionResult> reconstructArtifact({
    required ManifestArtifact artifact,
    required Directory outputBaseDir,
    ReleaseManifest? fullManifest,
    bool allowArchiveSizeMismatch = false,
  }) async {
    if (isArchivePath(artifact.path)) {
      return ReconstructionResult(
        success: true,
        path: artifact.path,
        bytesWritten: 0,
      );
    }

    try {
      return switch (artifact.route) {
        RoutingType.dir => _reconstructDirectory(artifact, outputBaseDir),
        RoutingType.symlink => _reconstructSymlink(artifact, outputBaseDir),
        RoutingType.cdc ||
        RoutingType.normalizedCdc ||
        RoutingType.archive ||
        RoutingType.blob => _reconstructRegularFile(
          artifact,
          outputBaseDir,
          fullManifest,
          allowArchiveSizeMismatch,
        ),
      };
    } catch (e) {
      return ReconstructionResult(
        success: false,
        path: artifact.path,
        bytesWritten: 0,
        errorMessage: e.toString(),
      );
    }
  }

  /// Reconstructs all artifacts in a manifest into the target output directory.
  Future<List<ReconstructionResult>> reconstructManifest({
    required ReleaseManifest manifest,
    required Directory outputBaseDir,
    bool allowArchiveSizeMismatch = false,
  }) async {
    final List<ReconstructionResult> results = [];
    final topLevelArtifacts = manifest.artifacts
        .where((a) => !isArchivePath(a.path))
        .toList();
    for (final artifact in topLevelArtifacts) {
      final res = await reconstructArtifact(
        artifact: artifact,
        outputBaseDir: outputBaseDir,
        fullManifest: manifest,
        allowArchiveSizeMismatch: allowArchiveSizeMismatch,
      );
      results.add(res);
    }
    return results;
  }
}
