import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../manifest_model.dart';
import '../profiles/flutter/flutter_profile.dart';
import 'component_filter.dart';
import 'fast_path_cache.dart';
import 'path_filter.dart';
import 'progress_view_model.dart';
import 'schema.dart';
import 'telemetry.dart';
import 'tracing.dart';
import 'yaml_profile.dart';

export 'path_filter.dart' show PathFilter, PathFilterRule;
export 'yaml_profile.dart'
    show PachunkHome, YamlProfileSpec, YamlProjectProfile;
export 'schema.dart'
    show
        hasBinaryExecutableMagic,
        hasMsf70Magic,
        isDexMagic,
        isElfMagic,
        isPeMagic,
        isSingleArchMachO,
        isUniversalMachO,
        isValidMachOCpuType,
        isWasmMagic;

/// Packaging strategy for SDK/project ingestion:
/// - [sealed]: Full multi-host matrix for self-contained, air-gapped release distribution.
/// - [head]: Component-decomposed, content-addressed updates for rapid iteration.
enum IngestStrategy {
  sealed(name: 'sealed'),
  head(name: 'head');

  final String name;

  const IngestStrategy({required this.name});

  static IngestStrategy fromString(String? value) =>
      switch (value?.toLowerCase().trim()) {
        'head' => IngestStrategy.head,
        'sealed' || _ => IngestStrategy.sealed,
      };
}

/// 8-dimensional taxonomy classification for an artifact in a release manifest.
typedef ArtifactClassification = ({
  String component,
  String? subComponent,
  String hostOs,
  String hostArch,
  String targetAbi,
  String buildMode,
  bool isRequired,
  bool isDebugSymbol,
});

/// Remapped target path and host constraints for multi-host staged artifacts.
typedef StagingPathResolution = ({
  String targetPath,
  String hostOs,
  String hostArch,
});

/// Represents an entity discovered during source directory scanning and prepared for ingestion.
class IngestFileItem {
  final String sourceRelPath;
  final FileSystemEntity entity;
  final String manifestRelPath;
  final String? hostOs;
  final String? hostArch;

  const IngestFileItem({
    required this.sourceRelPath,
    required this.entity,
    required this.manifestRelPath,
    this.hostOs,
    this.hostArch,
  });
}

/// Strategy interface for classifying files into routing paths and 8-dimensional taxonomy tags.
abstract interface class ArtifactClassifier {
  String get id;

  /// Classifies a target file path (and optional leading [headerBytes]) into a [RoutingType].
  RoutingType classifyRoutingType(
    String relativePath, {
    Uint8List? headerBytes,
  });

  /// Classifies a target file path into the 8-dimensional taxonomy.
  ArtifactClassification classifyArtifact(String relativePath);

  /// Resolves multi-host staging paths (e.g. `hosts/<os>-<arch>/<path>`) into canonical target paths.
  StagingPathResolution? resolveStagingPath(String relativePath);

  /// Whether [relativePath] belongs to the binary/artifact cache subtree (for `--cache-only` mode).
  bool isCachePath(String relativePath);

  /// Whether [relativePath] is a transaction sentinel committed strictly at the end of an upgrade.
  bool isSentinelPath(String relativePath);

  /// Optional profile-specific path filter override for [ComponentFilter.matches].
  /// Returns `true` or `false` to override, or `null` to use standard tag-based matching.
  bool? checkPathFilterOverride(
    ManifestArtifact artifact,
    ComponentFilter filter,
  );
}

/// Strategy interface for pre-ingest workspace filtering, synthetic file generation, and metadata resolution.
abstract interface class IngestHooks {
  /// Extra top-level directories to scan when git-tracked scanning is used and `stripCache` is false.
  Set<String> get extraScanDirectories;

  /// Returns the profile's default [PathFilter] for the given [trim] and [stripCache] settings.
  PathFilter defaultFilter({required bool trim, required bool stripCache});

  /// Returns whether [relPath] should be included during directory scanning,
  /// applying the profile's default filter and any user-supplied [filter] rules.
  bool isPathAllowed(
    String relPath, {
    required bool trim,
    required bool stripCache,
    bool isDirectory = false,
    PathFilter? filter,
  });

  /// Prepares the final sorted list of [IngestFileItem]s from [scannedEntities],
  /// optionally synthesizing or patching files in [ensureSyntheticDir].
  Future<List<IngestFileItem>> prepareIngestItems({
    required Directory sourceDir,
    required List<FileSystemEntity> scannedEntities,
    required String version,
    required bool trim,
    required bool stripCache,
    required IngestStrategy strategy,
    required Directory Function() ensureSyntheticDir,
    String? channel,
  });

  /// Resolves optional upstream package sizes and engine revisions for telemetry attribution.
  Future<
    ({
      String? engineRevision,
      List<UpstreamDownloadArtifact>? upstreamArtifacts,
      List<SourcePackageEntry>? sourcePackages,
    })
  >
  resolveUpstreamMetadata({
    required Directory sourceDir,
    ProgressViewModel? progress,
    TraceRecorder? tracer,
  });

  /// Assigns `sourcePackageIndex` attribution to [artifacts] if upstream packages are present.
  List<ManifestArtifact> assignSourcePackages(
    List<ManifestArtifact> artifacts,
    List<UpstreamDownloadArtifact>? upstreamArtifacts,
  );

  /// Resolves additional version aliases (e.g. engine content SHA) for dual-keyed manifests.
  Set<String> resolveVersionAliases({
    required Directory sourceDir,
    required String version,
    required bool createEngineAlias,
  });

  /// Computes the directory prefix length for extracting POSIX relative paths from [sourceDir].
  static int sourcePrefixLength(Directory sourceDir) =>
      sourceDir.path.endsWith(Platform.pathSeparator)
      ? sourceDir.path.length
      : sourceDir.path.length + 1;

  /// Builds a sorted list of [IngestFileItem]s from root and staging entities.
  static List<IngestFileItem> buildSortedIngestFileItems(
    Map<String, FileSystemEntity> relPathToEntity,
    Map<String, FileSystemEntity> stagingEntities,
    ArtifactClassifier classifier, {
    Set<String> excludedRootPaths = const {},
  }) => [
    for (final rPath in relPathToEntity.keys.toList()..sort())
      if (!excludedRootPaths.contains(rPath))
        IngestFileItem(
          sourceRelPath: rPath,
          entity: relPathToEntity[rPath]!,
          manifestRelPath: rPath,
        ),
    for (final sPath in stagingEntities.keys.toList()..sort())
      if (classifier.resolveStagingPath(sPath) case final resolved?)
        IngestFileItem(
          sourceRelPath: sPath,
          entity: stagingEntities[sPath]!,
          manifestRelPath: resolved.targetPath,
          hostOs: resolved.hostOs,
          hostArch: resolved.hostArch,
        ),
  ];
}

/// Strategy interface for client-side manifest normalization, post-upgrade hooks, and telemetry.
abstract interface class ClientHooks {
  /// Internal state filenames in `targetDir` that should never be treated as user/payload files.
  Set<String> get internalMetadataFilenames;

  /// Relative file paths of upgrade lockfiles acquired in order with FileMode.append and preserved across cleanup.
  List<String> get upgradeLockFiles => const ['.flutter_patch.lock'];

  /// Normalized set of relative upgrade lockfile paths preserved across Zero-CAS cleanup.
  Set<String> get upgradeLockFileSet => upgradeLockFiles
      .map(
        (s) => p.posix
            .normalize(s.replaceAll('\\', '/'))
            .replaceAll(RegExp(r'/+$'), ''),
      )
      .where(
        (s) => s.isNotEmpty && s != '.' && !s.startsWith('../') && s != '..',
      )
      .toSet();

  /// Default client-side [PathFilter] protecting `.git`, temporary files, and local metadata during Zero-CAS upgrades.
  PathFilter get defaultPathFilter;

  /// Normalizes and filters [manifest] for [filter] prior to Zero-CAS resolution.
  ReleaseManifest normalizeManifestForFilter(
    ReleaseManifest manifest,
    ComponentFilter? filter,
  );

  /// Reads the currently installed engine/build revision from [targetDir], if any.
  String? readInstalledEngineRevision(Directory targetDir);

  /// Returns whether a local file not present in the target manifest should be preserved during cleanup.
  bool shouldPreserveGeneratedFile({
    required String relativePath,
    required ReleaseManifest? sourceManifest,
    required ReleaseManifest targetManifest,
    required List<ManifestArtifact> artifactsToUpdate,
  });

  /// Returns the subdirectory to clean up empty directories in when `filter.cacheOnly` is true.
  Directory? resolveCacheOnlyCleanupRoot(Directory targetDir);

  /// Invoked after transaction sentinels are committed (e.g., to warm up local JIT snapshots).
  Future<void> onPostSentinelCommit({
    required Directory targetDir,
    required ReleaseManifest? sourceManifest,
    required ReleaseManifest targetManifest,
    required Set<String> allTargetTopLevelPaths,
    required List<ManifestArtifact> artifactsToUpdate,
    required FastPathCache fastCache,
    required Set<String> allowedCachePaths,
    required List<String> warnings,
    ProgressViewModel? progress,
    TraceRecorder? tracer,
    void Function(String step, dynamic details)? onStatus,
  });

  /// Invoked after full release reconstruction in ClientCasDb.
  Future<void> onPostReconstruct({
    required Directory outputDir,
    TraceRecorder? tracer,
  });

  /// Computes optional upstream archive download comparison for telemetry reporting.
  Future<UpstreamComparisonStats?> computeUpstreamComparison({
    required ReleaseManifest targetManifest,
    required String? sourceRelease,
    required String? sourceEngineRevision,
    required String? targetEngineRevision,
    required Directory targetDir,
    required ComponentFilter? filter,
    required List<ManifestArtifact> updatedArtifacts,
    required List<SourcePackageEntry>? packHeaderPackages,
    bool allowNetworkProbe = true,
  });

  /// Shared helper for [PachunkClientHooks.normalizeManifestForFilter] and
  /// [YamlClientHooks.normalizeManifestForFilter] that resolves multi-host
  /// staging paths without collapsing foreign hosts onto the same target path.
  static ReleaseManifest normalizeStagingManifest({
    required ReleaseManifest manifest,
    required ComponentFilter? filter,
    required ArtifactClassifier classifier,
    bool Function(String path) Function(Iterable<String> allPaths)?
    buildDropper,
    ManifestArtifact Function(
      ManifestArtifact artifact,
      StagingPathResolution resolved,
    )?
    rewriteArtifact,
  }) {
    final rawArtifacts = filter != null
        ? manifest.artifacts
              .where((a) => filter.matches(a, classifier: classifier))
              .toList()
        : manifest.artifacts;

    final shouldDrop = buildDropper?.call(rawArtifacts.map((a) => a.path));
    final effectiveHostOs = _resolveEffectiveHostOs(filter);
    final effectiveHostArch = _resolveEffectiveHostArch(filter);
    final keepNonMatchingStaging = filter != null && filter.hostOs == 'any';
    final normalizedArtifacts = <ManifestArtifact>[];

    for (final a in rawArtifacts) {
      final mapped = _normalizeSingleStagingArtifact(
        artifact: a,
        classifier: classifier,
        effectiveHostOs: effectiveHostOs,
        effectiveHostArch: effectiveHostArch,
        keepNonMatchingStaging: keepNonMatchingStaging,
        shouldDrop: shouldDrop,
        rewriteArtifact: rewriteArtifact,
      );
      if (mapped != null) normalizedArtifacts.add(mapped);
    }

    return withArtifacts(manifest, normalizedArtifacts);
  }

  static String _resolveEffectiveHostOs(ComponentFilter? filter) =>
      (filter != null && filter.hostOs != 'any' && filter.hostOs.isNotEmpty)
      ? filter.hostOs
      : ComponentFilter.detectHostOs();

  static String _resolveEffectiveHostArch(ComponentFilter? filter) =>
      (filter != null && filter.hostArch != 'any' && filter.hostArch.isNotEmpty)
      ? filter.hostArch
      : ComponentFilter.detectHostArch();

  static ManifestArtifact? _normalizeSingleStagingArtifact({
    required ManifestArtifact artifact,
    required ArtifactClassifier classifier,
    required String effectiveHostOs,
    required String effectiveHostArch,
    required bool keepNonMatchingStaging,
    bool Function(String path)? shouldDrop,
    ManifestArtifact Function(
      ManifestArtifact artifact,
      StagingPathResolution resolved,
    )?
    rewriteArtifact,
  }) {
    final resolved = classifier.resolveStagingPath(artifact.path);
    if (resolved != null) {
      if (_matchesEffectiveHost(
        resolved,
        effectiveHostOs: effectiveHostOs,
        effectiveHostArch: effectiveHostArch,
      )) {
        return rewriteArtifact != null
            ? rewriteArtifact(artifact, resolved)
            : rewriteStagedArtifact(artifact, resolved);
      }
      return keepNonMatchingStaging ? artifact : null;
    }
    if (shouldDrop != null && shouldDrop(artifact.path)) {
      return null;
    }
    return artifact;
  }

  static bool _matchesEffectiveHost(
    StagingPathResolution resolved, {
    required String effectiveHostOs,
    required String effectiveHostArch,
  }) =>
      resolved.hostOs == effectiveHostOs &&
      (resolved.hostArch == 'any' ||
          effectiveHostArch == 'any' ||
          resolved.hostArch == effectiveHostArch);

  /// Constructs a rewritten [ManifestArtifact] at [resolved.targetPath].
  static ManifestArtifact rewriteStagedArtifact(
    ManifestArtifact a,
    StagingPathResolution resolved, {
    String? component,
    String? subComponent,
    bool? isRequired,
    bool? isDebugSymbol,
  }) => ManifestArtifact(
    path: resolved.targetPath,
    routingType: a.routingType,
    finalSize: a.finalSize,
    finalHash: a.finalHash,
    mode: a.mode,
    component: component ?? a.component,
    subComponent: subComponent ?? a.subComponent,
    hostOs: resolved.hostOs,
    hostArch: resolved.hostArch,
    targetAbi: a.targetAbi,
    buildMode: a.buildMode,
    isRequired: isRequired ?? a.isRequired,
    isDebugSymbol: isDebugSymbol ?? a.isDebugSymbol,
    normalization: a.normalization,
    chunks: a.chunks,
    blob: a.blob,
    sourcePackageIndex: a.sourcePackageIndex,
  );

  /// Returns a copy of [m] with its [artifacts] replaced.
  static ReleaseManifest withArtifacts(
    ReleaseManifest m,
    List<ManifestArtifact> artifacts,
  ) => ReleaseManifest(
    manifestVersion: m.manifestVersion,
    releaseId: m.releaseId,
    totalUncompressedSize: m.totalUncompressedSize,
    artifacts: artifacts,
    dictHash: m.dictHash,
    dictSize: m.dictSize,
    dictOffset: m.dictOffset,
    dictLength: m.dictLength,
    packUrl: m.packUrl,
    engineRevision: m.engineRevision,
    upstreamArtifacts: m.upstreamArtifacts,
    infoBlock: m.infoBlock,
  );
}

/// Bundles an [ArtifactClassifier], [IngestHooks], and [ClientHooks] into a cohesive orchestration profile.
class ProjectProfile {
  final String id;
  final String? sourcePath;
  final ArtifactClassifier classifier;
  final IngestHooks ingestHooks;
  final ClientHooks clientHooks;

  const ProjectProfile({
    required this.id,
    this.sourcePath,
    required this.classifier,
    required this.ingestHooks,
    required this.clientHooks,
  });

  /// Optional default FastCDC chunking configuration declared by this profile.
  ///
  /// When `null`, callers fall back to [FastCdcConfig.t0].
  FastCdcConfig? get defaultFastCdcConfig => null;

  /// Zero-config Pachunk profile suitable for any project or `<host>-<arch>` directory tree.
  static const ProjectProfile pachunk = PachunkProjectProfile();

  /// Alias for [pachunk].
  static const ProjectProfile generic = pachunk;

  /// Flutter SDK orchestration profile (`bin/cache`, `flutter_tools.dill`, gitless trimming, precache sizing).
  static const ProjectProfile flutter = FlutterProjectProfile();

  static final Map<String, YamlProjectProfile> _yamlProfileCache = {};

  /// Registers a [YamlProjectProfile] in the current isolate's lookup cache.
  static void registerYamlProfile(YamlProjectProfile profile) {
    _yamlProfileCache[profile.id.toLowerCase()] = profile;
    if (profile.sourcePath != null) {
      _yamlProfileCache[profile.sourcePath!] = profile;
    }
  }

  /// Looks up a [ProjectProfile] by its [id] (`'pachunk'` / `'generic'` / `'flutter'`, a profile name in `$HOME/.pachunk/profiles/`, or a `.yaml` file path),
  /// optionally auto-detecting from [sourceDir] when [id] is `'auto'` or `null`.
  static ProjectProfile byId(
    String? id, {
    Directory? sourceDir,
    String? pachunkHomeOverride,
  }) {
    final trimmed = id?.trim();
    final normalized = trimmed?.toLowerCase();
    if (normalized == null || normalized.isEmpty || normalized == 'auto') {
      return sourceDir != null ? detectForDirectory(sourceDir) : flutter;
    }
    final cached = _yamlProfileCache[trimmed] ?? _yamlProfileCache[normalized];
    if (cached != null) return cached;

    if (!_isBuiltInProfileId(normalized)) {
      final resolvedFile = PachunkHome.resolveProfileFile(
        trimmed!,
        homeOverride: pachunkHomeOverride,
      );
      if (resolvedFile != null) {
        final loaded = YamlProjectProfile.fromFile(resolvedFile);
        registerYamlProfile(loaded);
        _yamlProfileCache[trimmed] = loaded;
        return loaded;
      }
    }
    return switch (normalized) {
      'pachunk' || 'generic' || 'convention' || 'default' => pachunk,
      'flutter' || _ => flutter,
    };
  }

  static bool _isBuiltInProfileId(String normalized) =>
      normalized == 'pachunk' ||
      normalized == 'generic' ||
      normalized == 'convention' ||
      normalized == 'default' ||
      normalized == 'flutter';

  /// Automatically selects [flutter] if [dir] looks like a Flutter SDK root,
  /// any matching YAML profile in `$HOME/.pachunk/profiles/`, or [pachunk] otherwise.
  static ProjectProfile detectForDirectory(
    Directory dir, {
    String? pachunkHomeOverride,
  }) {
    if (FlutterProjectProfile.looksLikeFlutterRoot(dir)) {
      return flutter;
    }
    return _findMatchingYamlProfile(
          (p) => p.matchesDirectory(dir),
          pachunkHomeOverride: pachunkHomeOverride,
        ) ??
        pachunk;
  }

  /// Automatically selects [flutter] if [manifest] or [targetDir] looks like a Flutter SDK,
  /// any matching YAML profile in `$HOME/.pachunk/profiles/`, or [pachunk] otherwise.
  static ProjectProfile detectForManifest(
    ReleaseManifest manifest, {
    Directory? targetDir,
    String? pachunkHomeOverride,
  }) {
    if (FlutterProjectProfile.looksLikeFlutterManifest(manifest) ||
        (targetDir != null &&
            FlutterProjectProfile.looksLikeFlutterRoot(targetDir))) {
      return flutter;
    }
    return _findMatchingYamlProfile(
          (p) =>
              p.matchesManifest(manifest) ||
              (targetDir != null && p.matchesDirectory(targetDir)),
          pachunkHomeOverride: pachunkHomeOverride,
        ) ??
        pachunk;
  }

  static YamlProjectProfile? _findMatchingYamlProfile(
    bool Function(YamlProjectProfile profile) predicate, {
    String? pachunkHomeOverride,
  }) {
    for (final profile in _yamlProfileCache.values.toSet()) {
      if (predicate(profile)) return profile;
    }
    for (final profile in PachunkHome.discoverInstalledProfiles(
      homeOverride: pachunkHomeOverride,
    )) {
      registerYamlProfile(profile);
      if (predicate(profile)) return profile;
    }
    return null;
  }
}

/// Infers the Zucchini disassembler engine label from file magic bytes and path/architecture metadata.
String inferBinaryEngineName(
  String path,
  Uint8List bytes, {
  String? hostArch,
  String? targetAbi,
}) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.pdb') || hasMsf70Magic(bytes)) {
    return 'zucchini-pdb';
  }
  if (lower.endsWith('.dsym') || lower.contains('.dsym/')) {
    return 'zucchini-dwarf';
  }
  final fromMagic = _inferEngineFromMagicBytes(
    lower,
    bytes,
    hostArch: hostArch,
    targetAbi: targetAbi,
  );
  if (fromMagic != null) return fromMagic;
  return _inferEngineFromExtension(
    lower,
    hostArch: hostArch,
    targetAbi: targetAbi,
  );
}

String? _inferEngineFromMagicBytes(
  String lower,
  Uint8List bytes, {
  String? hostArch,
  String? targetAbi,
}) {
  if (bytes.length < 4) return null;
  if (isPeMagic(bytes)) return 'zucchini-pe-x64';
  if (isDexMagic(bytes)) return 'zucchini-dex';
  if (isWasmMagic(bytes)) {
    return hasWasmGcTypes(bytes) ? 'zucchini-wasmgc' : 'zucchini-wasm';
  }
  if (isElfMagic(bytes) || _hasElfHeaderSignature(bytes)) {
    return _inferElfEngine(
      lower,
      bytes,
      hostArch: hostArch,
      targetAbi: targetAbi,
    );
  }
  if (isSingleArchMachO(bytes) || isUniversalMachO(bytes)) {
    return 'zucchini-macho';
  }
  return null;
}

bool _hasElfHeaderSignature(Uint8List bytes) =>
    bytes.length >= 4 &&
    bytes[0] == 0x7F &&
    bytes[1] == 0x45 &&
    bytes[2] == 0x4C &&
    bytes[3] == 0x46;

String _inferElfEngine(
  String lower,
  Uint8List bytes, {
  String? hostArch,
  String? targetAbi,
}) {
  if (bytes.length >= 20) {
    final eMachine = bytes[5] == 2
        ? ((bytes[18] << 8) | bytes[19])
        : (bytes[18] | (bytes[19] << 8));
    switch (eMachine) {
      case 183:
        return 'zucchini-elf-arm64';
      case 40:
        return 'zucchini-elf-arm';
      case 62:
        return 'zucchini-elf-x64';
    }
  }
  return _inferElfEngineFromHints(
    lower,
    hostArch: hostArch,
    targetAbi: targetAbi,
    defaultX64: lower.endsWith('.so'),
  );
}

String _inferElfEngineFromHints(
  String lower, {
  String? hostArch,
  String? targetAbi,
  required bool defaultX64,
}) {
  if (lower.contains('arm64') ||
      lower.contains('aarch64') ||
      targetAbi == 'arm64' ||
      hostArch == 'arm64') {
    return 'zucchini-elf-arm64';
  }
  if (lower.contains('armeabi') ||
      (defaultX64 && lower.contains('arm')) ||
      targetAbi == 'arm' ||
      hostArch == 'arm') {
    return 'zucchini-elf-arm';
  }
  if (defaultX64 || targetAbi == 'x64' || hostArch == 'x64') {
    return 'zucchini-elf-x64';
  }
  return 'zucchini-generic';
}

String _inferEngineFromExtension(
  String lower, {
  String? hostArch,
  String? targetAbi,
}) {
  if (lower.endsWith('.dll') || lower.endsWith('.exe')) {
    return 'zucchini-pe-x64';
  }
  if (lower.endsWith('.so')) {
    return _inferElfEngineFromHints(
      lower,
      hostArch: hostArch,
      targetAbi: targetAbi,
      defaultX64: true,
    );
  }
  if (lower.endsWith('.dylib') || lower.endsWith('.mach-o')) {
    return 'zucchini-macho';
  }
  if (lower.endsWith('.dex')) {
    return 'zucchini-dex';
  }
  if (lower.endsWith('.wasm')) {
    return 'zucchini-wasm';
  }
  return 'zucchini-generic';
}

const Set<String> _kKnownTextOrSourceExtensions = {
  '.md',
  '.txt',
  '.json',
  '.h',
  '.c',
  '.cc',
  '.cpp',
  '.hpp',
  '.hxx',
  '.cxx',
  '.rs',
  '.go',
  '.dart',
  '.yaml',
  '.yml',
  '.toml',
  '.xml',
  '.d',
  '.py',
  '.sh',
  '.bat',
  '.cmd',
  '.ps1',
  '.gradle',
  '.properties',
  '.java',
  '.kt',
  '.m',
  '.mm',
  '.swift',
  '.html',
  '.css',
  '.js',
  '.ts',
  '.class',
};

/// Checks whether [targetPath] has a known text, source code, or configuration file extension.
bool isKnownTextOrSourcePath(String targetPath) {
  final lower = targetPath.toLowerCase();
  final filename = p.basename(targetPath).toLowerCase();
  return filename.startsWith('license') ||
      filename.startsWith('readme') ||
      _kKnownTextOrSourceExtensions.any(lower.endsWith);
}

const Set<String> _kNormalizedCdcSuffixes = {
  '.dll',
  '.exe',
  '.so',
  '.dylib',
  '.mach-o',
  '.dex',
  '.wasm',
  '.dsym',
};

class _ConventionClassificationState {
  String hostOs = 'any';
  String hostArch = 'any';
  String targetAbi = 'any';
  String buildMode = 'any';
  String component = 'universal';
  String? subComponent;
  bool isRequired = true;
  bool explicitComponent = false;
}

/// Zero-config convention-based artifact classifier for generic projects.
///
/// Recognizes:
/// - Magic-byte executables (ELF, Mach-O, PE, DEX, PDB) and `.zip`/`.jar` archives
/// - `<hostOs>-<hostArch>/...` or `<hostOs>/<hostArch>/...` directory conventions
/// - `hosts/<hostOs>-<hostArch>/<targetPath>` multi-host staging directories
/// - `components/<component>/...` or target platform directories (`web`, `android`, `ios`, `linux`, `macos`, `windows`)
class ConventionArtifactClassifier implements ArtifactClassifier {
  const ConventionArtifactClassifier();

  @override
  String get id => 'pachunk';

  @override
  RoutingType classifyRoutingType(
    String relativePath, {
    Uint8List? headerBytes,
  }) {
    final targetPath = isArchivePath(relativePath)
        ? decodeArchivePath(relativePath).internalPath
        : relativePath;
    final lower = targetPath.toLowerCase();

    if (!isArchivePath(relativePath) &&
        (lower.endsWith('.jar') || lower.endsWith('.zip'))) {
      return RoutingType.archive;
    }
    if (isKnownTextOrSourcePath(targetPath)) {
      return RoutingType.cdc;
    }
    if (lower.endsWith('.pdb') ||
        lower.endsWith('.sym') ||
        lower.endsWith('.symbols')) {
      return RoutingType.blob;
    }
    if (headerBytes != null && hasBinaryExecutableMagic(headerBytes)) {
      return RoutingType.normalizedCdc;
    }
    if (_isNormalizedCdcPath(lower)) {
      return RoutingType.normalizedCdc;
    }
    return RoutingType.cdc;
  }

  static bool _isNormalizedCdcPath(String lower) =>
      _kNormalizedCdcSuffixes.any(lower.endsWith) ||
      lower.contains('.so.') ||
      lower.contains('.dsym/') ||
      lower.contains('.framework/');

  @override
  StagingPathResolution? resolveStagingPath(String relativePath) {
    final clean = relativePath.replaceAll('\\', '/');
    const prefix = 'hosts/';
    if (!clean.startsWith(prefix)) return null;

    final rest = clean.substring(prefix.length);
    final slashIdx = rest.indexOf('/');
    if (slashIdx == -1) return null;

    final platform = rest.substring(0, slashIdx).toLowerCase();
    final inner = rest.substring(slashIdx + 1);
    if (inner.isEmpty) return null;

    final parsed = _parseHostPlatformSegment(platform);
    if (parsed == null) return null;

    return (
      targetPath: inner,
      hostOs: parsed.hostOs,
      hostArch: parsed.hostArch,
    );
  }

  static ({String hostOs, String hostArch})? _parseHostPlatformSegment(
    String segment,
  ) {
    final lower = segment.toLowerCase();
    final parts = lower.split('-');
    if (parts.length < 2) return null;
    final hostOs = _normalizeOsToken(parts[0]);
    final hostArch = _normalizeArchToken(parts[1]);
    if (hostOs == null || hostArch == null) return null;
    return (hostOs: hostOs, hostArch: hostArch);
  }

  static String? _normalizeOsToken(String rawOs) => switch (rawOs) {
    'linux' => 'linux',
    'macos' || 'darwin' || 'mac' || 'osx' => 'macos',
    'windows' || 'win' || 'win32' => 'windows',
    _ => null,
  };

  static String? _normalizeArchToken(String rawArch) => switch (rawArch) {
    'x64' || 'x86_64' || 'amd64' => 'x64',
    'arm64' || 'aarch64' => 'arm64',
    'riscv64' => 'riscv64',
    'x86' || 'i386' || 'i686' => 'x86',
    'arm' || 'armv7' => 'arm',
    _ => null,
  };

  static final RegExp _kSegmentSplitPattern = RegExp(r'[/\x1F]');

  static const Set<String> _kPlatformScopeParentDirs = {
    'components',
    'platforms',
    'targets',
    'artifacts',
    'engine',
  };

  static bool _isPlatformScope(List<String> segments, int index) =>
      index == 0 ||
      (index > 0 && _kPlatformScopeParentDirs.contains(segments[index - 1]));

  static bool _hasArm32Token(String seg) {
    if (seg == 'arm' ||
        seg == 'armv7' ||
        seg == 'armeabi' ||
        seg == 'armeabi-v7a') {
      return true;
    }
    final parts = seg.split('-');
    return parts.contains('arm') ||
        parts.contains('armv7') ||
        parts.contains('armeabi');
  }

  static bool _isDebugSymbolPath(String lower, String fullLower) =>
      lower.endsWith('.pdb') ||
      lower.endsWith('.sym') ||
      lower.endsWith('.symbols') ||
      lower.endsWith('.dsym') ||
      lower.contains('.dsym/') ||
      fullLower.endsWith('.pdb') ||
      fullLower.endsWith('.dsym') ||
      fullLower.contains('.dsym/');

  @override
  ArtifactClassification classifyArtifact(String relativePath) {
    final effectivePath = isArchivePath(relativePath)
        ? decodeArchivePath(relativePath).archivePath
        : relativePath;
    final clean = effectivePath.replaceAll('\\', '/');
    final lower = effectivePath.toLowerCase();
    final fullLower = clean.toLowerCase();
    final segments = fullLower.split(_kSegmentSplitPattern);
    final isDebugSymbol = _isDebugSymbolPath(lower, fullLower);

    final state = _ConventionClassificationState();
    final staging = resolveStagingPath(clean);
    if (staging != null) {
      state.hostOs = staging.hostOs;
      state.hostArch = staging.hostArch;
    }

    for (int i = 0; i < segments.length; i++) {
      _applySegmentClassification(segments, i, state);
    }

    if (isDebugSymbol) {
      state.isRequired = false;
      state.subComponent ??= 'symbols';
    }

    return (
      component: state.component,
      subComponent: state.subComponent,
      hostOs: state.hostOs,
      hostArch: state.hostArch,
      targetAbi: state.targetAbi,
      buildMode: state.buildMode,
      isRequired: state.isRequired,
      isDebugSymbol: isDebugSymbol,
    );
  }

  static void _applySegmentClassification(
    List<String> segments,
    int i,
    _ConventionClassificationState state,
  ) {
    final seg = segments[i];
    if (!state.explicitComponent &&
        (seg == 'components' || seg == 'targets') &&
        i + 1 < segments.length) {
      state.component = segments[i + 1];
      state.isRequired =
          state.component == 'universal' || state.component == 'core';
      state.explicitComponent = true;
    }

    final isDirectorySegment = i < segments.length - 1;
    if (!isDirectorySegment) return;

    if (_tryApplyHostSegment(segments, i, state)) return;
    _applyPlatformAndAbiSegment(segments, i, state);
    _applyBuildModeSegment(seg, state);
  }

  static bool _tryApplyHostSegment(
    List<String> segments,
    int i,
    _ConventionClassificationState state,
  ) {
    final seg = segments[i];
    final parsedHost = _parseHostPlatformSegment(seg);
    if (parsedHost != null) {
      state.hostOs = parsedHost.hostOs;
      state.hostArch = parsedHost.hostArch;
      _applyBuildModeSegment(seg, state);
      return true;
    }

    if (state.hostOs == 'any' && i + 1 < segments.length) {
      final osCandidate = _normalizeOsToken(seg);
      final archCandidate = _normalizeArchToken(segments[i + 1]);
      if (osCandidate != null &&
          archCandidate != null &&
          archCandidate != 'x86' &&
          archCandidate != 'arm') {
        state.hostOs = osCandidate;
        state.hostArch = archCandidate;
      }
    }
    return false;
  }

  static void _applyPlatformAndAbiSegment(
    List<String> segments,
    int i,
    _ConventionClassificationState state,
  ) {
    final seg = segments[i];
    final inPlatformScope = _isPlatformScope(segments, i);
    if (_isAndroidSegment(seg, inPlatformScope)) {
      _applyAndroidSegment(seg, state);
      return;
    }

    if (state.explicitComponent) return;
    final platform = _inferOptionalPlatform(seg, inPlatformScope);
    if (platform != null) {
      state.component = platform;
      state.isRequired = false;
    }
  }

  static bool _isAndroidSegment(String seg, bool inPlatformScope) =>
      seg.startsWith('android-') ||
      seg == 'arm64-v8a' ||
      seg == 'armeabi-v7a' ||
      (seg == 'android' && inPlatformScope);

  static void _applyAndroidSegment(
    String seg,
    _ConventionClassificationState state,
  ) {
    if (!state.explicitComponent) {
      state.component = 'android';
      state.isRequired = false;
    }
    final inferredAbi = _inferSegmentTargetAbi(seg);
    if (inferredAbi != null) state.targetAbi = inferredAbi;
  }

  static String? _inferOptionalPlatform(String seg, bool inPlatformScope) {
    if (seg.startsWith('web-') || seg.startsWith('wasm-')) return 'web';
    if (seg.startsWith('ios-')) return 'ios';
    if (!inPlatformScope) return null;
    if (seg == 'web' || seg == 'wasm') return 'web';
    if (seg == 'ios') return 'ios';
    return null;
  }

  static String? _inferSegmentTargetAbi(String seg) {
    if (seg.contains('arm64') || seg == 'arm64-v8a') return 'arm64';
    if (seg.contains('x64') || seg.contains('x86_64')) return 'x64';
    if (_hasArm32Token(seg)) return 'arm';
    if (seg.contains('x86')) return 'x86';
    return null;
  }

  static void _applyBuildModeSegment(
    String seg,
    _ConventionClassificationState state,
  ) {
    if (seg == 'debug' || seg.endsWith('-debug')) {
      state.buildMode = 'debug';
    } else if (seg == 'profile' || seg.endsWith('-profile')) {
      state.buildMode = 'profile';
    } else if (seg == 'release' || seg.endsWith('-release')) {
      state.buildMode = 'release';
    }
  }

  @override
  bool isCachePath(String relativePath) {
    final clean = relativePath.replaceAll('\\', '/');
    return clean == 'cache' || clean.startsWith('cache/');
  }

  @override
  bool isSentinelPath(String relativePath) {
    final clean = relativePath.replaceAll('\\', '/');
    return clean.endsWith('.stamp');
  }

  @override
  bool? checkPathFilterOverride(
    ManifestArtifact artifact,
    ComponentFilter filter,
  ) => null;
}

/// Pachunk pre-ingest hooks that ingest any directory structure using [PathFilter].
class PachunkIngestHooks implements IngestHooks {
  const PachunkIngestHooks();

  static final PathFilter kDefaultFilter = PathFilter.fromPatterns(const [
    '.git/**',
    '.DS_Store',
    '.tmp_*',
    '.fast_cache.fb',
    '.fast_cache.json',
    '.version_manifest.fb',
    '.version_manifest.fb.zst',
    '.version',
    '.flutter_components.json',
    '.source_packages.json',
    '*.pack',
    '**/manifest_*.db',
  ]);

  static final PathFilter kStripCacheFilter = kDefaultFilter.addPatterns(const [
    'cache/**',
  ]);

  @override
  Set<String> get extraScanDirectories => const {};

  @override
  PathFilter defaultFilter({required bool trim, required bool stripCache}) =>
      stripCache ? kStripCacheFilter : kDefaultFilter;

  @override
  bool isPathAllowed(
    String relPath, {
    required bool trim,
    required bool stripCache,
    bool isDirectory = false,
    PathFilter? filter,
  }) {
    if (relPath.isEmpty) return false;
    final effectiveFilter = defaultFilter(
      trim: trim,
      stripCache: stripCache,
    ).merge(filter);
    return effectiveFilter.isAllowed(relPath, isDirectory: isDirectory);
  }

  @override
  Future<List<IngestFileItem>> prepareIngestItems({
    required Directory sourceDir,
    required List<FileSystemEntity> scannedEntities,
    required String version,
    required bool trim,
    required bool stripCache,
    required IngestStrategy strategy,
    required Directory Function() ensureSyntheticDir,
    String? channel,
  }) async {
    final prefixLength = IngestHooks.sourcePrefixLength(sourceDir);
    const classifier = ConventionArtifactClassifier();
    final Map<String, FileSystemEntity> relPathToEntity = {};
    final Map<String, FileSystemEntity> stagingEntities = {};
    final Set<String> stagedTargetPaths = {};

    for (final entity in scannedEntities) {
      final relPath = entity.path.substring(prefixLength).replaceAll('\\', '/');
      final resolved = classifier.resolveStagingPath(relPath);
      if (resolved != null) {
        stagingEntities[relPath] = entity;
        stagedTargetPaths.add(resolved.targetPath);
      } else {
        relPathToEntity[relPath] = entity;
      }
    }

    return IngestHooks.buildSortedIngestFileItems(
      relPathToEntity,
      stagingEntities,
      classifier,
      excludedRootPaths: stagedTargetPaths,
    );
  }

  @override
  Future<
    ({
      String? engineRevision,
      List<UpstreamDownloadArtifact>? upstreamArtifacts,
      List<SourcePackageEntry>? sourcePackages,
    })
  >
  resolveUpstreamMetadata({
    required Directory sourceDir,
    ProgressViewModel? progress,
    TraceRecorder? tracer,
  }) async {
    return (
      engineRevision: null,
      upstreamArtifacts: null,
      sourcePackages: null,
    );
  }

  @override
  List<ManifestArtifact> assignSourcePackages(
    List<ManifestArtifact> artifacts,
    List<UpstreamDownloadArtifact>? upstreamArtifacts,
  ) => artifacts;

  @override
  Set<String> resolveVersionAliases({
    required Directory sourceDir,
    required String version,
    required bool createEngineAlias,
  }) => const {};
}

/// Pachunk client lifecycle hooks with zero Flutter-specific assumptions.
class PachunkClientHooks implements ClientHooks {
  const PachunkClientHooks();

  static final PathFilter kDefaultClientFilter = PathFilter.fromPatterns(const [
    '.git/**',
    '.tmp_*',
    '.old_*',
    '*.pack',
    'manifest_*.db',
  ]);

  @override
  Set<String> get internalMetadataFilenames => const {
    '.version_manifest.fb',
    '.version_manifest.fb.zst',
    '.fast_cache.fb',
    '.fast_cache.json',
    '.version',
    '.flutter_components.json',
  };

  @override
  List<String> get upgradeLockFiles => const ['.flutter_patch.lock'];

  @override
  Set<String> get upgradeLockFileSet => const {'.flutter_patch.lock'};

  @override
  PathFilter get defaultPathFilter => kDefaultClientFilter;

  @override
  ReleaseManifest normalizeManifestForFilter(
    ReleaseManifest manifest,
    ComponentFilter? filter,
  ) {
    const classifier = ConventionArtifactClassifier();
    if (filter == null &&
        !manifest.artifacts.any((a) => a.path.startsWith('hosts/'))) {
      return manifest;
    }
    return ClientHooks.normalizeStagingManifest(
      manifest: manifest,
      filter: filter,
      classifier: classifier,
    );
  }

  @override
  String? readInstalledEngineRevision(Directory targetDir) => null;

  @override
  bool shouldPreserveGeneratedFile({
    required String relativePath,
    required ReleaseManifest? sourceManifest,
    required ReleaseManifest targetManifest,
    required List<ManifestArtifact> artifactsToUpdate,
  }) => false;

  @override
  Directory? resolveCacheOnlyCleanupRoot(Directory targetDir) {
    final cacheDir = Directory(p.join(targetDir.path, 'cache'));
    if (cacheDir.existsSync()) return cacheDir;
    return null;
  }

  @override
  Future<void> onPostSentinelCommit({
    required Directory targetDir,
    required ReleaseManifest? sourceManifest,
    required ReleaseManifest targetManifest,
    required Set<String> allTargetTopLevelPaths,
    required List<ManifestArtifact> artifactsToUpdate,
    required FastPathCache fastCache,
    required Set<String> allowedCachePaths,
    required List<String> warnings,
    ProgressViewModel? progress,
    TraceRecorder? tracer,
    void Function(String step, dynamic details)? onStatus,
  }) async {}

  @override
  Future<void> onPostReconstruct({
    required Directory outputDir,
    TraceRecorder? tracer,
  }) async {}

  @override
  Future<UpstreamComparisonStats?> computeUpstreamComparison({
    required ReleaseManifest targetManifest,
    required String? sourceRelease,
    required String? sourceEngineRevision,
    required String? targetEngineRevision,
    required Directory targetDir,
    required ComponentFilter? filter,
    required List<ManifestArtifact> updatedArtifacts,
    required List<SourcePackageEntry>? packHeaderPackages,
    bool allowNetworkProbe = true,
  }) async => null;
}

/// Complete zero-config [ProjectProfile] for Pachunk (non-Flutter) projects.
class PachunkProjectProfile extends ProjectProfile {
  const PachunkProjectProfile()
    : super(
        id: 'pachunk',
        classifier: const ConventionArtifactClassifier(),
        ingestHooks: const PachunkIngestHooks(),
        clientHooks: const PachunkClientHooks(),
      );
}
