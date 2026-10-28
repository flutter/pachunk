import 'dart:io';

import '../manifest_model.dart';
import 'project_profile.dart';
import 'schema.dart';

/// Defines filtering criteria to select a subset of artifacts from a release.
class ComponentFilter {
  /// The set of components to include (e.g., {'universal', 'web', 'android', 'ios', 'windows', 'linux', 'macos'}).
  final Set<String> components;

  /// The target ABIs to include for platforms that support multiple ABIs (e.g., {'arm64', 'arm', 'x64', 'x86'}).
  final Set<String> targetAbis;

  /// The host operating system ('linux', 'windows', 'macos', 'any').
  final String hostOs;

  /// The host CPU architecture ('x64', 'arm64', 'riscv64', 'any').
  final String hostArch;

  /// The build modes to include (e.g., {'debug', 'profile', 'release', 'any'}).
  final Set<String> buildModes;

  /// Master flag to include all native debug symbols (.pdb, .dSYM).
  final bool includeDebugSymbols;

  /// Whether to include Windows PDB debug symbol files (default: false).
  final bool includeWindowsPdbs;

  /// Whether to include macOS dSYM debug symbol bundles (default: false).
  final bool includeMacosDsym;

  /// Whether to include iOS dSYM debug symbol bundles (default: true).
  final bool includeIosDsym;

  /// Whether to only include cache/binary artifacts and exclude framework/source code.
  final bool cacheOnly;

  /// Optional path filter (glob/regex exclude & `!` re-include rules).
  final PathFilter? pathFilter;

  const ComponentFilter({
    this.components = const {'universal'},
    this.targetAbis = const {'arm64', 'arm', 'x64', 'x86', 'any'},
    this.hostOs = 'any',
    this.hostArch = 'any',
    this.buildModes = const {'any', 'debug', 'profile', 'release'},
    this.includeDebugSymbols = false,
    this.includeWindowsPdbs = false,
    this.includeMacosDsym = false,
    this.includeIosDsym = true,
    this.cacheOnly = false,
    this.pathFilter,
  });

  /// Factory creating an all-inclusive filter (everything in the release).
  factory ComponentFilter.all({
    bool cacheOnly = false,
    PathFilter? pathFilter,
  }) {
    return ComponentFilter(
      components: const {
        'universal',
        'web',
        'android',
        'ios',
        'windows',
        'linux',
        'macos',
      },
      targetAbis: const {'arm64', 'arm', 'x64', 'x86', 'any'},
      hostOs: 'any',
      hostArch: 'any',
      buildModes: const {'any', 'debug', 'profile', 'release'},
      includeDebugSymbols: true,
      includeWindowsPdbs: true,
      includeMacosDsym: true,
      includeIosDsym: true,
      cacheOnly: cacheOnly,
      pathFilter: pathFilter,
    );
  }

  /// Factory resolving smart defaults for the current workstation host environment.
  factory ComponentFilter.forCurrentPlatform({
    Set<String>? components,
    Set<String>? targetAbis,
    bool includeDebugSymbols = false,
    bool includeWindowsPdbs = false,
    bool includeMacosDsym = false,
    bool includeIosDsym = true,
    bool cacheOnly = false,
    PathFilter? pathFilter,
  }) {
    final hostOs = detectHostOs();
    final hostArch = detectHostArch();

    final defaultComponents = <String>{'universal'};
    if (components != null && components.isNotEmpty) {
      defaultComponents.addAll(components);
    } else {
      defaultComponents.add(hostOs);
    }

    final defaultAbis =
        targetAbis ?? _defaultTargetAbisForHost(hostOs, hostArch);

    return ComponentFilter(
      components: defaultComponents,
      targetAbis: defaultAbis,
      hostOs: hostOs,
      hostArch: hostArch,
      includeDebugSymbols: includeDebugSymbols,
      includeWindowsPdbs: includeWindowsPdbs || includeDebugSymbols,
      includeMacosDsym: includeMacosDsym || includeDebugSymbols,
      includeIosDsym: includeIosDsym || includeDebugSymbols,
      cacheOnly: cacheOnly,
      pathFilter: pathFilter,
    );
  }

  /// Factory creating a filter from a predefined preset name:
  /// - `mobile`: universal, android, and ios (if on macOS)
  /// - `web`: universal, web
  /// - `desktop`: universal, current host desktop
  /// - `ci` / `all`: all components and ABIs
  factory ComponentFilter.fromPreset(
    String preset, {
    String? hostOs,
    String? hostArch,
    bool includeDebugSymbols = false,
    bool? includeWindowsPdbs,
    bool? includeMacosDsym,
    bool? includeIosDsym,
    bool cacheOnly = false,
    PathFilter? pathFilter,
  }) {
    final effectiveHostOs = hostOs ?? detectHostOs();
    final effectiveHostArch = hostArch ?? detectHostArch();

    switch (preset.toLowerCase().trim()) {
      case 'mobile':
        return ComponentFilter(
          components: {
            'universal',
            'android',
            if (effectiveHostOs == 'macos') 'ios',
          },
          targetAbis: _defaultTargetAbisForHost(
            effectiveHostOs,
            effectiveHostArch,
          ),
          hostOs: effectiveHostOs,
          hostArch: effectiveHostArch,
          includeDebugSymbols: includeDebugSymbols,
          includeWindowsPdbs: includeWindowsPdbs ?? includeDebugSymbols,
          includeMacosDsym: includeMacosDsym ?? includeDebugSymbols,
          includeIosDsym: includeIosDsym ?? true,
          cacheOnly: cacheOnly,
          pathFilter: pathFilter,
        );
      case 'web':
        return ComponentFilter(
          components: {'universal', 'web'},
          hostOs: effectiveHostOs,
          hostArch: effectiveHostArch,
          includeDebugSymbols: includeDebugSymbols,
          includeWindowsPdbs: includeWindowsPdbs ?? false,
          includeMacosDsym: includeMacosDsym ?? false,
          includeIosDsym: includeIosDsym ?? false,
          cacheOnly: cacheOnly,
          pathFilter: pathFilter,
        );
      case 'desktop':
        return ComponentFilter(
          components: {'universal', effectiveHostOs},
          hostOs: effectiveHostOs,
          hostArch: effectiveHostArch,
          includeDebugSymbols: includeDebugSymbols,
          includeWindowsPdbs: includeWindowsPdbs ?? includeDebugSymbols,
          includeMacosDsym: includeMacosDsym ?? includeDebugSymbols,
          includeIosDsym: includeIosDsym ?? false,
          cacheOnly: cacheOnly,
          pathFilter: pathFilter,
        );
      case 'ci':
      case 'all':
        return ComponentFilter.all(
          cacheOnly: cacheOnly,
          pathFilter: pathFilter,
        );
      default:
        throw ArgumentError(
          'Unknown preset: $preset. Expected mobile, web, desktop, or ci.',
        );
    }
  }

  /// Helper to check if a path is located within the binary cache subtree.
  static bool isCachePath(String path, {ArtifactClassifier? classifier}) {
    final effectiveClassifier = classifier ?? ProjectProfile.flutter.classifier;
    return effectiveClassifier.isCachePath(path);
  }

  /// Determines whether a given [ManifestArtifact] satisfies this filter.
  bool matches(ManifestArtifact artifact, {ArtifactClassifier? classifier}) {
    final effectiveClassifier = classifier ?? ProjectProfile.flutter.classifier;
    if (!_matchesUserPathFilter(artifact)) return false;
    if (cacheOnly && !effectiveClassifier.isCachePath(artifact.path)) {
      return false;
    }

    final effectiveArtifact = isArchivePath(artifact.path)
        ? ManifestArtifact(
            path: decodeArchivePath(artifact.path).archivePath,
            routingType: artifact.routingType,
            finalSize: artifact.finalSize,
            finalHash: artifact.finalHash,
            mode: artifact.mode,
            hostOs: artifact.hostOs,
            hostArch: artifact.hostArch,
            targetAbi: artifact.targetAbi,
            component: artifact.component,
            subComponent: artifact.subComponent,
            buildMode: artifact.buildMode,
            isRequired: artifact.isRequired,
            isDebugSymbol: artifact.isDebugSymbol,
            chunks: artifact.chunks,
            normalization: artifact.normalization,
            blob: artifact.blob,
          )
        : artifact;
    final pathOverride = effectiveClassifier.checkPathFilterOverride(
      effectiveArtifact,
      this,
    );
    if (pathOverride != null) return pathOverride;

    if (!_matchesDimensions(artifact) || !_matchesDebugSymbol(artifact)) {
      return false;
    }

    return artifact.isRequired ||
        artifact.component == 'universal' ||
        components.contains(artifact.component);
  }

  bool _matchesUserPathFilter(ManifestArtifact artifact) {
    final pf = pathFilter;
    if (pf == null || pf.isEmpty) return true;
    final isArchive = isArchivePath(artifact.path);
    final outerPath = isArchive
        ? decodeArchivePath(artifact.path).archivePath
        : artifact.path;
    if (!pf.isAllowed(
      outerPath,
      isDirectory: artifact.route == RoutingType.dir,
    )) {
      return false;
    }
    return !isArchive || pf.isAllowed(artifact.path);
  }

  bool _matchesDimensions(ManifestArtifact artifact) {
    if (!_matchesHostValue(artifact.hostOs, hostOs)) return false;
    if (!_matchesHostValue(artifact.hostArch, hostArch)) return false;
    if (artifact.targetAbi != 'any' &&
        !targetAbis.contains(artifact.targetAbi)) {
      return false;
    }
    return artifact.buildMode == 'any' ||
        buildModes.contains(artifact.buildMode);
  }

  static bool _matchesHostValue(String artifactVal, String filterVal) =>
      artifactVal == 'any' || filterVal == 'any' || artifactVal == filterVal;

  bool _matchesDebugSymbol(ManifestArtifact artifact) {
    if (!artifact.isDebugSymbol || includeDebugSymbols) return true;
    if (artifact.component == 'ios') return includeIosDsym;
    if (artifact.component == 'windows' || artifact.hostOs == 'windows') {
      return includeWindowsPdbs;
    }
    if (artifact.component == 'macos' || artifact.hostOs == 'macos') {
      return includeMacosDsym;
    }
    return false;
  }

  /// Returns a copy of this filter with the specified overrides.
  ComponentFilter copyWith({
    Set<String>? components,
    Set<String>? targetAbis,
    String? hostOs,
    String? hostArch,
    Set<String>? buildModes,
    bool? includeDebugSymbols,
    bool? includeWindowsPdbs,
    bool? includeMacosDsym,
    bool? includeIosDsym,
    bool? cacheOnly,
    PathFilter? pathFilter,
  }) {
    return ComponentFilter(
      components: components ?? this.components,
      targetAbis: targetAbis ?? this.targetAbis,
      hostOs: hostOs ?? this.hostOs,
      hostArch: hostArch ?? this.hostArch,
      buildModes: buildModes ?? this.buildModes,
      includeDebugSymbols: includeDebugSymbols ?? this.includeDebugSymbols,
      includeWindowsPdbs: includeWindowsPdbs ?? this.includeWindowsPdbs,
      includeMacosDsym: includeMacosDsym ?? this.includeMacosDsym,
      includeIosDsym: includeIosDsym ?? this.includeIosDsym,
      cacheOnly: cacheOnly ?? this.cacheOnly,
      pathFilter: pathFilter ?? this.pathFilter,
    );
  }

  /// Detects the canonical host OS ('linux', 'windows', 'macos', or 'any').
  static String detectHostOs() => switch (Platform.operatingSystem) {
    'linux' => 'linux',
    'windows' => 'windows',
    'macos' => 'macos',
    _ => 'any',
  };

  /// Detects the canonical host CPU architecture ('arm64', 'x64', 'riscv64', or 'any').
  static String detectHostArch() {
    final arch = Platform.version.toLowerCase();
    if (arch.contains('arm64') || arch.contains('aarch64')) return 'arm64';
    if (arch.contains('x64') || arch.contains('x86_64')) return 'x64';
    if (arch.contains('riscv64')) return 'riscv64';
    return 'any';
  }

  static Set<String> _defaultTargetAbisForHost(String hostOs, String hostArch) {
    if (hostOs == 'macos' && hostArch == 'arm64') {
      return {'arm64', 'any'};
    }
    if (hostOs == 'linux' || hostOs == 'windows') {
      return {'arm64', 'x64', 'any'};
    }
    return {'arm64', 'x64', 'arm', 'x86', 'any'};
  }
}
