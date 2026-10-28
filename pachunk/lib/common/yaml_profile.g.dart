// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'yaml_profile.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

YamlStagingRewriteRule _$YamlStagingRewriteRuleFromJson(
  Map json,
) => $checkedCreate(
  'YamlStagingRewriteRule',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'match_regex',
        'target_template',
        'empty_rest_target',
        'os_aliases',
        'arch_aliases',
        'default_arch',
        'component',
        'sub_component',
        'is_required',
        'is_debug_symbol',
        'supersede_prefixes',
        'supersede_globs',
      ],
    );
    final val = YamlStagingRewriteRule(
      matchRegexPattern: $checkedConvert('match_regex', (v) => v as String),
      targetTemplate: $checkedConvert('target_template', (v) => v as String),
      emptyRestTarget: $checkedConvert(
        'empty_rest_target',
        (v) => v as String?,
      ),
      osAliases: $checkedConvert(
        'os_aliases',
        (v) =>
            (v as Map?)?.map((k, e) => MapEntry(k as String, e as String)) ??
            const {},
      ),
      archAliases: $checkedConvert(
        'arch_aliases',
        (v) =>
            (v as Map?)?.map((k, e) => MapEntry(k as String, e as String)) ??
            const {},
      ),
      defaultArch: $checkedConvert('default_arch', (v) => v as String?),
      component: $checkedConvert(
        'component',
        (v) => v as String? ?? 'universal',
      ),
      subComponent: $checkedConvert('sub_component', (v) => v as String?),
      isRequired: $checkedConvert('is_required', (v) => v as bool? ?? true),
      isDebugSymbol: $checkedConvert(
        'is_debug_symbol',
        (v) => v as bool? ?? false,
      ),
      supersedePrefixes: $checkedConvert(
        'supersede_prefixes',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      supersedeGlobs: $checkedConvert(
        'supersede_globs',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'matchRegexPattern': 'match_regex',
    'targetTemplate': 'target_template',
    'emptyRestTarget': 'empty_rest_target',
    'osAliases': 'os_aliases',
    'archAliases': 'arch_aliases',
    'defaultArch': 'default_arch',
    'subComponent': 'sub_component',
    'isRequired': 'is_required',
    'isDebugSymbol': 'is_debug_symbol',
    'supersedePrefixes': 'supersede_prefixes',
    'supersedeGlobs': 'supersede_globs',
  },
);

Map<String, dynamic> _$YamlStagingRewriteRuleToJson(
  YamlStagingRewriteRule instance,
) => <String, dynamic>{
  'match_regex': instance.matchRegexPattern,
  'target_template': instance.targetTemplate,
  'empty_rest_target': instance.emptyRestTarget,
  'os_aliases': instance.osAliases,
  'arch_aliases': instance.archAliases,
  'default_arch': instance.defaultArch,
  'component': instance.component,
  'sub_component': instance.subComponent,
  'is_required': instance.isRequired,
  'is_debug_symbol': instance.isDebugSymbol,
  'supersede_prefixes': instance.supersedePrefixes,
  'supersede_globs': instance.supersedeGlobs,
};

YamlCanonicalDedupRule _$YamlCanonicalDedupRuleFromJson(
  Map json,
) => $checkedCreate(
  'YamlCanonicalDedupRule',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const ['name', 'when_any_prefix', 'drop_globs'],
    );
    final val = YamlCanonicalDedupRule(
      name: $checkedConvert('name', (v) => v as String?),
      whenAnyPrefix: $checkedConvert(
        'when_any_prefix',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      dropGlobs: $checkedConvert(
        'drop_globs',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'whenAnyPrefix': 'when_any_prefix',
    'dropGlobs': 'drop_globs',
  },
);

Map<String, dynamic> _$YamlCanonicalDedupRuleToJson(
  YamlCanonicalDedupRule instance,
) => <String, dynamic>{
  'name': instance.name,
  'when_any_prefix': instance.whenAnyPrefix,
  'drop_globs': instance.dropGlobs,
};

YamlSubComponentCondition _$YamlSubComponentConditionFromJson(
  Map json,
) => $checkedCreate(
  'YamlSubComponentCondition',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'contains',
        'ends_with',
        'is_debug_symbol',
        'is_archive_or_jar',
        'build_mode',
        'value',
      ],
    );
    final val = YamlSubComponentCondition(
      contains: $checkedConvert(
        'contains',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      endsWith: $checkedConvert(
        'ends_with',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      isDebugSymbol: $checkedConvert('is_debug_symbol', (v) => v as bool?),
      isArchiveOrJar: $checkedConvert('is_archive_or_jar', (v) => v as bool?),
      buildMode: $checkedConvert('build_mode', (v) => v as String?),
      value: $checkedConvert('value', (v) => v as String),
    );
    return val;
  },
  fieldKeyMap: const {
    'endsWith': 'ends_with',
    'isDebugSymbol': 'is_debug_symbol',
    'isArchiveOrJar': 'is_archive_or_jar',
    'buildMode': 'build_mode',
  },
);

Map<String, dynamic> _$YamlSubComponentConditionToJson(
  YamlSubComponentCondition instance,
) => <String, dynamic>{
  'contains': instance.contains,
  'ends_with': instance.endsWith,
  'is_debug_symbol': instance.isDebugSymbol,
  'is_archive_or_jar': instance.isArchiveOrJar,
  'build_mode': instance.buildMode,
  'value': instance.value,
};

YamlTaxonomyRule _$YamlTaxonomyRuleFromJson(Map json) => $checkedCreate(
  'YamlTaxonomyRule',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'name',
        'exclude_contains',
        'starts_with',
        'contains',
        'ends_with',
        'exact',
        'regex',
        'match_all',
        'component',
        'sub_component',
        'sub_component_when',
        'host_os',
        'host_arch',
        'target_abi',
        'build_mode',
        'is_required',
        'is_debug_symbol',
        'is_debug_symbol_expr',
        'use_staging_host',
      ],
    );
    final val = YamlTaxonomyRule(
      name: $checkedConvert('name', (v) => v as String),
      excludeContains: $checkedConvert(
        'exclude_contains',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      startsWith: $checkedConvert(
        'starts_with',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      contains: $checkedConvert(
        'contains',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      endsWith: $checkedConvert(
        'ends_with',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      exact: $checkedConvert(
        'exact',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      regexPattern: $checkedConvert('regex', (v) => v as String?),
      matchAll: $checkedConvert('match_all', (v) => v as bool? ?? false),
      component: $checkedConvert('component', (v) => v as String),
      subComponent: $checkedConvert('sub_component', (v) => v as String?),
      subComponentWhen: $checkedConvert(
        'sub_component_when',
        (v) =>
            (v as List<dynamic>?)
                ?.map((e) => YamlSubComponentCondition.fromJson(e as Map))
                .toList() ??
            const [],
      ),
      hostOs: $checkedConvert('host_os', (v) => v as String? ?? 'any'),
      hostArch: $checkedConvert('host_arch', (v) => v as String? ?? 'any'),
      targetAbi: $checkedConvert('target_abi', (v) => v as String? ?? 'any'),
      buildMode: $checkedConvert('build_mode', (v) => v as String? ?? 'any'),
      isRequired: $checkedConvert('is_required', (v) => v as bool? ?? false),
      isDebugSymbol: $checkedConvert(
        'is_debug_symbol',
        (v) => v as bool? ?? false,
      ),
      isDebugSymbolExpr: $checkedConvert(
        'is_debug_symbol_expr',
        (v) => v as String?,
      ),
      useStagingHost: $checkedConvert(
        'use_staging_host',
        (v) => v as bool? ?? false,
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'excludeContains': 'exclude_contains',
    'startsWith': 'starts_with',
    'endsWith': 'ends_with',
    'regexPattern': 'regex',
    'matchAll': 'match_all',
    'subComponent': 'sub_component',
    'subComponentWhen': 'sub_component_when',
    'hostOs': 'host_os',
    'hostArch': 'host_arch',
    'targetAbi': 'target_abi',
    'buildMode': 'build_mode',
    'isRequired': 'is_required',
    'isDebugSymbol': 'is_debug_symbol',
    'isDebugSymbolExpr': 'is_debug_symbol_expr',
    'useStagingHost': 'use_staging_host',
  },
);

Map<String, dynamic> _$YamlTaxonomyRuleToJson(YamlTaxonomyRule instance) =>
    <String, dynamic>{
      'name': instance.name,
      'exclude_contains': instance.excludeContains,
      'starts_with': instance.startsWith,
      'contains': instance.contains,
      'ends_with': instance.endsWith,
      'exact': instance.exact,
      'regex': instance.regexPattern,
      'match_all': instance.matchAll,
      'component': instance.component,
      'sub_component': instance.subComponent,
      'sub_component_when': instance.subComponentWhen,
      'host_os': instance.hostOs,
      'host_arch': instance.hostArch,
      'target_abi': instance.targetAbi,
      'build_mode': instance.buildMode,
      'is_required': instance.isRequired,
      'is_debug_symbol': instance.isDebugSymbol,
      'is_debug_symbol_expr': instance.isDebugSymbolExpr,
      'use_staging_host': instance.useStagingHost,
    };

YamlTextReplacement _$YamlTextReplacementFromJson(Map json) => $checkedCreate(
  'YamlTextReplacement',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const ['literal', 'regex', 'with', 'first_only'],
    );
    final val = YamlTextReplacement(
      literal: $checkedConvert('literal', (v) => v as String?),
      regexPattern: $checkedConvert('regex', (v) => v as String?),
      replacement: $checkedConvert('with', (v) => v as String),
      firstOnly: $checkedConvert('first_only', (v) => v as bool? ?? true),
    );
    return val;
  },
  fieldKeyMap: const {
    'regexPattern': 'regex',
    'replacement': 'with',
    'firstOnly': 'first_only',
  },
);

Map<String, dynamic> _$YamlTextReplacementToJson(
  YamlTextReplacement instance,
) => <String, dynamic>{
  'literal': instance.literal,
  'regex': instance.regexPattern,
  'with': instance.replacement,
  'first_only': instance.firstOnly,
};

YamlTextPatch _$YamlTextPatchFromJson(Map json) => $checkedCreate(
  'YamlTextPatch',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const ['path', 'skip_if_contains', 'replacements'],
    );
    final val = YamlTextPatch(
      path: $checkedConvert('path', (v) => v as String),
      skipIfContains: $checkedConvert('skip_if_contains', (v) => v as String?),
      replacements: $checkedConvert(
        'replacements',
        (v) =>
            (v as List<dynamic>?)
                ?.map((e) => YamlTextReplacement.fromJson(e as Map))
                .toList() ??
            const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {'skipIfContains': 'skip_if_contains'},
);

Map<String, dynamic> _$YamlTextPatchToJson(YamlTextPatch instance) =>
    <String, dynamic>{
      'path': instance.path,
      'skip_if_contains': instance.skipIfContains,
      'replacements': instance.replacements,
    };

YamlWhenCondition _$YamlWhenConditionFromJson(Map json) =>
    $checkedCreate('YamlWhenCondition', json, ($checkedConvert) {
      $checkKeys(json, allowedKeys: const ['trim', 'strip_cache', 'strategy']);
      final val = YamlWhenCondition(
        trim: $checkedConvert('trim', (v) => v as bool?),
        stripCache: $checkedConvert('strip_cache', (v) => v as bool?),
        strategy: $checkedConvert('strategy', (v) => v as String?),
      );
      return val;
    }, fieldKeyMap: const {'stripCache': 'strip_cache'});

Map<String, dynamic> _$YamlWhenConditionToJson(YamlWhenCondition instance) =>
    <String, dynamic>{
      'trim': instance.trim,
      'strip_cache': instance.stripCache,
      'strategy': instance.strategy,
    };

YamlPreIngestCommand _$YamlPreIngestCommandFromJson(Map json) => $checkedCreate(
  'YamlPreIngestCommand',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const ['name', 'when', 'outputs', 'run', 'run_windows'],
    );
    final val = YamlPreIngestCommand(
      name: $checkedConvert('name', (v) => v as String),
      when: $checkedConvert(
        'when',
        (v) => v == null ? null : YamlWhenCondition.fromJson(v as Map),
      ),
      outputs: $checkedConvert(
        'outputs',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      run: $checkedConvert('run', (v) => v as String),
      runWindows: $checkedConvert('run_windows', (v) => v as String?),
    );
    return val;
  },
  fieldKeyMap: const {'runWindows': 'run_windows'},
);

Map<String, dynamic> _$YamlPreIngestCommandToJson(
  YamlPreIngestCommand instance,
) => <String, dynamic>{
  'name': instance.name,
  'when': instance.when,
  'outputs': instance.outputs,
  'run': instance.run,
  'run_windows': instance.runWindows,
};

YamlGeneratedArtifactRule _$YamlGeneratedArtifactRuleFromJson(Map json) =>
    $checkedCreate(
      'YamlGeneratedArtifactRule',
      json,
      ($checkedConvert) {
        $checkKeys(
          json,
          allowedKeys: const [
            'name',
            'output_path',
            'required_input_path',
            'invalidate_on_update_globs',
            'record_in_fast_cache',
            'preserve_across_cleanup',
            'run',
            'run_windows',
          ],
        );
        final val = YamlGeneratedArtifactRule(
          name: $checkedConvert('name', (v) => v as String?),
          outputPath: $checkedConvert('output_path', (v) => v as String),
          requiredInputPath: $checkedConvert(
            'required_input_path',
            (v) => v as String?,
          ),
          invalidateOnUpdateGlobs: $checkedConvert(
            'invalidate_on_update_globs',
            (v) =>
                (v as List<dynamic>?)?.map((e) => e as String).toList() ??
                const [],
          ),
          recordInFastCache: $checkedConvert(
            'record_in_fast_cache',
            (v) => v as bool? ?? true,
          ),
          preserveAcrossCleanup: $checkedConvert(
            'preserve_across_cleanup',
            (v) => v as bool? ?? true,
          ),
          run: $checkedConvert('run', (v) => v as String),
          runWindows: $checkedConvert('run_windows', (v) => v as String?),
        );
        return val;
      },
      fieldKeyMap: const {
        'outputPath': 'output_path',
        'requiredInputPath': 'required_input_path',
        'invalidateOnUpdateGlobs': 'invalidate_on_update_globs',
        'recordInFastCache': 'record_in_fast_cache',
        'preserveAcrossCleanup': 'preserve_across_cleanup',
        'runWindows': 'run_windows',
      },
    );

Map<String, dynamic> _$YamlGeneratedArtifactRuleToJson(
  YamlGeneratedArtifactRule instance,
) => <String, dynamic>{
  'name': instance.name,
  'output_path': instance.outputPath,
  'required_input_path': instance.requiredInputPath,
  'invalidate_on_update_globs': instance.invalidateOnUpdateGlobs,
  'record_in_fast_cache': instance.recordInFastCache,
  'preserve_across_cleanup': instance.preserveAcrossCleanup,
  'run': instance.run,
  'run_windows': instance.runWindows,
};

YamlManifestMarkersSection _$YamlManifestMarkersSectionFromJson(
  Map json,
) => $checkedCreate(
  'YamlManifestMarkersSection',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'has_engine_revision',
        'exact_paths',
        'path_prefixes',
      ],
    );
    final val = YamlManifestMarkersSection(
      hasEngineRevision: $checkedConvert(
        'has_engine_revision',
        (v) => v as bool? ?? false,
      ),
      exactPaths: $checkedConvert(
        'exact_paths',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      pathPrefixes: $checkedConvert(
        'path_prefixes',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'hasEngineRevision': 'has_engine_revision',
    'exactPaths': 'exact_paths',
    'pathPrefixes': 'path_prefixes',
  },
);

Map<String, dynamic> _$YamlManifestMarkersSectionToJson(
  YamlManifestMarkersSection instance,
) => <String, dynamic>{
  'has_engine_revision': instance.hasEngineRevision,
  'exact_paths': instance.exactPaths,
  'path_prefixes': instance.pathPrefixes,
};

YamlDetectionSection _$YamlDetectionSectionFromJson(Map json) => $checkedCreate(
  'YamlDetectionSection',
  json,
  ($checkedConvert) {
    $checkKeys(json, allowedKeys: const ['root_markers', 'manifest_markers']);
    final val = YamlDetectionSection(
      rootMarkers: $checkedConvert(
        'root_markers',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      manifestMarkers: $checkedConvert(
        'manifest_markers',
        (v) => v == null
            ? const YamlManifestMarkersSection()
            : YamlManifestMarkersSection.fromJson(v as Map),
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'rootMarkers': 'root_markers',
    'manifestMarkers': 'manifest_markers',
  },
);

Map<String, dynamic> _$YamlDetectionSectionToJson(
  YamlDetectionSection instance,
) => <String, dynamic>{
  'root_markers': instance.rootMarkers,
  'manifest_markers': instance.manifestMarkers,
};

YamlPathsSection _$YamlPathsSectionFromJson(Map json) => $checkedCreate(
  'YamlPathsSection',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'cache_roots',
        'extra_scan_dirs',
        'sentinel_exact',
        'sentinel_suffixes',
        'internal_metadata_files',
        'upgrade_lock_files',
      ],
    );
    final val = YamlPathsSection(
      cacheRoots: $checkedConvert(
        'cache_roots',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList(),
      ),
      extraScanDirs: $checkedConvert(
        'extra_scan_dirs',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      sentinelExact: $checkedConvert(
        'sentinel_exact',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      sentinelSuffixes: $checkedConvert(
        'sentinel_suffixes',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList(),
      ),
      internalMetadataFiles: $checkedConvert(
        'internal_metadata_files',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList(),
      ),
      upgradeLockFiles: $checkedConvert(
        'upgrade_lock_files',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList(),
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'cacheRoots': 'cache_roots',
    'extraScanDirs': 'extra_scan_dirs',
    'sentinelExact': 'sentinel_exact',
    'sentinelSuffixes': 'sentinel_suffixes',
    'internalMetadataFiles': 'internal_metadata_files',
    'upgradeLockFiles': 'upgrade_lock_files',
  },
);

Map<String, dynamic> _$YamlPathsSectionToJson(YamlPathsSection instance) =>
    <String, dynamic>{
      'cache_roots': instance.cacheRoots,
      'extra_scan_dirs': instance.extraScanDirs,
      'sentinel_exact': instance.sentinelExact,
      'sentinel_suffixes': instance.sentinelSuffixes,
      'internal_metadata_files': instance.internalMetadataFiles,
      'upgrade_lock_files': instance.upgradeLockFiles,
    };

YamlRoutingSection _$YamlRoutingSectionFromJson(Map json) => $checkedCreate(
  'YamlRoutingSection',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'archive_extensions',
        'blob_extensions',
        'detect_executable_magic',
        'normalized_cdc_extensions',
        'normalized_cdc_contains',
        'normalized_cdc_ends_with',
        'normalized_cdc_globs',
      ],
    );
    final val = YamlRoutingSection(
      archiveExtensions: $checkedConvert(
        'archive_extensions',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList(),
      ),
      blobExtensions: $checkedConvert(
        'blob_extensions',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList(),
      ),
      detectExecutableMagic: $checkedConvert(
        'detect_executable_magic',
        (v) => v as bool? ?? true,
      ),
      normalizedCdcExtensions: $checkedConvert(
        'normalized_cdc_extensions',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList(),
      ),
      normalizedCdcContains: $checkedConvert(
        'normalized_cdc_contains',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList(),
      ),
      normalizedCdcEndsWith: $checkedConvert(
        'normalized_cdc_ends_with',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      normalizedCdcGlobs: $checkedConvert(
        'normalized_cdc_globs',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'archiveExtensions': 'archive_extensions',
    'blobExtensions': 'blob_extensions',
    'detectExecutableMagic': 'detect_executable_magic',
    'normalizedCdcExtensions': 'normalized_cdc_extensions',
    'normalizedCdcContains': 'normalized_cdc_contains',
    'normalizedCdcEndsWith': 'normalized_cdc_ends_with',
    'normalizedCdcGlobs': 'normalized_cdc_globs',
  },
);

Map<String, dynamic> _$YamlRoutingSectionToJson(YamlRoutingSection instance) =>
    <String, dynamic>{
      'archive_extensions': instance.archiveExtensions,
      'blob_extensions': instance.blobExtensions,
      'detect_executable_magic': instance.detectExecutableMagic,
      'normalized_cdc_extensions': instance.normalizedCdcExtensions,
      'normalized_cdc_contains': instance.normalizedCdcContains,
      'normalized_cdc_ends_with': instance.normalizedCdcEndsWith,
      'normalized_cdc_globs': instance.normalizedCdcGlobs,
    };

YamlFilterOverridesSection _$YamlFilterOverridesSectionFromJson(
  Map json,
) => $checkedCreate(
  'YamlFilterOverridesSection',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'always_include_exact',
        'always_include_prefixes',
        'verify_staging_host_prefixes',
        'reclassify_when_host_any_prefixes',
      ],
    );
    final val = YamlFilterOverridesSection(
      alwaysIncludeExact: $checkedConvert(
        'always_include_exact',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      alwaysIncludePrefixes: $checkedConvert(
        'always_include_prefixes',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      verifyStagingHostPrefixes: $checkedConvert(
        'verify_staging_host_prefixes',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      reclassifyWhenHostAnyPrefixes: $checkedConvert(
        'reclassify_when_host_any_prefixes',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'alwaysIncludeExact': 'always_include_exact',
    'alwaysIncludePrefixes': 'always_include_prefixes',
    'verifyStagingHostPrefixes': 'verify_staging_host_prefixes',
    'reclassifyWhenHostAnyPrefixes': 'reclassify_when_host_any_prefixes',
  },
);

Map<String, dynamic> _$YamlFilterOverridesSectionToJson(
  YamlFilterOverridesSection instance,
) => <String, dynamic>{
  'always_include_exact': instance.alwaysIncludeExact,
  'always_include_prefixes': instance.alwaysIncludePrefixes,
  'verify_staging_host_prefixes': instance.verifyStagingHostPrefixes,
  'reclassify_when_host_any_prefixes': instance.reclassifyWhenHostAnyPrefixes,
};

YamlFiltersSection _$YamlFiltersSectionFromJson(Map json) => $checkedCreate(
  'YamlFiltersSection',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'ingest_default',
        'ingest_strip_cache',
        'ingest_trim',
        'client_default',
      ],
    );
    final val = YamlFiltersSection(
      ingestDefault: $checkedConvert(
        'ingest_default',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      ingestStripCache: $checkedConvert(
        'ingest_strip_cache',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      ingestTrim: $checkedConvert(
        'ingest_trim',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      clientDefault: $checkedConvert(
        'client_default',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'ingestDefault': 'ingest_default',
    'ingestStripCache': 'ingest_strip_cache',
    'ingestTrim': 'ingest_trim',
    'clientDefault': 'client_default',
  },
);

Map<String, dynamic> _$YamlFiltersSectionToJson(YamlFiltersSection instance) =>
    <String, dynamic>{
      'ingest_default': instance.ingestDefault,
      'ingest_strip_cache': instance.ingestStripCache,
      'ingest_trim': instance.ingestTrim,
      'client_default': instance.clientDefault,
    };

YamlTrimMutationsSection _$YamlTrimMutationsSectionFromJson(
  Map json,
) => $checkedCreate(
  'YamlTrimMutationsSection',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'synthetic_empty_files',
        'strip_manifest_paths',
        'text_patches',
        'pre_ingest_commands',
      ],
    );
    final val = YamlTrimMutationsSection(
      syntheticEmptyFiles: $checkedConvert(
        'synthetic_empty_files',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      stripManifestPaths: $checkedConvert(
        'strip_manifest_paths',
        (v) =>
            (v as List<dynamic>?)?.map((e) => e as String).toList() ?? const [],
      ),
      textPatches: $checkedConvert(
        'text_patches',
        (v) =>
            (v as List<dynamic>?)
                ?.map((e) => YamlTextPatch.fromJson(e as Map))
                .toList() ??
            const [],
      ),
      preIngestCommands: $checkedConvert(
        'pre_ingest_commands',
        (v) =>
            (v as List<dynamic>?)
                ?.map((e) => YamlPreIngestCommand.fromJson(e as Map))
                .toList() ??
            const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'syntheticEmptyFiles': 'synthetic_empty_files',
    'stripManifestPaths': 'strip_manifest_paths',
    'textPatches': 'text_patches',
    'preIngestCommands': 'pre_ingest_commands',
  },
);

Map<String, dynamic> _$YamlTrimMutationsSectionToJson(
  YamlTrimMutationsSection instance,
) => <String, dynamic>{
  'synthetic_empty_files': instance.syntheticEmptyFiles,
  'strip_manifest_paths': instance.stripManifestPaths,
  'text_patches': instance.textPatches,
  'pre_ingest_commands': instance.preIngestCommands,
};

YamlProfileSpec _$YamlProfileSpecFromJson(Map json) => $checkedCreate(
  'YamlProfileSpec',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'id',
        'name',
        'upstream_telemetry',
        'cdc_profile',
        'detection',
        'paths',
        'routing',
        'staging_rewrites',
        'canonical_dedup_rules',
        'filter_overrides',
        'taxonomy_rules',
        'filters',
        'trim_mutations',
        'generated_artifacts',
      ],
    );
    final val = YamlProfileSpec(
      id: $checkedConvert('id', (v) => v as String),
      name: $checkedConvert('name', (v) => v as String?),
      upstreamTelemetry: $checkedConvert(
        'upstream_telemetry',
        (v) => v as String?,
      ),
      cdcProfile: $checkedConvert('cdc_profile', (v) => v as String?),
      detection: $checkedConvert(
        'detection',
        (v) => v == null ? null : YamlDetectionSection.fromJson(v as Map),
      ),
      paths: $checkedConvert(
        'paths',
        (v) => v == null ? null : YamlPathsSection.fromJson(v as Map),
      ),
      routing: $checkedConvert(
        'routing',
        (v) => v == null ? null : YamlRoutingSection.fromJson(v as Map),
      ),
      stagingRewrites: $checkedConvert(
        'staging_rewrites',
        (v) =>
            (v as List<dynamic>?)
                ?.map((e) => YamlStagingRewriteRule.fromJson(e as Map))
                .toList() ??
            const [],
      ),
      canonicalDedupRules: $checkedConvert(
        'canonical_dedup_rules',
        (v) =>
            (v as List<dynamic>?)
                ?.map((e) => YamlCanonicalDedupRule.fromJson(e as Map))
                .toList() ??
            const [],
      ),
      filterOverrides: $checkedConvert(
        'filter_overrides',
        (v) => v == null ? null : YamlFilterOverridesSection.fromJson(v as Map),
      ),
      taxonomyRules: $checkedConvert(
        'taxonomy_rules',
        (v) =>
            (v as List<dynamic>?)
                ?.map((e) => YamlTaxonomyRule.fromJson(e as Map))
                .toList() ??
            const [],
      ),
      filters: $checkedConvert(
        'filters',
        (v) => v == null ? null : YamlFiltersSection.fromJson(v as Map),
      ),
      trimMutations: $checkedConvert(
        'trim_mutations',
        (v) => v == null ? null : YamlTrimMutationsSection.fromJson(v as Map),
      ),
      generatedArtifacts: $checkedConvert(
        'generated_artifacts',
        (v) =>
            (v as List<dynamic>?)
                ?.map((e) => YamlGeneratedArtifactRule.fromJson(e as Map))
                .toList() ??
            const [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'upstreamTelemetry': 'upstream_telemetry',
    'cdcProfile': 'cdc_profile',
    'stagingRewrites': 'staging_rewrites',
    'canonicalDedupRules': 'canonical_dedup_rules',
    'filterOverrides': 'filter_overrides',
    'taxonomyRules': 'taxonomy_rules',
    'trimMutations': 'trim_mutations',
    'generatedArtifacts': 'generated_artifacts',
  },
);

Map<String, dynamic> _$YamlProfileSpecToJson(YamlProfileSpec instance) =>
    <String, dynamic>{
      'id': instance.id,
      'name': instance.name,
      'upstream_telemetry': instance.upstreamTelemetry,
      'cdc_profile': instance.cdcProfile,
      'detection': instance.detection,
      'paths': instance.paths,
      'routing': instance.routing,
      'staging_rewrites': instance.stagingRewrites,
      'canonical_dedup_rules': instance.canonicalDedupRules,
      'filter_overrides': instance.filterOverrides,
      'taxonomy_rules': instance.taxonomyRules,
      'filters': instance.filters,
      'trim_mutations': instance.trimMutations,
      'generated_artifacts': instance.generatedArtifacts,
    };

const _$YamlProfileSpecJsonSchema = {
  r'$schema': 'https://json-schema.org/draft/2020-12/schema',
  'type': 'object',
  'properties': {
    'id': {
      'type': 'string',
      'description': 'Unique profile identifier (e.g. `flutter`).',
    },
    'name': {
      'type': 'string',
      'description': 'Human-readable profile description.',
    },
    'upstream_telemetry': {
      'type': 'string',
      'description': 'Optional upstream telemetry provider (`flutter_gcs_precache` or `null`).',
    },
    'cdc_profile': {
      'type': 'string',
      'description': 'Optional default FastCDC chunking profile name (`t0`, `c32k`, `c24k`, `c16k`, `c12k`, `c8k`, `c4k`, `c2k`).',
    },
    'detection': {
      r'$ref': r'#/$defs/YamlDetectionSection',
      'description': 'Directory and manifest auto-detection markers.',
    },
    'paths': {
      r'$ref': r'#/$defs/YamlPathsSection',
      'description':
          'Cache roots, completion sentinels, and internal metadata files.',
    },
    'routing': {
      r'$ref': r'#/$defs/YamlRoutingSection',
      'description': 'Tri-Path routing configuration (`archive`, `blob`, `normalizedCdc`, `cdc`).',
    },
    'staging_rewrites': {
      'type': 'array',
      'items': {r'$ref': r'#/$defs/YamlStagingRewriteRule'},
      'description':
          'Multi-host staging directory rewrite and supersede rules.',
      'default': [],
    },
    'canonical_dedup_rules': {
      'type': 'array',
      'items': {r'$ref': r'#/$defs/YamlCanonicalDedupRule'},
      'description': 'Canonical path deduplication rules.',
      'default': [],
    },
    'filter_overrides': {
      r'$ref': r'#/$defs/YamlFilterOverridesSection',
      'description': 'ComponentFilter override and reclassification rules.',
    },
    'taxonomy_rules': {
      'type': 'array',
      'items': {r'$ref': r'#/$defs/YamlTaxonomyRule'},
      'description': 'Ordered artifact taxonomy classification rules (first match wins; falls back to `ConventionArtifactClassifier`).',
      'default': [],
    },
    'filters': {
      r'$ref': r'#/$defs/YamlFiltersSection',
      'description':
          'Default gitignore-style path filters for ingest and client sync.',
    },
    'trim_mutations': {
      r'$ref': r'#/$defs/YamlTrimMutationsSection',
      'description':
          'Trim-mode file mutations, text patches, and `pre_ingest_commands`.',
    },
    'generated_artifacts': {
      'type': 'array',
      'items': {r'$ref': r'#/$defs/YamlGeneratedArtifactRule'},
      'description': 'Post-sync generated local artifacts (e.g. JIT snapshot warmup commands) with `PACHUNK_TARGET_DIR` and `PACHUNK_OUTPUT_PATH`.',
      'default': [],
    },
  },
  'required': ['id'],
  r'$defs': {
    'YamlManifestMarkersSection': {
      'type': 'object',
      'properties': {
        'has_engine_revision': {
          'type': 'boolean',
          'description': 'Whether a non-empty `manifest.engineRevision` identifies this profile.',
          'default': false,
        },
        'exact_paths': {
          'type': 'array',
          'items': {'type': 'string'},
          'description':
              'Exact manifest artifact paths that identify this profile.',
          'default': [],
        },
        'path_prefixes': {
          'type': 'array',
          'items': {'type': 'string'},
          'description':
              'Manifest artifact path prefixes that identify this profile.',
          'default': [],
        },
      },
    },
    'YamlDetectionSection': {
      'type': 'object',
      'properties': {
        'root_markers': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Relative file or directory paths whose presence in a target directory auto-selects this profile.',
          'default': [],
        },
        'manifest_markers': {
          r'$ref': r'#/$defs/YamlManifestMarkersSection',
          'description': 'Heuristics for auto-selecting this profile from a `ReleaseManifest`.',
        },
      },
    },
    'YamlPathsSection': {
      'type': 'object',
      'properties': {
        'cache_roots': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Relative directory roots treated as tool caches (used by `--cache-only` and `isCachePath`).',
        },
        'extra_scan_dirs': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Directories that must still be traversed during `--trim` ingest even when parent directories are filtered.',
          'default': [],
        },
        'sentinel_exact': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Exact relative paths of completion stamp/sentinel files committed last during Zero-CAS upgrade.',
          'default': [],
        },
        'sentinel_suffixes': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Filename suffixes (e.g. `.stamp`) treated as completion sentinel files.',
        },
        'internal_metadata_files': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Internal metadata filenames in the installation root preserved across Zero-CAS orphan cleanup.',
        },
        'upgrade_lock_files': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Relative file paths of upgrade lockfiles acquired in order with FileMode.append and preserved across cleanup.',
        },
      },
    },
    'YamlRoutingSection': {
      'type': 'object',
      'properties': {
        'archive_extensions': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Archive extensions unrolled into virtual member entries (`\\x1F`).',
        },
        'blob_extensions': {
          'type': 'array',
          'items': {'type': 'string'},
          'description':
              'Whole-file Zstd blob extensions (`RoutingType.blob`).',
        },
        'detect_executable_magic': {
          'type': 'boolean',
          'description': 'Whether to inspect the first 64 header bytes for ELF, Mach-O, PE/COFF, or Wasm magic bytes.',
          'default': true,
        },
        'normalized_cdc_extensions': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Lowercase extensions routed through Zucchini/FastCDC (`RoutingType.normalizedCdc`).',
        },
        'normalized_cdc_contains': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Lowercase path substrings routed through `RoutingType.normalizedCdc`.',
        },
        'normalized_cdc_ends_with': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Lowercase path suffixes routed through `RoutingType.normalizedCdc`.',
          'default': [],
        },
        'normalized_cdc_globs': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Glob or `re:` patterns routed through `RoutingType.normalizedCdc`.',
          'default': [],
        },
      },
    },
    'YamlStagingRewriteRule': {
      'type': 'object',
      'properties': {
        'match_regex': {
          'type': 'string',
          'description': r'Regular expression matching multi-host staging paths (`$1`=OS, `$2`=arch, `$3`=rest).',
        },
        'target_template': {
          'type': 'string',
          'description':
              r'Canonical target path template using capture group `$3`.',
        },
        'empty_rest_target': {
          'type': 'string',
          'description':
              r'Optional target path when capture group `$3` is empty.',
        },
        'os_aliases': {
          'type': 'object',
          'additionalProperties': {'type': 'string'},
          'description': 'Mapping from raw OS token (e.g. `darwin`, `mac`, `win`) to canonical OS (`macos`, `linux`, `windows`).',
          'default': {},
        },
        'arch_aliases': {
          'type': 'object',
          'additionalProperties': {'type': 'string'},
          'description': 'Mapping from raw architecture token (e.g. `amd64`, `aarch64`) to canonical arch (`x64`, `arm64`, `riscv64`).',
          'default': {},
        },
        'default_arch': {
          'type': 'string',
          'description':
              r'Fallback architecture when capture group `$2` is omitted.',
        },
        'component': {
          'type': 'string',
          'description': 'Component assigned to rewritten staging artifacts.',
          'default': 'universal',
        },
        'sub_component': {
          'type': 'string',
          'description':
              'Sub-component assigned to rewritten staging artifacts.',
        },
        'is_required': {
          'type': 'boolean',
          'description': 'Whether rewritten staging artifacts are required for all installs.',
          'default': true,
        },
        'is_debug_symbol': {
          'type': 'boolean',
          'description':
              'Whether rewritten staging artifacts are debug symbols.',
          'default': false,
        },
        'supersede_prefixes': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Path prefixes superseded and dropped when at least one staging artifact matches this rule.',
          'default': [],
        },
        'supersede_globs': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Glob or `re:` patterns superseded and dropped when at least one staging artifact matches this rule.',
          'default': [],
        },
      },
      'required': ['match_regex', 'target_template'],
    },
    'YamlCanonicalDedupRule': {
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'description': 'Optional rule identifier.'},
        'when_any_prefix': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Canonical path prefixes whose presence triggers this deduplication rule.',
          'default': [],
        },
        'drop_globs': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Glob or `re:` patterns of redundant legacy paths to drop when triggered.',
          'default': [],
        },
      },
    },
    'YamlFilterOverridesSection': {
      'type': 'object',
      'properties': {
        'always_include_exact': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Exact manifest paths always included regardless of component filter.',
          'default': [],
        },
        'always_include_prefixes': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Manifest path prefixes always included regardless of component filter.',
          'default': [],
        },
        'verify_staging_host_prefixes': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Staging path prefixes whose resolved `host_os`/`host_arch` must match the active `ComponentFilter`.',
          'default': [],
        },
        'reclassify_when_host_any_prefixes': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Path prefixes reclassified on the fly when manifest `host_os` or `host_arch` is `any`.',
          'default': [],
        },
      },
    },
    'YamlSubComponentCondition': {
      'type': 'object',
      'properties': {
        'contains': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Substrings that must appear in the lowercased path.',
          'default': [],
        },
        'ends_with': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Suffixes that the lowercased path must end with.',
          'default': [],
        },
        'is_debug_symbol': {
          'type': 'boolean',
          'description':
              'Optional requirement on the evaluated `is_debug_symbol` flag.',
        },
        'is_archive_or_jar': {
          'type': 'boolean',
          'description': 'Match when the artifact is a `.jar` or virtual archive member (`\\x1F`).',
        },
        'build_mode': {
          'type': 'string',
          'description': 'Optional requirement on the evaluated `build_mode` (or `!release` negation).',
        },
        'value': {
          'type': 'string',
          'description':
              'Sub-component value assigned when this condition matches.',
        },
      },
      'required': ['value'],
    },
    'YamlTaxonomyRule': {
      'type': 'object',
      'properties': {
        'name': {
          'type': 'string',
          'description': 'Rule identifier for debugging and auditability.',
        },
        'exclude_contains': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Lowercase path substrings that disqualify this rule from matching.',
          'default': [],
        },
        'starts_with': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Lowercase path prefixes matched by this rule.',
          'default': [],
        },
        'contains': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Lowercase path substrings matched by this rule.',
          'default': [],
        },
        'ends_with': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Lowercase path suffixes matched by this rule.',
          'default': [],
        },
        'exact': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Exact lowercase relative paths matched by this rule.',
          'default': [],
        },
        'regex': {
          'type': 'string',
          'description': 'Optional regular expression pattern matched against the lowercase relative path.',
        },
        'match_all': {
          'type': 'boolean',
          'description': 'Catch-all fallback rule matching any path not matched by earlier rules.',
          'default': false,
        },
        'component': {
          'type': 'string',
          'description': 'Target component (`universal`, `web`, `android`, `ios`, `macos`, `linux`, `windows`, `fuchsia`).',
        },
        'sub_component': {
          'type': 'string',
          'description': 'Default sub-component when no `sub_component_when` entry matches.',
        },
        'sub_component_when': {
          'type': 'array',
          'items': {r'$ref': r'#/$defs/YamlSubComponentCondition'},
          'description': 'Ordered conditional sub-component overrides.',
          'default': [],
        },
        'host_os': {
          'type': 'string',
          'description': r'Host OS (`any`, `linux`, `macos`, `windows`, or `$infer_os`, `$infer_os_with_ext`, `$infer_host_tuple_os`).',
          'default': 'any',
        },
        'host_arch': {
          'type': 'string',
          'description': r'Host architecture (`any`, `x64`, `arm64`, or `$infer_arch`, `$infer_arch_default_x64`, `$infer_host_tuple_arch`).',
          'default': 'any',
        },
        'target_abi': {
          'type': 'string',
          'description': r'Target ABI (`any`, `arm64`, `arm`, `x64`, `x86`, or `$infer_android_abi`).',
          'default': 'any',
        },
        'build_mode': {
          'type': 'string',
          'description': r'Build mode (`any`, `debug`, `profile`, `release`, or `$infer_build_mode`, `$infer_android_build_mode`).',
          'default': 'any',
        },
        'is_required': {
          'type': 'boolean',
          'description': 'Whether matching artifacts are always required regardless of component filters.',
          'default': false,
        },
        'is_debug_symbol': {
          'type': 'boolean',
          'description': 'Whether matching artifacts are debug symbols (`true` / `false`).',
          'default': false,
        },
        'is_debug_symbol_expr': {
          'type': 'string',
          'description': r'Optional dynamic debug symbol extractor (`$is_pdb` or `$is_dsym`). Overrides `is_debug_symbol` when set.',
        },
        'use_staging_host': {
          'type': 'boolean',
          'description': 'Whether to inherit `host_os` and `host_arch` from `staging_rewrites` when the path matches a staging rule.',
          'default': false,
        },
      },
      'required': ['name', 'component'],
    },
    'YamlFiltersSection': {
      'type': 'object',
      'properties': {
        'ingest_default': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Default gitignore-style exclude/include patterns (`!` re-includes) applied during ingest.',
          'default': [],
        },
        'ingest_strip_cache': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Additional exclude/include patterns applied when `--strip-cache` is enabled.',
          'default': [],
        },
        'ingest_trim': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Additional exclude/include patterns applied when `--trim` is enabled.',
          'default': [],
        },
        'client_default': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Default exclude/include patterns applied on the client during Zero-CAS sync.',
          'default': [],
        },
      },
    },
    'YamlTextReplacement': {
      'type': 'object',
      'properties': {
        'literal': {
          'type': 'string',
          'description': 'Exact literal string to search for.',
        },
        'regex': {
          'type': 'string',
          'description': r'Regular expression pattern to search for (supports `$1`, `$2` capture groups in `with`).',
        },
        'with': {'type': 'string', 'description': 'Replacement string.'},
        'first_only': {
          'type': 'boolean',
          'description': 'Whether to replace only the first occurrence (`true`) or all occurrences (`false`).',
          'default': true,
        },
      },
      'required': ['with'],
    },
    'YamlTextPatch': {
      'type': 'object',
      'properties': {
        'path': {
          'type': 'string',
          'description':
              'Relative path of the file to patch inside the source directory.',
        },
        'skip_if_contains': {
          'type': 'string',
          'description': 'Skip applying this patch if the file already contains this substring.',
        },
        'replacements': {
          'type': 'array',
          'items': {r'$ref': r'#/$defs/YamlTextReplacement'},
          'description':
              'Ordered list of literal or regex replacements to apply.',
          'default': [],
        },
      },
      'required': ['path'],
    },
    'YamlWhenCondition': {
      'type': 'object',
      'properties': {
        'trim': {
          'type': 'boolean',
          'description': 'Require `--trim` to match this boolean when set.',
        },
        'strip_cache': {
          'type': 'boolean',
          'description':
              'Require `--strip-cache` to match this boolean when set.',
        },
        'strategy': {
          'type': 'string',
          'description': 'Require the active ingest strategy (`sealed` or `head`) to match when set.',
        },
      },
    },
    'YamlPreIngestCommand': {
      'type': 'object',
      'properties': {
        'name': {
          'type': 'string',
          'description':
              'Unique command identifier (e.g. `compile_flutter_tools_dill`).',
        },
        'when': {
          r'$ref': r'#/$defs/YamlWhenCondition',
          'description':
              'Optional execution guard (`trim`, `strip_cache`, `strategy`).',
        },
        'outputs': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': r'Relative manifest paths synthesized by this command inside `$PACHUNK_SYNTHETIC_DIR`.',
          'default': [],
        },
        'run': {
          'type': 'string',
          'description': 'Multi-line POSIX shell script (`sh -c`) executed with working directory `\$PACHUNK_SOURCE_DIR`.\n\nInjected environment variables: `PACHUNK_SOURCE_DIR` (`SOURCE_DIR`),\n`PACHUNK_SYNTHETIC_DIR` (`SYNTHETIC_DIR`), `PACHUNK_VERSION` (`VERSION`),\n`PACHUNK_STRATEGY`, `PACHUNK_TRIM`, `PACHUNK_STRIP_CACHE`, `PACHUNK_DART_EXECUTABLE`.',
        },
        'run_windows': {
          'type': 'string',
          'description': 'Optional multi-line PowerShell script executed on Windows instead of `run`.',
        },
      },
      'required': ['name', 'run'],
    },
    'YamlTrimMutationsSection': {
      'type': 'object',
      'properties': {
        'synthetic_empty_files': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': r'0-byte stub files synthesized in `$PACHUNK_SYNTHETIC_DIR` when `--trim` is active.',
          'default': [],
        },
        'strip_manifest_paths': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Relative paths stripped from the final manifest when `--trim` is active (e.g. `.dill` intermediate after `.snapshot` compilation).',
          'default': [],
        },
        'text_patches': {
          'type': 'array',
          'items': {r'$ref': r'#/$defs/YamlTextPatch'},
          'description': r'Declarative literal/regex text patches applied in `$PACHUNK_SYNTHETIC_DIR` when `--trim` is active.',
          'default': [],
        },
        'pre_ingest_commands': {
          'type': 'array',
          'items': {r'$ref': r'#/$defs/YamlPreIngestCommand'},
          'description': 'Pre-ingest shell commands (`run: |`) executed in `\$PACHUNK_SOURCE_DIR`.\n\nInjected environment variables: `PACHUNK_SOURCE_DIR` (`SOURCE_DIR`),\n`PACHUNK_SYNTHETIC_DIR` (`SYNTHETIC_DIR`), `PACHUNK_VERSION` (`VERSION`),\n`PACHUNK_STRATEGY`, `PACHUNK_TRIM`, `PACHUNK_STRIP_CACHE`, `PACHUNK_DART_EXECUTABLE`.',
          'default': [],
        },
      },
    },
    'YamlGeneratedArtifactRule': {
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'description': 'Rule identifier.'},
        'output_path': {
          'type': 'string',
          'description': r'Relative path of the generated output artifact inside `$PACHUNK_TARGET_DIR`.',
        },
        'required_input_path': {
          'type': 'string',
          'description': 'Optional relative path of an input file that must exist before running this rule.',
        },
        'invalidate_on_update_globs': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Glob or `re:` patterns of updated manifest artifacts that invalidate the generated file.',
          'default': [],
        },
        'record_in_fast_cache': {
          'type': 'boolean',
          'description': 'Whether to hash and record the generated file in `.fast_cache.fb` after warmup.',
          'default': true,
        },
        'preserve_across_cleanup': {
          'type': 'boolean',
          'description': 'Whether to preserve the generated file across Zero-CAS orphan cleanup.',
          'default': true,
        },
        'run': {
          'type': 'string',
          'description': 'Multi-line POSIX shell script (`sh -c`) executed with working directory `\$PACHUNK_TARGET_DIR`.\n\nInjected environment variables: `PACHUNK_TARGET_DIR` (`TARGET_DIR`),\n`PACHUNK_OUTPUT_PATH` (`OUTPUT_PATH`, `OUTPUT_FILE`).',
        },
        'run_windows': {
          'type': 'string',
          'description': 'Optional multi-line PowerShell script executed on Windows instead of `run`.',
        },
      },
      'required': ['output_path', 'run'],
    },
  },
};
