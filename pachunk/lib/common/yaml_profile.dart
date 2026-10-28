import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_yaml/checked_yaml.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:path/path.dart' as p;

import '../ci/flutter_precacher.dart';
import '../manifest_model.dart';
import '../src/ffi/crypto_ffi.dart';
import '../src/ffi/posix_ffi.dart';
import '../xxh3_128.dart';
import 'component_filter.dart';
import 'fast_path_cache.dart';
import 'progress_view_model.dart';
import 'project_profile.dart';
import 'schema.dart';
import 'tracing.dart';
import 'upstream_artifact_sizer.dart';

part 'yaml_profile.g.dart';

/// Resolves the host `dart` VM executable path, falling back to `'dart'` on `PATH`
/// when running inside a standalone AOT-compiled binary.
String resolveHostDartExecutable([String? executablePath]) {
  final exe = executablePath ?? Platform.resolvedExecutable;
  return p.basenameWithoutExtension(exe).toLowerCase() == 'dart' ? exe : 'dart';
}

/// Declarative multi-host staging path rewrite rule parsed from YAML.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlStagingRewriteRule {
  /// Regular expression matching multi-host staging paths (`$1`=OS, `$2`=arch, `$3`=rest).
  @JsonKey(name: 'match_regex')
  final String matchRegexPattern;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final RegExp matchRegex;

  /// Canonical target path template using capture group `$3`.
  final String targetTemplate;

  /// Optional target path when capture group `$3` is empty.
  final String? emptyRestTarget;

  /// Mapping from raw OS token (e.g. `darwin`, `mac`, `win`) to canonical OS (`macos`, `linux`, `windows`).
  final Map<String, String> osAliases;

  /// Mapping from raw architecture token (e.g. `amd64`, `aarch64`) to canonical arch (`x64`, `arm64`, `riscv64`).
  final Map<String, String> archAliases;

  /// Fallback architecture when capture group `$2` is omitted.
  final String? defaultArch;

  /// Component assigned to rewritten staging artifacts.
  final String component;

  /// Sub-component assigned to rewritten staging artifacts.
  final String? subComponent;

  /// Whether rewritten staging artifacts are required for all installs.
  final bool isRequired;

  /// Whether rewritten staging artifacts are debug symbols.
  final bool isDebugSymbol;

  /// Path prefixes superseded and dropped when at least one staging artifact matches this rule.
  final List<String> supersedePrefixes;

  /// Glob or `re:` patterns superseded and dropped when at least one staging artifact matches this rule.
  final List<String> supersedeGlobs;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final PathFilter supersedeFilter;

  final bool _hasOsNamedGroup;
  final bool _hasArchNamedGroup;
  final bool _hasRestNamedGroup;

  YamlStagingRewriteRule({
    required this.matchRegexPattern,
    required this.targetTemplate,
    this.emptyRestTarget,
    this.osAliases = const {},
    this.archAliases = const {},
    this.defaultArch,
    this.component = 'universal',
    this.subComponent,
    this.isRequired = true,
    this.isDebugSymbol = false,
    this.supersedePrefixes = const [],
    this.supersedeGlobs = const [],
  }) : matchRegex = RegExp(matchRegexPattern),
       supersedeFilter = PathFilter.fromPatterns(supersedeGlobs),
       _hasOsNamedGroup = matchRegexPattern.contains('(?<os>'),
       _hasArchNamedGroup = matchRegexPattern.contains('(?<arch>'),
       _hasRestNamedGroup = matchRegexPattern.contains('(?<rest>');

  factory YamlStagingRewriteRule.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlStagingRewriteRuleFromJson(json);

  Map<String, dynamic> toJson() => _$YamlStagingRewriteRuleToJson(this);

  StagingPathResolution? resolve(String relativePath) {
    final clean = relativePath.replaceAll('\\', '/');
    final match = matchRegex.firstMatch(clean);
    if (match == null) return null;

    final rawOs =
        _extractGroup(match, 'os', 1, hasNamed: _hasOsNamedGroup) ?? 'any';
    final rawArch =
        _extractGroup(match, 'arch', 2, hasNamed: _hasArchNamedGroup) ?? '';
    final rest =
        _extractGroup(match, 'rest', 3, hasNamed: _hasRestNamedGroup) ?? '';

    final hostOs = osAliases[rawOs] ?? rawOs;
    final hostArch = rawArch.isEmpty
        ? (defaultArch ?? 'any')
        : (archAliases[rawArch] ?? rawArch);

    final targetPath = rest.isEmpty && emptyRestTarget != null
        ? emptyRestTarget!
        : targetTemplate
              .replaceAll(r'${rest}', rest)
              .replaceAll(r'$rest', rest)
              .replaceAll(r'$3', rest);

    return (targetPath: targetPath, hostOs: hostOs, hostArch: hostArch);
  }

  static String? _extractGroup(
    RegExpMatch match,
    String groupName,
    int index, {
    required bool hasNamed,
  }) {
    if (hasNamed) return match.namedGroup(groupName);
    return match.groupCount >= index ? match.group(index) : null;
  }
}

/// Declarative canonical path deduplication rule (e.g. dropping legacy precache paths).
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlCanonicalDedupRule {
  /// Optional rule identifier.
  final String? name;

  /// Canonical path prefixes whose presence triggers this deduplication rule.
  final List<String> whenAnyPrefix;

  /// Glob or `re:` patterns of redundant legacy paths to drop when triggered.
  final List<String> dropGlobs;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final PathFilter dropFilter;

  YamlCanonicalDedupRule({
    this.name,
    this.whenAnyPrefix = const [],
    this.dropGlobs = const [],
  }) : dropFilter = PathFilter.fromPatterns(dropGlobs);

  factory YamlCanonicalDedupRule.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlCanonicalDedupRuleFromJson(json);

  Map<String, dynamic> toJson() => _$YamlCanonicalDedupRuleToJson(this);
}

/// Conditional sub-component override within a [YamlTaxonomyRule].
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlSubComponentCondition {
  /// Substrings that must appear in the lowercased path.
  final List<String> contains;

  /// Suffixes that the lowercased path must end with.
  final List<String> endsWith;

  /// Optional requirement on the evaluated `is_debug_symbol` flag.
  final bool? isDebugSymbol;

  /// Match when the artifact is a `.jar` or virtual archive member (`\x1F`).
  final bool? isArchiveOrJar;

  /// Optional requirement on the evaluated `build_mode` (or `!release` negation).
  final String? buildMode;

  /// Sub-component value assigned when this condition matches.
  final String value;

  YamlSubComponentCondition({
    List<String> contains = const [],
    List<String> endsWith = const [],
    this.isDebugSymbol,
    this.isArchiveOrJar,
    this.buildMode,
    required this.value,
  }) : contains = [for (final s in contains) s.toLowerCase()],
       endsWith = [for (final s in endsWith) s.toLowerCase()];

  factory YamlSubComponentCondition.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlSubComponentConditionFromJson(json);

  Map<String, dynamic> toJson() => _$YamlSubComponentConditionToJson(this);

  bool matches({
    required String relativePath,
    required String lower,
    required String fullLower,
    required bool debugSymbol,
    required String buildMode,
  }) {
    if (isDebugSymbol != null && isDebugSymbol != debugSymbol) return false;
    if (isArchiveOrJar != null) {
      final isJarOrArchive =
          lower.endsWith('.jar') || isArchivePath(relativePath);
      if (isArchiveOrJar != isJarOrArchive) return false;
    }
    if (!_matchesBuildMode(buildMode)) return false;
    if (contains.isNotEmpty && !contains.any(fullLower.contains)) return false;
    if (endsWith.isNotEmpty && !endsWith.any(fullLower.endsWith)) return false;
    return true;
  }

  bool _matchesBuildMode(String candidateMode) {
    final expected = buildMode;
    if (expected == null) return true;
    if (expected.startsWith('!')) {
      return candidateMode != expected.substring(1);
    }
    return candidateMode == expected;
  }
}

/// Ordered taxonomy classification rule parsed from `taxonomy_rules`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlTaxonomyRule {
  /// Rule identifier for debugging and auditability.
  final String name;

  /// Lowercase path substrings that disqualify this rule from matching.
  final List<String> excludeContains;

  /// Lowercase path prefixes matched by this rule.
  final List<String> startsWith;

  /// Lowercase path substrings matched by this rule.
  final List<String> contains;

  /// Lowercase path suffixes matched by this rule.
  final List<String> endsWith;

  /// Exact lowercase relative paths matched by this rule.
  final List<String> exact;

  final Set<String> _exactSet;

  /// Optional regular expression pattern matched against the lowercase relative path.
  @JsonKey(name: 'regex')
  final String? regexPattern;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final RegExp? regex;

  /// Catch-all fallback rule matching any path not matched by earlier rules.
  final bool matchAll;

  /// Target component (`universal`, `web`, `android`, `ios`, `macos`, `linux`, `windows`, `fuchsia`).
  final String component;

  /// Default sub-component when no `sub_component_when` entry matches.
  final String? subComponent;

  /// Ordered conditional sub-component overrides.
  final List<YamlSubComponentCondition> subComponentWhen;

  /// Host OS (`any`, `linux`, `macos`, `windows`, or `$infer_os`, `$infer_os_with_ext`, `$infer_host_tuple_os`).
  final String hostOs;

  /// Host architecture (`any`, `x64`, `arm64`, or `$infer_arch`, `$infer_arch_default_x64`, `$infer_host_tuple_arch`).
  final String hostArch;

  /// Target ABI (`any`, `arm64`, `arm`, `x64`, `x86`, or `$infer_android_abi`).
  final String targetAbi;

  /// Build mode (`any`, `debug`, `profile`, `release`, or `$infer_build_mode`, `$infer_android_build_mode`).
  final String buildMode;

  /// Whether matching artifacts are always required regardless of component filters.
  final bool isRequired;

  /// Whether matching artifacts are debug symbols (`true` / `false`).
  final bool isDebugSymbol;

  /// Optional dynamic debug symbol extractor (`$is_pdb` or `$is_dsym`). Overrides `is_debug_symbol` when set.
  final String? isDebugSymbolExpr;

  /// Whether to inherit `host_os` and `host_arch` from `staging_rewrites` when the path matches a staging rule.
  final bool useStagingHost;

  YamlTaxonomyRule({
    required this.name,
    List<String> excludeContains = const [],
    List<String> startsWith = const [],
    List<String> contains = const [],
    List<String> endsWith = const [],
    List<String> exact = const [],
    this.regexPattern,
    this.matchAll = false,
    required this.component,
    this.subComponent,
    this.subComponentWhen = const [],
    this.hostOs = 'any',
    this.hostArch = 'any',
    this.targetAbi = 'any',
    this.buildMode = 'any',
    this.isRequired = false,
    this.isDebugSymbol = false,
    this.isDebugSymbolExpr,
    this.useStagingHost = false,
  }) : excludeContains = [for (final s in excludeContains) s.toLowerCase()],
       startsWith = [for (final s in startsWith) s.toLowerCase()],
       contains = [for (final s in contains) s.toLowerCase()],
       endsWith = [for (final s in endsWith) s.toLowerCase()],
       exact = [for (final s in exact) s.toLowerCase()],
       _exactSet = {for (final s in exact) s.toLowerCase()},
       regex = regexPattern != null
           ? RegExp(regexPattern, caseSensitive: false)
           : null;

  factory YamlTaxonomyRule.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlTaxonomyRuleFromJson(json);

  Map<String, dynamic> toJson() => _$YamlTaxonomyRuleToJson(this);

  bool matches(String fullLower) {
    if (excludeContains.isNotEmpty && excludeContains.any(fullLower.contains)) {
      return false;
    }
    if (matchAll || _exactSet.contains(fullLower)) return true;
    return startsWith.any(fullLower.startsWith) ||
        contains.any(fullLower.contains) ||
        endsWith.any(fullLower.endsWith) ||
        (regex != null && regex!.hasMatch(fullLower));
  }
}

/// Single literal or regex text replacement inside a [YamlTextPatch].
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlTextReplacement {
  /// Exact literal string to search for.
  final String? literal;

  /// Regular expression pattern to search for (supports `$1`, `$2` capture groups in `with`).
  @JsonKey(name: 'regex')
  final String? regexPattern;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final RegExp? regex;

  /// Replacement string.
  @JsonKey(name: 'with')
  final String replacement;

  /// Whether to replace only the first occurrence (`true`) or all occurrences (`false`).
  final bool firstOnly;

  YamlTextReplacement({
    this.literal,
    this.regexPattern,
    required this.replacement,
    this.firstOnly = true,
  }) : regex = regexPattern != null
           ? RegExp(regexPattern, multiLine: true)
           : null;

  factory YamlTextReplacement.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlTextReplacementFromJson(json);

  Map<String, dynamic> toJson() => _$YamlTextReplacementToJson(this);
}

/// Declarative text file patch applied in a synthetic directory during `--trim` ingest.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlTextPatch {
  /// Relative path of the file to patch inside the source directory.
  final String path;

  /// Skip applying this patch if the file already contains this substring.
  final String? skipIfContains;

  /// Ordered list of literal or regex replacements to apply.
  final List<YamlTextReplacement> replacements;

  const YamlTextPatch({
    required this.path,
    this.skipIfContains,
    this.replacements = const [],
  });

  factory YamlTextPatch.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlTextPatchFromJson(json);

  Map<String, dynamic> toJson() => _$YamlTextPatchToJson(this);
}

/// Guard condition (`when:`) for a [YamlPreIngestCommand].
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlWhenCondition {
  /// Require `--trim` to match this boolean when set.
  final bool? trim;

  /// Require `--strip-cache` to match this boolean when set.
  final bool? stripCache;

  /// Require the active ingest strategy (`sealed` or `head`) to match when set.
  final String? strategy;

  const YamlWhenCondition({this.trim, this.stripCache, this.strategy});

  factory YamlWhenCondition.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlWhenConditionFromJson(json);

  Map<String, dynamic> toJson() => _$YamlWhenConditionToJson(this);
}

/// Declarative pre-ingest shell command (`run: |`) executed during `CiManifestBuilder.prepareIngestItems`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlPreIngestCommand {
  /// Unique command identifier (e.g. `compile_flutter_tools_dill`).
  final String name;

  /// Optional execution guard (`trim`, `strip_cache`, `strategy`).
  final YamlWhenCondition? when;

  /// Relative manifest paths synthesized by this command inside `$PACHUNK_SYNTHETIC_DIR`.
  final List<String> outputs;

  /// Multi-line POSIX shell script (`sh -c`) executed with working directory `$PACHUNK_SOURCE_DIR`.
  ///
  /// Injected environment variables: `PACHUNK_SOURCE_DIR` (`SOURCE_DIR`),
  /// `PACHUNK_SYNTHETIC_DIR` (`SYNTHETIC_DIR`), `PACHUNK_VERSION` (`VERSION`),
  /// `PACHUNK_STRATEGY`, `PACHUNK_TRIM`, `PACHUNK_STRIP_CACHE`, `PACHUNK_DART_EXECUTABLE`.
  final String run;

  /// Optional multi-line PowerShell script executed on Windows instead of `run`.
  final String? runWindows;

  const YamlPreIngestCommand({
    required this.name,
    this.when,
    this.outputs = const [],
    required this.run,
    this.runWindows,
  });

  factory YamlPreIngestCommand.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlPreIngestCommandFromJson(json);

  Map<String, dynamic> toJson() => _$YamlPreIngestCommandToJson(this);

  bool shouldRun({
    required bool trim,
    required bool stripCache,
    required IngestStrategy strategy,
  }) {
    if (when?.trim != null && when!.trim != trim) return false;
    if (when?.stripCache != null && when!.stripCache != stripCache) {
      return false;
    }
    if (when?.strategy != null &&
        when!.strategy!.toLowerCase() != strategy.name.toLowerCase()) {
      return false;
    }
    return true;
  }
}

/// Declarative post-sync generated local artifact rule (e.g. JIT snapshot warmup).
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlGeneratedArtifactRule {
  /// Rule identifier.
  final String name;

  /// Relative path of the generated output artifact inside `$PACHUNK_TARGET_DIR`.
  final String outputPath;

  /// Optional relative path of an input file that must exist before running this rule.
  final String? requiredInputPath;

  /// Glob or `re:` patterns of updated manifest artifacts that invalidate the generated file.
  final List<String> invalidateOnUpdateGlobs;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final PathFilter invalidateOnUpdateFilter;

  /// Whether to hash and record the generated file in `.fast_cache.fb` after warmup.
  final bool recordInFastCache;

  /// Whether to preserve the generated file across Zero-CAS orphan cleanup.
  final bool preserveAcrossCleanup;

  /// Multi-line POSIX shell script (`sh -c`) executed with working directory `$PACHUNK_TARGET_DIR`.
  ///
  /// Injected environment variables: `PACHUNK_TARGET_DIR` (`TARGET_DIR`),
  /// `PACHUNK_OUTPUT_PATH` (`OUTPUT_PATH`, `OUTPUT_FILE`).
  final String run;

  /// Optional multi-line PowerShell script executed on Windows instead of `run`.
  final String? runWindows;

  YamlGeneratedArtifactRule({
    String? name,
    required this.outputPath,
    this.requiredInputPath,
    this.invalidateOnUpdateGlobs = const [],
    this.recordInFastCache = true,
    this.preserveAcrossCleanup = true,
    required this.run,
    this.runWindows,
  }) : name = name ?? outputPath,
       invalidateOnUpdateFilter = PathFilter.fromPatterns(
         invalidateOnUpdateGlobs,
       );

  factory YamlGeneratedArtifactRule.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlGeneratedArtifactRuleFromJson(json);

  Map<String, dynamic> toJson() => _$YamlGeneratedArtifactRuleToJson(this);
}

/// Manifest detection markers inside `detection.manifest_markers`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlManifestMarkersSection {
  /// Whether a non-empty `manifest.engineRevision` identifies this profile.
  final bool hasEngineRevision;

  /// Exact manifest artifact paths that identify this profile.
  final List<String> exactPaths;

  /// Manifest artifact path prefixes that identify this profile.
  final List<String> pathPrefixes;

  const YamlManifestMarkersSection({
    this.hasEngineRevision = false,
    this.exactPaths = const [],
    this.pathPrefixes = const [],
  });

  factory YamlManifestMarkersSection.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlManifestMarkersSectionFromJson(json);

  Map<String, dynamic> toJson() => _$YamlManifestMarkersSectionToJson(this);
}

/// Directory and manifest detection heuristics inside `detection`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlDetectionSection {
  /// Relative file or directory paths whose presence in a target directory auto-selects this profile.
  final List<String> rootMarkers;

  /// Heuristics for auto-selecting this profile from a `ReleaseManifest`.
  final YamlManifestMarkersSection manifestMarkers;

  const YamlDetectionSection({
    this.rootMarkers = const [],
    this.manifestMarkers = const YamlManifestMarkersSection(),
  });

  factory YamlDetectionSection.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlDetectionSectionFromJson(json);

  Map<String, dynamic> toJson() => _$YamlDetectionSectionToJson(this);
}

/// Well-known paths and metadata files inside `paths`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlPathsSection {
  /// Relative directory roots treated as tool caches (used by `--cache-only` and `isCachePath`).
  final List<String> cacheRoots;

  /// Directories that must still be traversed during `--trim` ingest even when parent directories are filtered.
  final List<String> extraScanDirs;

  /// Exact relative paths of completion stamp/sentinel files committed last during Zero-CAS upgrade.
  final List<String> sentinelExact;

  /// Filename suffixes (e.g. `.stamp`) treated as completion sentinel files.
  final List<String> sentinelSuffixes;

  /// Internal metadata filenames in the installation root preserved across Zero-CAS orphan cleanup.
  final List<String> internalMetadataFiles;

  /// Relative file paths of upgrade lockfiles acquired in order with FileMode.append and preserved across cleanup.
  final List<String> upgradeLockFiles;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final Set<String> extraScanDirSet;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final Set<String> sentinelExactSet;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final Set<String> internalMetadataFileSet;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final Set<String> upgradeLockFileSet;

  YamlPathsSection({
    List<String>? cacheRoots,
    this.extraScanDirs = const [],
    this.sentinelExact = const [],
    List<String>? sentinelSuffixes,
    List<String>? internalMetadataFiles,
    List<String>? upgradeLockFiles,
  }) : cacheRoots = cacheRoots ?? const ['cache'],
       sentinelSuffixes = sentinelSuffixes ?? const ['.stamp'],
       internalMetadataFiles =
           internalMetadataFiles ??
           const [
             '.version_manifest.fb',
             '.version_manifest.fb.zst',
             '.fast_cache.fb',
             '.fast_cache.json',
             '.version',
             '.flutter_components.json',
           ],
       upgradeLockFiles = upgradeLockFiles ?? const ['.flutter_patch.lock'],
       extraScanDirSet = extraScanDirs.toSet(),
       sentinelExactSet = sentinelExact.toSet(),
       internalMetadataFileSet =
           (internalMetadataFiles ??
                   const [
                     '.version_manifest.fb',
                     '.version_manifest.fb.zst',
                     '.fast_cache.fb',
                     '.fast_cache.json',
                     '.version',
                     '.flutter_components.json',
                   ])
               .map((s) => s.replaceAll(RegExp(r'/+$'), ''))
               .toSet(),
       upgradeLockFileSet = (upgradeLockFiles ?? const ['.flutter_patch.lock'])
           .map(
             (s) => p.posix
                 .normalize(s.replaceAll('\\', '/'))
                 .replaceAll(RegExp(r'/+$'), ''),
           )
           .where(
             (s) =>
                 s.isNotEmpty && s != '.' && !s.startsWith('../') && s != '..',
           )
           .toSet();

  factory YamlPathsSection.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlPathsSectionFromJson(json);

  Map<String, dynamic> toJson() => _$YamlPathsSectionToJson(this);
}

/// Tri-Path routing configuration inside `routing`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlRoutingSection {
  /// Archive extensions unrolled into virtual member entries (`\x1F`).
  final List<String> archiveExtensions;

  /// Whole-file Zstd blob extensions (`RoutingType.blob`).
  final List<String> blobExtensions;

  /// Whether to inspect the first 64 header bytes for ELF, Mach-O, PE/COFF, or Wasm magic bytes.
  final bool detectExecutableMagic;

  /// Lowercase extensions routed through Zucchini/FastCDC (`RoutingType.normalizedCdc`).
  final List<String> normalizedCdcExtensions;

  /// Lowercase path substrings routed through `RoutingType.normalizedCdc`.
  final List<String> normalizedCdcContains;

  /// Lowercase path suffixes routed through `RoutingType.normalizedCdc`.
  final List<String> normalizedCdcEndsWith;

  /// Glob or `re:` patterns routed through `RoutingType.normalizedCdc`.
  final List<String> normalizedCdcGlobs;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final PathFilter normalizedCdcGlobFilter;

  YamlRoutingSection({
    List<String>? archiveExtensions,
    List<String>? blobExtensions,
    this.detectExecutableMagic = true,
    List<String>? normalizedCdcExtensions,
    List<String>? normalizedCdcContains,
    this.normalizedCdcEndsWith = const [],
    this.normalizedCdcGlobs = const [],
  }) : archiveExtensions = archiveExtensions ?? const ['.jar', '.zip'],
       blobExtensions = blobExtensions ?? const ['.pdb', '.sym', '.symbols'],
       normalizedCdcExtensions =
           normalizedCdcExtensions ??
           const [
             '.dll',
             '.exe',
             '.so',
             '.dylib',
             '.mach-o',
             '.dex',
             '.dsym',
             '.wasm',
           ],
       normalizedCdcContains =
           normalizedCdcContains ?? const ['.so.', '.dsym/'],
       normalizedCdcGlobFilter = PathFilter.fromPatterns(normalizedCdcGlobs);

  factory YamlRoutingSection.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlRoutingSectionFromJson(json);

  Map<String, dynamic> toJson() => _$YamlRoutingSectionToJson(this);
}

/// Profile-specific filter overrides inside `filter_overrides`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlFilterOverridesSection {
  /// Exact manifest paths always included regardless of component filter.
  final List<String> alwaysIncludeExact;

  /// Manifest path prefixes always included regardless of component filter.
  final List<String> alwaysIncludePrefixes;

  /// Staging path prefixes whose resolved `host_os`/`host_arch` must match the active `ComponentFilter`.
  final List<String> verifyStagingHostPrefixes;

  /// Path prefixes reclassified on the fly when manifest `host_os` or `host_arch` is `any`.
  final List<String> reclassifyWhenHostAnyPrefixes;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final Set<String> alwaysIncludeExactSet;

  YamlFilterOverridesSection({
    this.alwaysIncludeExact = const [],
    this.alwaysIncludePrefixes = const [],
    this.verifyStagingHostPrefixes = const [],
    this.reclassifyWhenHostAnyPrefixes = const [],
  }) : alwaysIncludeExactSet = alwaysIncludeExact.toSet();

  factory YamlFilterOverridesSection.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlFilterOverridesSectionFromJson(json);

  Map<String, dynamic> toJson() => _$YamlFilterOverridesSectionToJson(this);
}

/// Default path filter lists inside `filters`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlFiltersSection {
  /// Default gitignore-style exclude/include patterns (`!` re-includes) applied during ingest.
  final List<String> ingestDefault;

  /// Additional exclude/include patterns applied when `--strip-cache` is enabled.
  final List<String> ingestStripCache;

  /// Additional exclude/include patterns applied when `--trim` is enabled.
  final List<String> ingestTrim;

  /// Default exclude/include patterns applied on the client during Zero-CAS sync.
  final List<String> clientDefault;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final PathFilter ingestDefaultFilter;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final PathFilter ingestStripCacheFilter;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final PathFilter ingestTrimFilter;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final PathFilter ingestTrimStripCacheFilter;

  @JsonKey(includeFromJson: false, includeToJson: false)
  final PathFilter clientDefaultFilter;

  YamlFiltersSection({
    this.ingestDefault = const [],
    this.ingestStripCache = const [],
    this.ingestTrim = const [],
    this.clientDefault = const [],
  }) : ingestDefaultFilter = PathFilter.fromPatterns(ingestDefault),
       ingestStripCacheFilter = PathFilter.fromPatterns(ingestDefault)
           .addPatterns(ingestStripCache),
       ingestTrimFilter = PathFilter.fromPatterns(ingestDefault)
           .addPatterns(ingestTrim),
       ingestTrimStripCacheFilter = PathFilter.fromPatterns(ingestDefault)
           .addPatterns(ingestTrim)
           .addPatterns(ingestStripCache),
       clientDefaultFilter = PathFilter.fromPatterns(clientDefault);

  factory YamlFiltersSection.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlFiltersSectionFromJson(json);

  Map<String, dynamic> toJson() => _$YamlFiltersSectionToJson(this);
}

/// Declarative trim-mode mutations and pre-ingest commands inside `trim_mutations`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
)
class YamlTrimMutationsSection {
  /// 0-byte stub files synthesized in `$PACHUNK_SYNTHETIC_DIR` when `--trim` is active.
  final List<String> syntheticEmptyFiles;

  /// Relative paths stripped from the final manifest when `--trim` is active (e.g. `.dill` intermediate after `.snapshot` compilation).
  final List<String> stripManifestPaths;

  /// Declarative literal/regex text patches applied in `$PACHUNK_SYNTHETIC_DIR` when `--trim` is active.
  final List<YamlTextPatch> textPatches;

  /// Pre-ingest shell commands (`run: |`) executed in `$PACHUNK_SOURCE_DIR`.
  ///
  /// Injected environment variables: `PACHUNK_SOURCE_DIR` (`SOURCE_DIR`),
  /// `PACHUNK_SYNTHETIC_DIR` (`SYNTHETIC_DIR`), `PACHUNK_VERSION` (`VERSION`),
  /// `PACHUNK_STRATEGY`, `PACHUNK_TRIM`, `PACHUNK_STRIP_CACHE`, `PACHUNK_DART_EXECUTABLE`.
  final List<YamlPreIngestCommand> preIngestCommands;

  const YamlTrimMutationsSection({
    this.syntheticEmptyFiles = const [],
    this.stripManifestPaths = const [],
    this.textPatches = const [],
    this.preIngestCommands = const [],
  });

  factory YamlTrimMutationsSection.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlTrimMutationsSectionFromJson(json);

  Map<String, dynamic> toJson() => _$YamlTrimMutationsSectionToJson(this);
}

/// Parsed, immutable specification of a declarative YAML [ProjectProfile].
///
/// Deserialized via `package:checked_yaml` + `package:json_serializable` with
/// `disallowUnrecognizedKeys: true`, `checked: true`, and `createJsonSchema: true`.
@JsonSerializable(
  anyMap: true,
  checked: true,
  disallowUnrecognizedKeys: true,
  fieldRename: FieldRename.snake,
  createJsonSchema: true,
)
class YamlProfileSpec {
  /// Draft 2020-12 JSON Schema generated directly from [YamlProfileSpec] by `package:json_serializable`.
  static Map<String, dynamic> get jsonSchema => _$YamlProfileSpecJsonSchema;

  /// Unique profile identifier (e.g. `flutter`).
  final String id;

  /// Human-readable profile description.
  final String name;

  /// Optional upstream telemetry provider (`flutter_gcs_precache` or `null`).
  final String? upstreamTelemetry;

  /// Optional default FastCDC chunking profile name (`t0`, `c32k`, `c24k`, `c16k`, `c12k`, `c8k`, `c4k`, `c2k`).
  final String? cdcProfile;

  /// Resolved [FastCdcConfig] for [cdcProfile], or `null` when [cdcProfile] is omitted.
  @JsonKey(includeFromJson: false, includeToJson: false)
  final FastCdcConfig? fastCdcConfig;

  /// Directory and manifest auto-detection markers.
  final YamlDetectionSection detection;

  /// Cache roots, completion sentinels, and internal metadata files.
  final YamlPathsSection paths;

  /// Tri-Path routing configuration (`archive`, `blob`, `normalizedCdc`, `cdc`).
  final YamlRoutingSection routing;

  /// Multi-host staging directory rewrite and supersede rules.
  final List<YamlStagingRewriteRule> stagingRewrites;

  /// Canonical path deduplication rules.
  final List<YamlCanonicalDedupRule> canonicalDedupRules;

  /// ComponentFilter override and reclassification rules.
  final YamlFilterOverridesSection filterOverrides;

  /// Ordered artifact taxonomy classification rules (first match wins; falls back to `ConventionArtifactClassifier`).
  final List<YamlTaxonomyRule> taxonomyRules;

  /// Default gitignore-style path filters for ingest and client sync.
  final YamlFiltersSection filters;

  /// Trim-mode file mutations, text patches, and `pre_ingest_commands`.
  final YamlTrimMutationsSection trimMutations;

  /// Post-sync generated local artifacts (e.g. JIT snapshot warmup commands) with `PACHUNK_TARGET_DIR` and `PACHUNK_OUTPUT_PATH`.
  final List<YamlGeneratedArtifactRule> generatedArtifacts;

  YamlProfileSpec({
    required this.id,
    String? name,
    this.upstreamTelemetry,
    this.cdcProfile,
    YamlDetectionSection? detection,
    YamlPathsSection? paths,
    YamlRoutingSection? routing,
    this.stagingRewrites = const [],
    this.canonicalDedupRules = const [],
    YamlFilterOverridesSection? filterOverrides,
    this.taxonomyRules = const [],
    YamlFiltersSection? filters,
    YamlTrimMutationsSection? trimMutations,
    this.generatedArtifacts = const [],
  }) : name = name ?? id,
       fastCdcConfig = _resolveCdcProfile(cdcProfile),
       detection = detection ?? const YamlDetectionSection(),
       paths = paths ?? YamlPathsSection(),
       routing = routing ?? YamlRoutingSection(),
       filterOverrides = filterOverrides ?? YamlFilterOverridesSection(),
       filters = filters ?? YamlFiltersSection(),
       trimMutations = trimMutations ?? const YamlTrimMutationsSection();

  static FastCdcConfig? _resolveCdcProfile(String? cdcProfile) {
    if (cdcProfile == null) return null;
    final config = FastCdcConfig.namedProfiles[cdcProfile];
    if (config == null) {
      throw ArgumentError.value(
        cdcProfile,
        'cdcProfile',
        'Unknown FastCDC profile "$cdcProfile". Allowed profiles: '
            '${FastCdcConfig.namedProfiles.keys.join(', ')}.',
      );
    }
    return config;
  }

  factory YamlProfileSpec.fromJson(Map<dynamic, dynamic> json) =>
      _$YamlProfileSpecFromJson(json);

  Map<String, dynamic> toJson() => _$YamlProfileSpecToJson(this);

  /// Parses and validates a [YamlProfileSpec] from a YAML document string using
  /// `package:checked_yaml` + `package:json_serializable`.
  factory YamlProfileSpec.fromYamlString(String yamlContent, {Uri? sourceUrl}) {
    return checkedYamlDecode(
      yamlContent,
      (m) => YamlProfileSpec.fromJson(m!),
      sourceUrl: sourceUrl,
    );
  }

  /// Evaluates which `staging_rewrites` and `canonical_dedup_rules` are active
  /// for the given set of relative paths and returns a predicate identifying
  /// superseded/deduplicated non-staging paths to drop.
  bool Function(String path) buildSupersededPathDropper(
    Iterable<String> allPaths,
  ) {
    final supersededPrefixes = <String>{};
    final dropFilters = <PathFilter>[];
    final hasStagingMatch = _collectStagingSupersedes(
      allPaths,
      supersededPrefixes,
      dropFilters,
    );
    _collectCanonicalDedupFilters(allPaths, dropFilters);

    return (String path) {
      if (hasStagingMatch && supersededPrefixes.any(path.startsWith)) {
        return true;
      }
      return dropFilters.any((f) => f.isIgnored(path));
    };
  }

  bool _collectStagingSupersedes(
    Iterable<String> allPaths,
    Set<String> supersededPrefixes,
    List<PathFilter> dropFilters,
  ) {
    var hasMatch = false;
    for (final path in allPaths) {
      for (final rule in stagingRewrites) {
        if (rule.resolve(path) == null) continue;
        hasMatch = true;
        supersededPrefixes.addAll(rule.supersedePrefixes);
        if (rule.supersedeFilter.isNotEmpty) {
          dropFilters.add(rule.supersedeFilter);
        }
      }
    }
    return hasMatch;
  }

  void _collectCanonicalDedupFilters(
    Iterable<String> allPaths,
    List<PathFilter> dropFilters,
  ) {
    for (final dedup in canonicalDedupRules) {
      if (dedup.dropFilter.isNotEmpty &&
          allPaths.any((p) => dedup.whenAnyPrefix.any(p.startsWith))) {
        dropFilters.add(dedup.dropFilter);
      }
    }
  }
}

/// Executes a multi-line YAML command (`run:` / `run_windows:`) in [workingDirectory].
Future<ProcessResult> runYamlCommand({
  required String runScript,
  String? runWindowsScript,
  required String workingDirectory,
  required Map<String, String> environment,
  Duration timeout = const Duration(minutes: 5),
}) async {
  if (Platform.isWindows && runWindowsScript != null) {
    return Process.run(
      'powershell',
      ['-NoProfile', '-NonInteractive', '-Command', runWindowsScript],
      workingDirectory: workingDirectory,
      environment: environment,
    ).timeout(timeout);
  }
  final effectiveEnv = Platform.isWindows
      ? _normalizeWindowsEnv(environment)
      : environment;
  return Process.run(
    Platform.isWindows ? 'bash' : '/bin/sh',
    ['-c', runScript],
    workingDirectory: workingDirectory,
    environment: effectiveEnv,
  ).timeout(timeout);
}

Map<String, String> _normalizeWindowsEnv(Map<String, String> environment) => {
  for (final entry in environment.entries)
    entry.key: _isPathEnvKey(entry.key)
        ? entry.value.replaceAll('\\', '/')
        : entry.value,
};

bool _isPathEnvKey(String key) =>
    key.startsWith('PACHUNK_') ||
    key.endsWith('_DIR') ||
    key.endsWith('_PATH') ||
    key.endsWith('_FILE');

/// Data-driven [ArtifactClassifier] backed by a [YamlProfileSpec].
class YamlArtifactClassifier implements ArtifactClassifier {
  final YamlProfileSpec? _spec;

  const YamlArtifactClassifier(YamlProfileSpec this._spec);
  const YamlArtifactClassifier.deferred() : _spec = null;

  YamlProfileSpec get spec => _spec!;

  @override
  String get id => spec.id;

  @override
  RoutingType classifyRoutingType(
    String relativePath, {
    Uint8List? headerBytes,
  }) {
    final targetPath = isArchivePath(relativePath)
        ? decodeArchivePath(relativePath).internalPath
        : relativePath;
    final lower = targetPath.toLowerCase();
    final routing = spec.routing;

    if (!isArchivePath(relativePath) &&
        routing.archiveExtensions.any(lower.endsWith)) {
      return RoutingType.archive;
    }
    if (isKnownTextOrSourcePath(targetPath)) return RoutingType.cdc;
    // Match blob_extensions (.pdb, .sym, .symbols) BEFORE detectExecutableMagic.
    if (routing.blobExtensions.any(lower.endsWith)) return RoutingType.blob;
    if (routing.detectExecutableMagic &&
        headerBytes != null &&
        hasBinaryExecutableMagic(headerBytes)) {
      return RoutingType.normalizedCdc;
    }
    if (_matchesNormalizedCdcRules(routing, lower)) {
      return RoutingType.normalizedCdc;
    }
    return RoutingType.cdc;
  }

  static bool _matchesNormalizedCdcRules(
    YamlRoutingSection routing,
    String lower,
  ) =>
      routing.normalizedCdcExtensions.any(lower.endsWith) ||
      routing.normalizedCdcContains.any(lower.contains) ||
      routing.normalizedCdcEndsWith.any(lower.endsWith) ||
      (routing.normalizedCdcGlobFilter.isNotEmpty &&
          routing.normalizedCdcGlobFilter.isIgnored(lower));

  @override
  StagingPathResolution? resolveStagingPath(String relativePath) {
    final clean = relativePath.replaceAll('\\', '/');
    for (final rule in spec.stagingRewrites) {
      final resolved = rule.resolve(clean);
      if (resolved != null) return resolved;
    }
    return null;
  }

  @override
  ArtifactClassification classifyArtifact(String relativePath) {
    final effectivePath = isArchivePath(relativePath)
        ? decodeArchivePath(relativePath).archivePath
        : relativePath;
    final lower = effectivePath.toLowerCase();
    final fullLower = effectivePath.replaceAll('\\', '/').toLowerCase();

    for (final rule in spec.taxonomyRules) {
      if (rule.matches(fullLower)) {
        return _evaluateRule(rule, effectivePath, lower, fullLower);
      }
    }

    return const ConventionArtifactClassifier().classifyArtifact(effectivePath);
  }

  ArtifactClassification _evaluateRule(
    YamlTaxonomyRule rule,
    String relativePath,
    String lower,
    String fullLower,
  ) {
    final staging = rule.useStagingHost
        ? resolveStagingPath(relativePath)
        : null;
    final targetAbi = _evalTargetAbi(rule.targetAbi, fullLower);
    final buildMode = _evalBuildMode(rule.buildMode, fullLower, targetAbi);
    final hostOs = (staging != null && staging.hostOs != 'any')
        ? staging.hostOs
        : _evalHostOs(rule.hostOs, fullLower);
    final hostArch = (staging != null && staging.hostArch != 'any')
        ? staging.hostArch
        : _evalHostArch(rule.hostArch, fullLower);
    final isDebugSymbol = _evalDebugSymbol(rule, lower, fullLower);
    final subComponent = _resolveSubComponent(
      rule: rule,
      relativePath: relativePath,
      lower: lower,
      fullLower: fullLower,
      isDebugSymbol: isDebugSymbol,
      buildMode: buildMode,
    );

    return (
      component: rule.component,
      subComponent: subComponent,
      hostOs: hostOs,
      hostArch: hostArch,
      targetAbi: targetAbi,
      buildMode: buildMode,
      isRequired: rule.isRequired,
      isDebugSymbol: isDebugSymbol,
    );
  }

  static bool _evalDebugSymbol(
    YamlTaxonomyRule rule,
    String lower,
    String fullLower,
  ) => switch (rule.isDebugSymbolExpr) {
    r'$is_pdb' => lower.endsWith('.pdb') || fullLower.endsWith('.pdb'),
    r'$is_dsym' =>
      lower.endsWith('.dsym') ||
          lower.contains('.dsym/') ||
          fullLower.endsWith('.dsym') ||
          fullLower.contains('.dsym/'),
    _ => rule.isDebugSymbol,
  };

  static String? _resolveSubComponent({
    required YamlTaxonomyRule rule,
    required String relativePath,
    required String lower,
    required String fullLower,
    required bool isDebugSymbol,
    required String buildMode,
  }) {
    for (final cond in rule.subComponentWhen) {
      if (cond.matches(
        relativePath: relativePath,
        lower: lower,
        fullLower: fullLower,
        debugSymbol: isDebugSymbol,
        buildMode: buildMode,
      )) {
        return cond.value;
      }
    }
    return rule.subComponent;
  }

  static String _evalHostOs(String expr, String s) => switch (expr) {
    r'$infer_os' => _inferOs(s, includeWinExtensions: false),
    r'$infer_os_with_ext' => _inferOs(s, includeWinExtensions: true),
    r'$infer_host_tuple_os' => _inferHostTupleOs(s),
    _ => expr,
  };

  static String _inferOs(String s, {required bool includeWinExtensions}) {
    if (s.contains('darwin') || s.contains('macos')) return 'macos';
    if (s.contains('linux')) return 'linux';
    if (s.contains('windows')) return 'windows';
    if (includeWinExtensions && (s.contains('.bat') || s.contains('.exe'))) {
      return 'windows';
    }
    return 'any';
  }

  static String _inferHostTupleOs(String s) {
    if (s.contains('linux-x64') || s.contains('linux-arm64')) return 'linux';
    if (s.contains('windows-x64') || s.contains('windows-arm64')) {
      return 'windows';
    }
    if (s.contains('darwin-x64') || s.contains('darwin-arm64')) return 'macos';
    return 'any';
  }

  static String _evalHostArch(String expr, String s) => switch (expr) {
    r'$infer_arch' => _inferArch(s, defaultArch: 'any'),
    r'$infer_arch_default_x64' => _inferArch(s, defaultArch: 'x64'),
    r'$infer_host_tuple_arch' => _inferHostTupleArch(s),
    _ => expr,
  };

  static String _inferArch(String s, {required String defaultArch}) {
    if (s.contains('arm64') || s.contains('aarch64')) return 'arm64';
    if (s.contains('x64') || s.contains('x86_64')) return 'x64';
    return defaultArch;
  }

  static String _inferHostTupleArch(String s) {
    if (s.contains('linux-x64') || s.contains('windows-x64')) return 'x64';
    if (s.contains('linux-arm64') ||
        s.contains('windows-arm64') ||
        s.contains('darwin-arm64')) {
      return 'arm64';
    }
    return 'any';
  }

  static String _evalTargetAbi(String expr, String s) {
    if (expr != r'$infer_android_abi') return expr;
    if (s.contains('android-arm64') || s.contains('arm64-v8a')) return 'arm64';
    if (s.contains('android-x64') || s.contains('x86_64')) return 'x64';
    if (s.contains('android-arm') || s.contains('armeabi-v7a')) return 'arm';
    if (s.contains('android-x86')) return 'x86';
    return 'any';
  }

  static bool _hasModeToken(String s, String mode) =>
      s.contains('-$mode') ||
      s.contains('/$mode/') ||
      s.contains('_$mode') ||
      s.startsWith('$mode/') ||
      s.endsWith('/$mode');

  static String _inferModeFromTokens(String s) {
    if (_hasModeToken(s, 'profile')) return 'profile';
    if (_hasModeToken(s, 'release')) return 'release';
    if (_hasModeToken(s, 'debug')) return 'debug';
    return 'any';
  }

  static String _evalBuildMode(String expr, String s, String targetAbi) {
    if (expr == r'$infer_build_mode') {
      return _inferModeFromTokens(s);
    }
    if (expr == r'$infer_android_build_mode') {
      final mode = _inferModeFromTokens(s);
      if (mode != 'any') return mode;
      return targetAbi != 'any' ? 'debug' : 'any';
    }
    return expr;
  }

  @override
  bool isCachePath(String relativePath) {
    final clean = relativePath.replaceAll('\\', '/');
    return spec.paths.cacheRoots.any(
      (root) => clean == root || clean.startsWith('$root/'),
    );
  }

  @override
  bool isSentinelPath(String relativePath) {
    final clean = relativePath.replaceAll('\\', '/');
    return spec.paths.sentinelExactSet.contains(clean) ||
        spec.paths.sentinelSuffixes.any(clean.endsWith);
  }

  @override
  bool? checkPathFilterOverride(
    ManifestArtifact artifact,
    ComponentFilter filter,
  ) {
    final effectivePath = isArchivePath(artifact.path)
        ? decodeArchivePath(artifact.path).archivePath
        : artifact.path;
    final overrides = spec.filterOverrides;
    if (overrides.alwaysIncludeExactSet.contains(effectivePath) ||
        overrides.alwaysIncludePrefixes.any(effectivePath.startsWith)) {
      return true;
    }

    if (overrides.verifyStagingHostPrefixes.any(effectivePath.startsWith)) {
      final staging = resolveStagingPath(effectivePath);
      if (staging != null && !_matchesStagingHost(staging, filter)) {
        return false;
      }
    }

    if (overrides.reclassifyWhenHostAnyPrefixes.any(effectivePath.startsWith) &&
        (artifact.hostOs == 'any' || artifact.hostArch == 'any')) {
      final reclass = classifyArtifact(effectivePath);
      if (!_matchesReclassifiedArtifact(reclass, filter)) {
        return false;
      }
    }

    return null;
  }

  static bool _matchesStagingHost(
    StagingPathResolution staging,
    ComponentFilter filter,
  ) =>
      _matchesHostField(staging.hostOs, filter.hostOs) &&
      _matchesHostField(staging.hostArch, filter.hostArch);

  static bool _matchesReclassifiedArtifact(
    ArtifactClassification reclass,
    ComponentFilter filter,
  ) {
    if (!_matchesHostField(reclass.hostOs, filter.hostOs)) return false;
    if (!_matchesHostField(reclass.hostArch, filter.hostArch)) return false;
    return reclass.isRequired ||
        reclass.component == 'universal' ||
        filter.components.contains(reclass.component);
  }

  static bool _matchesHostField(String value, String filterValue) =>
      value == 'any' || filterValue == 'any' || value == filterValue;
}

/// Data-driven [IngestHooks] backed by a [YamlProfileSpec].
class YamlIngestHooks implements IngestHooks {
  final YamlProfileSpec? _spec;
  final YamlArtifactClassifier? _classifier;

  const YamlIngestHooks(
    YamlProfileSpec this._spec,
    YamlArtifactClassifier this._classifier,
  );
  const YamlIngestHooks.deferred() : _spec = null, _classifier = null;

  YamlProfileSpec get spec => _spec!;
  YamlArtifactClassifier get classifier => _classifier!;

  @override
  Set<String> get extraScanDirectories => spec.paths.extraScanDirSet;

  @override
  PathFilter defaultFilter({required bool trim, required bool stripCache}) {
    final f = spec.filters;
    if (trim) {
      return stripCache ? f.ingestTrimStripCacheFilter : f.ingestTrimFilter;
    }
    return stripCache ? f.ingestStripCacheFilter : f.ingestDefaultFilter;
  }

  @override
  bool isPathAllowed(
    String relPath, {
    required bool trim,
    required bool stripCache,
    bool isDirectory = false,
    PathFilter? filter,
  }) {
    if (relPath.isEmpty) return false;
    final normalized = relPath.replaceAll('\\', '/');
    if (isDirectory &&
        (normalized == '.dart_tool' || normalized.startsWith('.dart_tool/'))) {
      return false;
    }
    return defaultFilter(
      trim: trim,
      stripCache: stripCache,
    ).merge(filter).isAllowed(normalized, isDirectory: isDirectory);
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
    final relPathToEntity = <String, FileSystemEntity>{};
    final stagingEntities = <String, FileSystemEntity>{};

    for (final entity in scannedEntities) {
      final relPath = entity.path.substring(prefixLength).replaceAll('\\', '/');
      if (classifier.resolveStagingPath(relPath) != null) {
        stagingEntities[relPath] = entity;
      } else {
        relPathToEntity[relPath] = entity;
      }
    }

    final shouldDrop = spec.buildSupersededPathDropper([
      ...relPathToEntity.keys,
      ...stagingEntities.keys,
    ]);
    relPathToEntity.removeWhere((key, _) => shouldDrop(key));

    if (trim) {
      _applyTrimMutations(
        sourceDir: sourceDir,
        ensureSyntheticDir: ensureSyntheticDir,
        relPathToEntity: relPathToEntity,
      );
    }

    if (spec.trimMutations.preIngestCommands.isNotEmpty) {
      await _runPreIngestCommands(
        sourceDir: sourceDir,
        version: version,
        channel: channel,
        trim: trim,
        stripCache: stripCache,
        strategy: strategy,
        ensureSyntheticDir: ensureSyntheticDir,
        relPathToEntity: relPathToEntity,
      );
    }

    return _buildSortedIngestFileItems(relPathToEntity, stagingEntities);
  }

  void _applyTrimMutations({
    required Directory sourceDir,
    required Directory Function() ensureSyntheticDir,
    required Map<String, FileSystemEntity> relPathToEntity,
  }) {
    final mutations = spec.trimMutations;
    final syntheticDir = ensureSyntheticDir();

    for (final stubRel in mutations.syntheticEmptyFiles) {
      final stubFile = File(sanitizeRelativePath(syntheticDir.path, stubRel))
        ..parent.createSync(recursive: true);
      if (!stubFile.existsSync()) stubFile.writeAsBytesSync(Uint8List(0));
      relPathToEntity[stubRel] = stubFile;
    }

    for (final patch in mutations.textPatches) {
      _applySingleTextPatch(
        sourceDir: sourceDir,
        syntheticDir: syntheticDir,
        patch: patch,
        relPathToEntity: relPathToEntity,
      );
    }

    mutations.stripManifestPaths.forEach(relPathToEntity.remove);
  }

  static void _applySingleTextPatch({
    required Directory sourceDir,
    required Directory syntheticDir,
    required YamlTextPatch patch,
    required Map<String, FileSystemEntity> relPathToEntity,
  }) {
    final srcFile = File(sanitizeRelativePath(sourceDir.path, patch.path));
    if (!srcFile.existsSync()) return;
    var content = srcFile.readAsStringSync();
    if (patch.skipIfContains != null &&
        content.contains(patch.skipIfContains!)) {
      return;
    }
    for (final rep in patch.replacements) {
      content = applyTextReplacement(content, rep);
    }
    final synthFile = File(sanitizeRelativePath(syntheticDir.path, patch.path))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(content);
    if (!Platform.isWindows) {
      try {
        PosixFfi.chmod(synthFile.path, srcFile.statSync().mode);
      } catch (_) {}
    }
    relPathToEntity[patch.path] = synthFile;
  }

  static final RegExp _kCaptureGroupOrDollarToken = RegExp(
    r'\$(?:\$|(\d+)|\{(\d+)\})',
  );

  /// Applies a single [YamlTextReplacement] (literal or regex) to [content],
  /// preserving CRLF line endings when [content] uses `\r\n`.
  static String applyTextReplacement(String content, YamlTextReplacement rep) {
    final useCrLf = content.contains('\r\n');
    if (rep.literal case final literal?) {
      final targetLiteral = useCrLf
          ? literal.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n')
          : literal;
      if (content.contains(targetLiteral)) {
        final normalized = _normalizeReplacementText(
          rep.replacement,
          matchedEndsWithNewline: targetLiteral.endsWith('\n'),
          useCrLf: useCrLf,
        );
        return rep.firstOnly
            ? content.replaceFirst(targetLiteral, normalized)
            : content.replaceAll(targetLiteral, normalized);
      }
    }
    final rx = rep.regex;
    if (rx != null && rx.hasMatch(content)) {
      String expand(Match m) => _normalizeReplacementText(
        _expandRegexReplacement(rep.replacement, m),
        matchedEndsWithNewline: m.group(0)?.endsWith('\n') ?? false,
        useCrLf: useCrLf,
      );
      return rep.firstOnly
          ? content.replaceFirstMapped(rx, expand)
          : content.replaceAllMapped(rx, expand);
    }
    return content;
  }

  /// YAML `|` block scalars always append a trailing newline. When the matched
  /// text does not end in a newline, one trailing newline is stripped from
  /// [replacement]. To keep one anyway, end the replacement with two newlines
  /// (YAML `|+`).
  /// When [useCrLf] is true, every line break is rewritten as `\r\n`.
  static String _normalizeReplacementText(
    String replacement, {
    required bool matchedEndsWithNewline,
    required bool useCrLf,
  }) {
    var result = replacement;
    if (!matchedEndsWithNewline) {
      if (result.endsWith('\r\n')) {
        result = result.substring(0, result.length - 2);
      } else if (result.endsWith('\n')) {
        result = result.substring(0, result.length - 1);
      }
    }
    if (useCrLf) {
      result = result.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
    }
    return result;
  }

  static String _expandRegexReplacement(String template, Match match) =>
      template.replaceAllMapped(_kCaptureGroupOrDollarToken, (gm) {
        if (gm.group(0) == r'$$') return r'$';
        final idx = int.parse(gm.group(1) ?? gm.group(2)!);
        return (idx >= 1 && idx <= match.groupCount)
            ? (match.group(idx) ?? '')
            : gm.group(0)!;
      });

  Future<void> _runPreIngestCommands({
    required Directory sourceDir,
    required String version,
    String? channel,
    required bool trim,
    required bool stripCache,
    required IngestStrategy strategy,
    required Directory Function() ensureSyntheticDir,
    required Map<String, FileSystemEntity> relPathToEntity,
  }) async {
    Directory? syntheticDir;
    final absSourceDir = sourceDir.absolute;
    for (final cmd in spec.trimMutations.preIngestCommands) {
      if (!cmd.shouldRun(
        trim: trim,
        stripCache: stripCache,
        strategy: strategy,
      )) {
        continue;
      }
      syntheticDir ??= ensureSyntheticDir();
      final absSyntheticDir = syntheticDir.absolute;
      await _executeSinglePreIngestCommand(
        cmd: cmd,
        absSourceDir: absSourceDir,
        absSyntheticDir: absSyntheticDir,
        version: version,
        channel: channel,
        trim: trim,
        stripCache: stripCache,
        strategy: strategy,
        relPathToEntity: relPathToEntity,
      );
    }
  }

  static Future<void> _executeSinglePreIngestCommand({
    required YamlPreIngestCommand cmd,
    required Directory absSourceDir,
    required Directory absSyntheticDir,
    required String version,
    String? channel,
    required bool trim,
    required bool stripCache,
    required IngestStrategy strategy,
    required Map<String, FileSystemEntity> relPathToEntity,
  }) async {
    for (final outRel in cmd.outputs) {
      File(sanitizeRelativePath(absSyntheticDir.path, outRel)).parent
          .createSync(recursive: true);
    }
    try {
      final pr = await runYamlCommand(
        runScript: cmd.run,
        runWindowsScript: cmd.runWindows,
        workingDirectory: absSourceDir.path,
        environment: {
          ...Platform.environment,
          'PACHUNK_SOURCE_DIR': absSourceDir.path,
          'PACHUNK_SYNTHETIC_DIR': absSyntheticDir.path,
          'PACHUNK_VERSION': version,
          if (channel != null && channel.isNotEmpty) 'PACHUNK_CHANNEL': channel,
          'PACHUNK_STRATEGY': strategy.name,
          'PACHUNK_TRIM': trim.toString(),
          'PACHUNK_STRIP_CACHE': stripCache.toString(),
          'PACHUNK_DART_EXECUTABLE': resolveHostDartExecutable(),
          'SOURCE_DIR': absSourceDir.path,
          'SYNTHETIC_DIR': absSyntheticDir.path,
          'VERSION': version,
        },
      );
      _verifyPreIngestExitCode(cmd.name, pr);
    } on StateError {
      rethrow;
    } catch (e) {
      TraceRecorder.instance.instant(
        'pre_ingest_command_error',
        category: 'warning',
        args: {'command': cmd.name, 'error': e.toString()},
      );
      throw StateError('Pre-ingest command "${cmd.name}" threw an error: $e');
    }

    _collectCommandOutputs(
      cmd: cmd,
      absSourceDir: absSourceDir,
      absSyntheticDir: absSyntheticDir,
      relPathToEntity: relPathToEntity,
    );
  }

  static void _verifyPreIngestExitCode(String cmdName, ProcessResult pr) {
    if (pr.exitCode == 0) return;
    final stderrStr = pr.stderr.toString().trim();
    TraceRecorder.instance.instant(
      'pre_ingest_command_failed',
      category: 'warning',
      args: {'command': cmdName, 'exitCode': pr.exitCode, 'stderr': stderrStr},
    );
    throw StateError(
      'Pre-ingest command "$cmdName" failed with exit code '
      '${pr.exitCode}${stderrStr.isNotEmpty ? ': $stderrStr' : ''}',
    );
  }

  static void _collectCommandOutputs({
    required YamlPreIngestCommand cmd,
    required Directory absSourceDir,
    required Directory absSyntheticDir,
    required Map<String, FileSystemEntity> relPathToEntity,
  }) {
    for (final outRel in cmd.outputs) {
      final candidates = [
        File(sanitizeRelativePath(absSyntheticDir.path, outRel)),
        File(
          sanitizeRelativePath(absSyntheticDir.path, p.posix.basename(outRel)),
        ),
        File(sanitizeRelativePath(absSourceDir.path, outRel)),
      ];
      for (final cand in candidates) {
        if (cand.existsSync()) {
          relPathToEntity[outRel] = cand;
          break;
        }
      }
    }
  }

  List<IngestFileItem> _buildSortedIngestFileItems(
    Map<String, FileSystemEntity> relPathToEntity,
    Map<String, FileSystemEntity> stagingEntities,
  ) => IngestHooks.buildSortedIngestFileItems(
    relPathToEntity,
    stagingEntities,
    classifier,
  );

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
    if (spec.upstreamTelemetry != 'flutter_gcs_precache') {
      return (
        engineRevision: null,
        upstreamArtifacts: null,
        sourcePackages: null,
      );
    }

    final trace = tracer ?? TraceRecorder.instance;
    final detectedEngineRev = FlutterPrecacher.readEngineRevision(sourceDir);
    final ingestionPackageSizes =
        SourcePackageResolver.loadIngestionSourcePackages(sourceDir);
    List<UpstreamDownloadArtifact>? upstreamArtifacts;
    if (UpstreamArtifactSizer.isValidEngineSha(detectedEngineRev)) {
      progress?.startPhase(
        'Recording Upstream Precache Sizes (HTTP HEAD)',
        isIndeterminate: true,
        detail: 'Engine $detectedEngineRev',
      );
      upstreamArtifacts = await trace.traceAsync(
        'probe_upstream_head_sizes',
        () => UpstreamArtifactSizer.probeEngineArtifacts(
          engineRevision: detectedEngineRev!,
        ),
        category: 'ci',
      );
    }
    if (ingestionPackageSizes.isNotEmpty) {
      upstreamArtifacts = _applyIngestionPackageOverrides(
        upstreamArtifacts,
        ingestionPackageSizes,
      );
    }

    return (
      engineRevision: detectedEngineRev,
      upstreamArtifacts: upstreamArtifacts,
      sourcePackages:
          (upstreamArtifacts != null && upstreamArtifacts.isNotEmpty)
          ? SourcePackageResolver.toSourcePackageEntries(upstreamArtifacts)
          : null,
    );
  }

  static List<UpstreamDownloadArtifact> _applyIngestionPackageOverrides(
    List<UpstreamDownloadArtifact>? probed,
    Map<String, int> ingestionPackageSizes,
  ) {
    final baseList = (probed != null && probed.isNotEmpty)
        ? probed
        : UpstreamArtifactSizer.buildArtifactCatalog();
    return [
      for (final a in baseList)
        if (ingestionPackageSizes[a.urlPath] case final size? when size > 0)
          a.copyWith(wireBytes: size)
        else
          a,
    ];
  }

  @override
  List<ManifestArtifact> assignSourcePackages(
    List<ManifestArtifact> artifacts,
    List<UpstreamDownloadArtifact>? upstreamArtifacts,
  ) {
    if (spec.upstreamTelemetry != 'flutter_gcs_precache' ||
        upstreamArtifacts == null ||
        upstreamArtifacts.isEmpty) {
      return artifacts;
    }
    return SourcePackageResolver.assignSourcePackageIndices(
      artifacts,
      upstreamArtifacts,
    );
  }

  @override
  Set<String> resolveVersionAliases({
    required Directory sourceDir,
    required String version,
    required bool createEngineAlias,
  }) {
    if (!createEngineAlias ||
        spec.upstreamTelemetry != 'flutter_gcs_precache') {
      return const {};
    }
    final engineSha =
        FlutterPrecacher.readEngineContentSha(sourceDir) ??
        FlutterPrecacher.readEngineRevision(sourceDir);
    if (engineSha != null &&
        engineSha.trim().isNotEmpty &&
        engineSha.trim() != version) {
      return {engineSha.trim()};
    }
    return const {};
  }
}

/// Data-driven [ClientHooks] backed by a [YamlProfileSpec].
class YamlClientHooks implements ClientHooks {
  final YamlProfileSpec? _spec;
  final YamlArtifactClassifier? _classifier;

  const YamlClientHooks(
    YamlProfileSpec this._spec,
    YamlArtifactClassifier this._classifier,
  );
  const YamlClientHooks.deferred() : _spec = null, _classifier = null;

  YamlProfileSpec get spec => _spec!;
  YamlArtifactClassifier get classifier => _classifier!;

  @override
  Set<String> get internalMetadataFilenames =>
      spec.paths.internalMetadataFileSet;

  @override
  List<String> get upgradeLockFiles => spec.paths.upgradeLockFiles;

  @override
  Set<String> get upgradeLockFileSet => spec.paths.upgradeLockFileSet;

  @override
  PathFilter get defaultPathFilter => spec.filters.clientDefaultFilter;

  @override
  ReleaseManifest normalizeManifestForFilter(
    ReleaseManifest manifest,
    ComponentFilter? filter,
  ) {
    if (spec.stagingRewrites.isEmpty && spec.canonicalDedupRules.isEmpty) {
      if (filter == null) return manifest;
      final filtered = manifest.artifacts
          .where((a) => filter.matches(a, classifier: classifier))
          .toList();
      return ClientHooks.withArtifacts(manifest, filtered);
    }

    return ClientHooks.normalizeStagingManifest(
      manifest: manifest,
      filter: filter,
      classifier: classifier,
      buildDropper: spec.buildSupersededPathDropper,
      rewriteArtifact: _rewriteStagedArtifact,
    );
  }

  ManifestArtifact _rewriteStagedArtifact(
    ManifestArtifact a,
    StagingPathResolution resolved,
  ) {
    for (final rule in spec.stagingRewrites) {
      if (rule.resolve(a.path) != null) {
        return ClientHooks.rewriteStagedArtifact(
          a,
          resolved,
          component: rule.component,
          subComponent: rule.subComponent ?? a.subComponent,
          isRequired: rule.isRequired,
          isDebugSymbol: rule.isDebugSymbol,
        );
      }
    }
    return ClientHooks.rewriteStagedArtifact(a, resolved);
  }

  @override
  String? readInstalledEngineRevision(Directory targetDir) =>
      spec.upstreamTelemetry == 'flutter_gcs_precache'
      ? FlutterPrecacher.readEngineRevision(targetDir)
      : null;

  @override
  bool shouldPreserveGeneratedFile({
    required String relativePath,
    required ReleaseManifest? sourceManifest,
    required ReleaseManifest targetManifest,
    required List<ManifestArtifact> artifactsToUpdate,
  }) {
    for (final gen in spec.generatedArtifacts) {
      if (relativePath != gen.outputPath) continue;
      if (!gen.preserveAcrossCleanup) return false;
      if (sourceManifest?.releaseId != targetManifest.releaseId) return false;
      return !artifactsToUpdate.any(
        (a) => gen.invalidateOnUpdateFilter.isIgnored(a.path),
      );
    }
    return false;
  }

  @override
  Directory? resolveCacheOnlyCleanupRoot(Directory targetDir) {
    for (final root in spec.paths.cacheRoots) {
      final dir = Directory(p.joinAll([targetDir.path, ...root.split('/')]));
      if (dir.existsSync()) return dir;
    }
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
  }) async {
    for (final gen in spec.generatedArtifacts) {
      await _processGeneratedArtifactOnCommit(
        gen: gen,
        targetDir: targetDir,
        sourceManifest: sourceManifest,
        targetManifest: targetManifest,
        allTargetTopLevelPaths: allTargetTopLevelPaths,
        artifactsToUpdate: artifactsToUpdate,
        fastCache: fastCache,
        allowedCachePaths: allowedCachePaths,
        warnings: warnings,
        progress: progress,
        tracer: tracer,
        onStatus: onStatus,
      );
    }
  }

  Future<void> _processGeneratedArtifactOnCommit({
    required YamlGeneratedArtifactRule gen,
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
  }) async {
    final outFile = File(sanitizeRelativePath(targetDir.path, gen.outputPath));
    final reqFile = gen.requiredInputPath != null
        ? File(sanitizeRelativePath(targetDir.path, gen.requiredInputPath!))
        : null;
    final shouldWarmup = _shouldRunGeneratedWarmup(
      gen: gen,
      outFile: outFile,
      reqFile: reqFile,
      sourceManifest: sourceManifest,
      targetManifest: targetManifest,
      allTargetTopLevelPaths: allTargetTopLevelPaths,
      artifactsToUpdate: artifactsToUpdate,
    );

    if (shouldWarmup) {
      progress?.startPhase(
        'Post-Sync Warmup (${gen.outputPath})',
        isIndeterminate: true,
      );
      onStatus?.call(
        'jit_warmup',
        'Generating local ${gen.outputPath} via ${gen.name}...',
      );
      final warmed = await executeGeneratedArtifactRule(
        rule: gen,
        targetDir: targetDir,
        tracer: tracer,
      );
      _handleWarmupOutcome(
        gen: gen,
        outFile: outFile,
        warmed: warmed,
        fastCache: fastCache,
        warnings: warnings,
      );
    }

    if (outFile.existsSync() &&
        (gen.preserveAcrossCleanup || gen.recordInFastCache)) {
      allowedCachePaths.add(gen.outputPath);
    }
  }

  static bool _shouldRunGeneratedWarmup({
    required YamlGeneratedArtifactRule gen,
    required File outFile,
    required File? reqFile,
    required ReleaseManifest? sourceManifest,
    required ReleaseManifest targetManifest,
    required Set<String> allTargetTopLevelPaths,
    required List<ManifestArtifact> artifactsToUpdate,
  }) {
    if (allTargetTopLevelPaths.contains(gen.outputPath)) return false;
    if (reqFile != null && !reqFile.existsSync()) return false;
    if (!outFile.existsSync() ||
        sourceManifest?.releaseId != targetManifest.releaseId) {
      return true;
    }
    return artifactsToUpdate.any(
      (a) => gen.invalidateOnUpdateFilter.isIgnored(a.path),
    );
  }

  static void _handleWarmupOutcome({
    required YamlGeneratedArtifactRule gen,
    required File outFile,
    required bool warmed,
    required FastPathCache fastCache,
    required List<String> warnings,
  }) {
    if (warmed && outFile.existsSync()) {
      if (gen.recordInFastCache) {
        _recordFileInFastCache(gen.outputPath, outFile, fastCache);
      }
      return;
    }
    _deleteFileQuietly(outFile);
    fastCache.remove(gen.outputPath);
    warnings.add(
      'Warmup for ${gen.outputPath} skipped or failed; stale artifact removed.',
    );
  }

  static void _recordFileInFastCache(
    String outputPath,
    File outFile,
    FastPathCache fastCache,
  ) {
    try {
      final snapBytes = outFile.readAsBytesSync();
      final snapStat = outFile.statSync();
      fastCache.updateEntry(
        path: outputPath,
        size: snapBytes.length,
        xxh3Hex: xxh3_128(snapBytes).toHex(),
        sha256: CryptoFfi.computeSha256(snapBytes),
        mode: !Platform.isWindows ? snapStat.mode : null,
        mtimeUs: snapStat.modified.microsecondsSinceEpoch,
      );
    } catch (_) {}
  }

  @override
  Future<void> onPostReconstruct({
    required Directory outputDir,
    TraceRecorder? tracer,
  }) async {
    for (final gen in spec.generatedArtifacts) {
      final outFile = File(
        sanitizeRelativePath(outputDir.path, gen.outputPath),
      );
      final reqFile = gen.requiredInputPath != null
          ? File(sanitizeRelativePath(outputDir.path, gen.requiredInputPath!))
          : null;
      if ((reqFile == null || reqFile.existsSync()) && !outFile.existsSync()) {
        await executeGeneratedArtifactRule(
          rule: gen,
          targetDir: outputDir,
          tracer: tracer,
        );
      }
    }
  }

  /// Executes a single [YamlGeneratedArtifactRule] multi-line command.
  static Future<bool> executeGeneratedArtifactRule({
    required YamlGeneratedArtifactRule rule,
    required Directory targetDir,
    TraceRecorder? tracer,
    Map<String, String>? extraEnv,
  }) async {
    final absTargetDir = targetDir.absolute;
    if (rule.requiredInputPath != null) {
      final reqFile = File(
        sanitizeRelativePath(absTargetDir.path, rule.requiredInputPath!),
      );
      if (!reqFile.existsSync()) return false;
    }
    final outFile = File(
      sanitizeRelativePath(absTargetDir.path, rule.outputPath),
    )..parent.createSync(recursive: true);
    _deleteFileQuietly(outFile);

    try {
      final pr = await runYamlCommand(
        runScript: rule.run,
        runWindowsScript: rule.runWindows,
        workingDirectory: absTargetDir.path,
        environment: {
          ...Platform.environment,
          'PACHUNK_TARGET_DIR': absTargetDir.path,
          'PACHUNK_OUTPUT_PATH': outFile.path,
          'TARGET_DIR': absTargetDir.path,
          'OUTPUT_PATH': outFile.path,
          'OUTPUT_FILE': outFile.path,
          'FLUTTER_ALREADY_LOCKED': 'true',
          ...?extraEnv,
        },
      );
      if (pr.exitCode == 0 &&
          outFile.existsSync() &&
          outFile.lengthSync() > 0) {
        return true;
      }
      _cleanupAndTraceWarmupFailure(
        outFile,
        tracer,
        'jit_warmup_failed',
        args: {
          'rule': rule.name,
          'exitCode': pr.exitCode,
          'stderr': pr.stderr.toString(),
        },
      );
    } catch (e) {
      _cleanupAndTraceWarmupFailure(
        outFile,
        tracer,
        'jit_warmup_error',
        args: {'rule': rule.name, 'error': e.toString()},
      );
    }
    return false;
  }

  static void _cleanupAndTraceWarmupFailure(
    File outFile,
    TraceRecorder? tracer,
    String eventName, {
    required Map<String, Object?> args,
  }) {
    _deleteFileQuietly(outFile);
    tracer?.instant(eventName, category: 'warning', args: args);
  }

  static void _deleteFileQuietly(File file) {
    if (!file.existsSync()) return;
    try {
      file.deleteSync();
    } catch (_) {}
  }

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
  }) async {
    if (spec.upstreamTelemetry != 'flutter_gcs_precache') return null;
    return UpstreamArtifactSizer.computeComparison(
      targetManifest: targetManifest,
      sourceRelease: sourceRelease,
      sourceEngineRevision: sourceEngineRevision,
      targetEngineRevision:
          targetEngineRevision ??
          FlutterPrecacher.readEngineRevision(targetDir),
      targetDir: targetDir,
      filter: filter,
      updatedArtifacts: updatedArtifacts,
      packHeaderPackages: packHeaderPackages,
      allowNetworkProbe: allowNetworkProbe,
    );
  }
}

/// Complete declarative [ProjectProfile] loaded from a YAML specification.
class YamlProjectProfile extends ProjectProfile {
  final YamlProfileSpec? _spec;

  YamlProfileSpec get spec => _spec!;

  @override
  FastCdcConfig? get defaultFastCdcConfig => spec.fastCdcConfig;

  YamlProjectProfile._(
    YamlProfileSpec this._spec,
    YamlArtifactClassifier classifier,
    YamlIngestHooks ingestHooks,
    YamlClientHooks clientHooks, {
    super.sourcePath,
  }) : super(
         id: _spec.id,
         classifier: classifier,
         ingestHooks: ingestHooks,
         clientHooks: clientHooks,
       );

  /// Protected const constructor for subclasses backed by a lazily loaded [YamlProjectProfile].
  const YamlProjectProfile.deferred({
    required super.id,
    required YamlArtifactClassifier super.classifier,
    required YamlIngestHooks super.ingestHooks,
    required YamlClientHooks super.clientHooks,
    super.sourcePath,
  }) : _spec = null;

  factory YamlProjectProfile.fromSpec(
    YamlProfileSpec spec, {
    String? sourcePath,
  }) {
    final classifier = YamlArtifactClassifier(spec);
    return YamlProjectProfile._(
      spec,
      classifier,
      YamlIngestHooks(spec, classifier),
      YamlClientHooks(spec, classifier),
      sourcePath: sourcePath,
    );
  }

  factory YamlProjectProfile.fromYamlString(
    String yamlContent, {
    String? sourcePath,
  }) => YamlProjectProfile.fromSpec(
    YamlProfileSpec.fromYamlString(
      yamlContent,
      sourceUrl: sourcePath != null ? Uri.file(sourcePath) : null,
    ),
    sourcePath: sourcePath,
  );

  factory YamlProjectProfile.fromFile(File file) =>
      YamlProjectProfile.fromYamlString(
        file.readAsStringSync(),
        sourcePath: file.absolute.path,
      );

  /// Evaluates `detection.root_markers` against [dir].
  bool matchesDirectory(Directory dir) {
    if (!dir.existsSync()) return false;
    for (final marker in spec.detection.rootMarkers) {
      final candidatePath = p.joinAll([dir.path, ...marker.split('/')]);
      if (File(candidatePath).existsSync() ||
          Directory(candidatePath).existsSync()) {
        return true;
      }
    }
    return false;
  }

  /// Evaluates `detection.manifest_markers` against [manifest].
  bool matchesManifest(ReleaseManifest manifest) {
    final markers = spec.detection.manifestMarkers;
    if (markers.hasEngineRevision &&
        manifest.engineRevision != null &&
        manifest.engineRevision!.isNotEmpty) {
      return true;
    }
    return manifest.artifacts.any(
      (a) =>
          markers.exactPaths.contains(a.path) ||
          markers.pathPrefixes.any(a.path.startsWith),
    );
  }
}

/// Manages the global cross-platform `$HOME/.pachunk` (`%USERPROFILE%\.pachunk` on Windows)
/// directory for schemas and reusable YAML profiles when running `pachunk` as a standalone binary.
class PachunkHome {
  const PachunkHome._();

  /// Resolves the root `.pachunk` directory:
  /// 1. [homeOverride] if provided
  /// 2. `$PACHUNK_HOME` environment variable
  /// 3. `$HOME/.pachunk` (Linux/macOS) or `%USERPROFILE%\.pachunk` (Windows)
  static Directory resolveDir({String? homeOverride}) {
    if (homeOverride != null && homeOverride.isNotEmpty) {
      return Directory(homeOverride);
    }
    final envPachunkHome = Platform.environment['PACHUNK_HOME'];
    if (envPachunkHome != null && envPachunkHome.isNotEmpty) {
      return Directory(envPachunkHome);
    }
    final userHome =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '.';
    return Directory(p.join(userHome, '.pachunk'));
  }

  /// Global JSON Schema path: `<pachunkHome>/schemas/profile.schema.json`.
  static File schemaFile({String? homeOverride}) => File(
    p.join(
      resolveDir(homeOverride: homeOverride).path,
      'schemas',
      'profile.schema.json',
    ),
  );

  /// Global YAML profiles directory: `<pachunkHome>/profiles/`.
  static Directory profilesDir({String? homeOverride}) => Directory(
    p.join(resolveDir(homeOverride: homeOverride).path, 'profiles'),
  );

  /// Formatted JSON Schema string generated from [YamlProfileSpec.jsonSchema].
  static String formatJsonSchema() =>
      '${const JsonEncoder.withIndent('  ').convert(YamlProfileSpec.jsonSchema)}\n';

  /// Ensures `<pachunkHome>/schemas/profile.schema.json` exists and matches [YamlProfileSpec.jsonSchema].
  static File ensureSchemaInstalled({String? homeOverride}) {
    final file = schemaFile(homeOverride: homeOverride);
    final formatted = formatJsonSchema();
    if (!file.existsSync() || file.readAsStringSync() != formatted) {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(formatted);
    }
    return file;
  }

  /// Resolves a YAML profile file by [idOrPath] across:
  /// 1. Direct file path (`File(idOrPath)`)
  /// 2. `<pachunkHome>/profiles/<id>{,.yaml,_profile.yaml}`
  /// 3. Executable-adjacent `profiles/<id>{,.yaml,_profile.yaml}` (standalone bundle layout)
  static File? resolveProfileFile(String idOrPath, {String? homeOverride}) {
    final direct = File(idOrPath);
    if (direct.existsSync()) return direct;

    final profDir = profilesDir(homeOverride: homeOverride).path;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      p.join(profDir, idOrPath),
      p.join(profDir, '$idOrPath.yaml'),
      p.join(profDir, '${idOrPath}_profile.yaml'),
      p.join(profDir, idOrPath, '${idOrPath}_profile.yaml'),
      p.join(exeDir, 'profiles', '$idOrPath.yaml'),
      p.join(exeDir, 'profiles', '${idOrPath}_profile.yaml'),
      p.join(exeDir, 'profiles', idOrPath, '${idOrPath}_profile.yaml'),
    ];
    for (final cand in candidates) {
      final f = File(cand);
      if (f.existsSync()) return f;
    }
    return null;
  }

  /// Discovers all valid `.yaml` / `.yml` profiles installed in `<pachunkHome>/profiles/`
  /// or executable-adjacent `profiles/`.
  static List<YamlProjectProfile> discoverInstalledProfiles({
    String? homeOverride,
  }) {
    final results = <YamlProjectProfile>[];
    final seenPaths = <String>{};
    final dirs = [
      profilesDir(homeOverride: homeOverride),
      Directory(
        p.join(File(Platform.resolvedExecutable).parent.path, 'profiles'),
      ),
    ];
    for (final dir in dirs) {
      if (dir.existsSync()) {
        _discoverProfilesInDir(dir, seenPaths, results);
      }
    }
    return results;
  }

  static void _discoverProfilesInDir(
    Directory dir,
    Set<String> seenPaths,
    List<YamlProjectProfile> results,
  ) {
    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is! File || !_isYamlFilePath(entity.path)) continue;
      if (!seenPaths.add(entity.absolute.path)) continue;
      try {
        results.add(YamlProjectProfile.fromFile(entity));
      } catch (_) {}
    }
  }

  static bool _isYamlFilePath(String filePath) {
    final lower = filePath.toLowerCase();
    return lower.endsWith('.yaml') || lower.endsWith('.yml');
  }

  /// Strips JSONC `//` line comments, `/* */` block comments, and trailing commas
  /// outside string literals so VS Code `settings.json` files can be decoded safely.
  static String stripJsoncCommentsAndTrailingCommas(String input) =>
      _stripTrailingCommas(_stripJsoncComments(input));

  static String _stripJsoncComments(String input) {
    final buf = StringBuffer();
    var i = 0;
    while (i < input.length) {
      final ch = input[i];
      if (ch == '"') {
        i = _copyQuotedStringLiteral(input, i, buf);
        continue;
      }
      final afterComment = _trySkipJsoncComment(input, i);
      if (afterComment != i) {
        i = afterComment;
        continue;
      }
      buf.write(ch);
      i++;
    }
    return buf.toString();
  }

  static int _copyQuotedStringLiteral(String s, int openIdx, StringBuffer out) {
    out.write('"');
    var i = openIdx + 1;
    while (i < s.length) {
      final ch = s[i];
      out.write(ch);
      if (ch == '\\' && i + 1 < s.length) {
        out.write(s[i + 1]);
        i += 2;
        continue;
      }
      i++;
      if (ch == '"') break;
    }
    return i;
  }

  static int _trySkipJsoncComment(String s, int i) {
    if (s[i] != '/' || i + 1 >= s.length) return i;
    final next = s[i + 1];
    if (next == '/') {
      final nl = s.indexOf('\n', i + 2);
      return nl == -1 ? s.length : nl;
    }
    if (next == '*') {
      final end = s.indexOf('*/', i + 2);
      return end == -1 ? s.length : end + 2;
    }
    return i;
  }

  static String _stripTrailingCommas(String commentFree) {
    final out = StringBuffer();
    var i = 0;
    while (i < commentFree.length) {
      final ch = commentFree[i];
      if (ch == '"') {
        i = _copyQuotedStringLiteral(commentFree, i, out);
        continue;
      }
      if (ch == ',' && _isFollowedByClosingBraceOrBracket(commentFree, i + 1)) {
        i++;
        continue;
      }
      out.write(ch);
      i++;
    }
    return out.toString();
  }

  static bool _isFollowedByClosingBraceOrBracket(String s, int startIdx) {
    var j = startIdx;
    while (j < s.length && _isJsonWhitespace(s.codeUnitAt(j))) {
      j++;
    }
    return j < s.length && (s[j] == '}' || s[j] == ']');
  }

  static bool _isJsonWhitespace(int codeUnit) =>
      codeUnit == 0x20 ||
      codeUnit == 0x09 ||
      codeUnit == 0x0D ||
      codeUnit == 0x0A;

  /// Resolves the OS-appropriate VS Code User `settings.json` file path.
  static File defaultVsCodeUserSettingsFile({String? userHomeOverride}) {
    final userHome =
        userHomeOverride ??
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '.';
    if (Platform.isWindows) {
      final appData =
          Platform.environment['APPDATA'] ??
          p.join(userHome, 'AppData', 'Roaming');
      return File(p.join(appData, 'Code', 'User', 'settings.json'));
    }
    if (Platform.isMacOS) {
      return File(
        p.join(
          userHome,
          'Library',
          'Application Support',
          'Code',
          'User',
          'settings.json',
        ),
      );
    }
    final xdgConfig =
        Platform.environment['XDG_CONFIG_HOME'] ?? p.join(userHome, '.config');
    return File(p.join(xdgConfig, 'Code', 'User', 'settings.json'));
  }

  /// Installs the global schema and configures `"yaml.schemas"` in [settingsFile]
  /// (defaults to VS Code User `settings.json` when `global: true`, or `.vscode/settings.json` in [workspaceDir]).
  static File configureVsCodeSettings({
    File? settingsFile,
    Directory? workspaceDir,
    bool global = true,
    String? homeOverride,
  }) {
    final installedSchema = ensureSchemaInstalled(homeOverride: homeOverride);
    final targetSettings =
        settingsFile ??
        (global
            ? defaultVsCodeUserSettingsFile()
            : File(
                p.join(
                  (workspaceDir ?? Directory.current).path,
                  '.vscode',
                  'settings.json',
                ),
              ));

    Map<String, dynamic> root = {};
    String? existingRaw;
    if (targetSettings.existsSync()) {
      existingRaw = targetSettings.readAsStringSync();
      root = _parseExistingVsCodeSettings(existingRaw, targetSettings.path);
    }

    final existingSchemas = root['yaml.schemas'];
    final yamlSchemas = existingSchemas is Map
        ? Map<String, dynamic>.from(existingSchemas)
        : <String, dynamic>{};

    yamlSchemas[installedSchema.absolute.uri.toString()] = [
      '*_profile.yaml',
      '*.pachunk.yaml',
      'pachunk.yaml',
    ];
    root['yaml.schemas'] = yamlSchemas;

    targetSettings.parent.createSync(recursive: true);
    if (existingRaw != null) {
      File('${targetSettings.path}.bak').writeAsStringSync(existingRaw);
    }
    targetSettings.writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert(root)}\n',
    );
    return targetSettings;
  }

  static Map<String, dynamic> _parseExistingVsCodeSettings(
    String raw,
    String settingsPath,
  ) {
    final stripped = stripJsoncCommentsAndTrailingCommas(raw).trim();
    if (stripped.isEmpty) return {};
    final dynamic decoded = jsonDecode(stripped);
    if (decoded is! Map) {
      throw FormatException(
        'Existing VS Code settings file is not a JSON object: $settingsPath',
      );
    }
    return Map<String, dynamic>.from(decoded);
  }
}
