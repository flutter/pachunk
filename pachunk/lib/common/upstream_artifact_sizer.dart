// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../ci/flutter_precacher.dart';
import '../manifest_model.dart';
import 'component_filter.dart';
import 'schema.dart';

/// Represents a single upstream archive downloaded by standard `flutter precache`
/// or `bin/internal/update_dart_sdk.sh` from Google Cloud Storage.
class UpstreamDownloadArtifact {
  /// Display category matching `flutter precache` output (e.g. 'Android SDK',
  /// 'Android Internal Build Artifacts', 'Web SDK', 'Flutter SDK', 'Linux SDK',
  /// 'MacOS SDK', 'Windows SDK', 'iOS SDK', 'Font Subsets', 'Dart SDK').
  final String category;

  /// Friendly artifact name shown in `flutter precache` (e.g. 'android-arm64',
  /// 'android-arm64-release/linux-x64', 'linux-x64', 'dart-sdk-linux-x64').
  final String name;

  /// Relative path under `flutter_infra_release/flutter/<engineRevision>/`.
  final String urlPath;

  /// Component tag ('universal', 'android', 'ios', 'web', 'linux', 'macos', 'windows').
  final String component;

  /// Sub-component tag ('gen_snapshot', 'maven', 'web_sdk', 'core', 'desktop',
  /// 'ios_sdk', 'font_subset', 'dart_sdk').
  final String subComponent;

  /// Host operating system ('linux', 'macos', 'windows', 'any').
  final String hostOs;

  /// Host CPU architecture ('x64', 'arm64', 'any').
  final String hostArch;

  /// Target ABI ('arm64', 'arm', 'x64', 'x86', 'any').
  final String targetAbi;

  /// Build mode ('debug', 'profile', 'release', 'any').
  final String buildMode;

  /// True if downloaded by `flutter precache` into `bin/cache/downloads`;
  /// false if downloaded by `update_dart_sdk.sh` into `bin/cache/`.
  final bool isPrecacheArtifact;

  /// Compressed download size in bytes reported by HTTP `HEAD` (`content-length`).
  final int wireBytes;

  const UpstreamDownloadArtifact({
    required this.category,
    required this.name,
    required this.urlPath,
    required this.component,
    required this.subComponent,
    this.hostOs = 'any',
    this.hostArch = 'any',
    this.targetAbi = 'any',
    this.buildMode = 'any',
    this.isPrecacheArtifact = true,
    required this.wireBytes,
  });

  UpstreamDownloadArtifact copyWith({int? wireBytes}) {
    return UpstreamDownloadArtifact(
      category: category,
      name: name,
      urlPath: urlPath,
      component: component,
      subComponent: subComponent,
      hostOs: hostOs,
      hostArch: hostArch,
      targetAbi: targetAbi,
      buildMode: buildMode,
      isPrecacheArtifact: isPrecacheArtifact,
      wireBytes: wireBytes ?? this.wireBytes,
    );
  }

  /// Checks whether standard `flutter precache` on [targetHostOs]-[targetHostArch]
  /// downloads this artifact by default (when running `flutter precache` with default flags).
  bool matchesDefaultPrecacheForHost(
    String targetHostOs,
    String targetHostArch,
  ) {
    if (hostOs != 'any' && hostOs != targetHostOs) {
      return false;
    }
    if (hostArch != 'any' && hostArch != targetHostArch) {
      return false;
    }
    // By default `flutter precache` enables:
    // universal, android (all ABIs + gen_snapshot), web, and the host's desktop/iOS target.
    if (component == 'universal' ||
        component == 'android' ||
        component == 'web') {
      return true;
    }
    if (component == targetHostOs) {
      return true;
    }
    if (targetHostOs == 'macos' && component == 'ios') {
      return true;
    }
    return false;
  }

  /// Checks whether this upstream archive is needed for a given [ComponentFilter].
  bool matchesComponentFilter(ComponentFilter filter) {
    final effectiveHostOs = filter.hostOs == 'any'
        ? _detectHostOs()
        : filter.hostOs;
    final effectiveHostArch = filter.hostArch == 'any'
        ? _detectHostArch()
        : filter.hostArch;

    if (hostOs != 'any' &&
        effectiveHostOs != 'any' &&
        hostOs != effectiveHostOs) {
      return false;
    }
    if (hostArch != 'any' &&
        effectiveHostArch != 'any' &&
        hostArch != effectiveHostArch) {
      return false;
    }
    if (targetAbi != 'any' && !filter.targetAbis.contains(targetAbi)) {
      return false;
    }
    if (buildMode != 'any' && !filter.buildModes.contains(buildMode)) {
      return false;
    }
    if (component != 'universal' && !filter.components.contains(component)) {
      return false;
    }
    return true;
  }

  factory UpstreamDownloadArtifact.fromJson(Map<String, dynamic> json) {
    return UpstreamDownloadArtifact(
      category: json['category'] as String? ?? 'Other',
      name: json['name'] as String? ?? '',
      urlPath: json['url_path'] as String? ?? '',
      component: json['component'] as String? ?? 'universal',
      subComponent: json['sub_component'] as String? ?? 'core',
      hostOs: json['host_os'] as String? ?? 'any',
      hostArch: json['host_arch'] as String? ?? 'any',
      targetAbi: json['target_abi'] as String? ?? 'any',
      buildMode: json['build_mode'] as String? ?? 'any',
      isPrecacheArtifact: json['is_precache_artifact'] as bool? ?? true,
      wireBytes: (json['wire_bytes'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
    'category': category,
    'name': name,
    'url_path': urlPath,
    'component': component,
    'sub_component': subComponent,
    'host_os': hostOs,
    'host_arch': hostArch,
    'target_abi': targetAbi,
    'build_mode': buildMode,
    'is_precache_artifact': isPrecacheArtifact,
    'wire_bytes': wireBytes,
  };

  static String _detectHostOs() => switch (Platform.operatingSystem) {
    'linux' => 'linux',
    'macos' => 'macos',
    'windows' => 'windows',
    _ => 'linux',
  };

  static String _detectHostArch() {
    final v = Platform.version.toLowerCase();
    if (v.contains('arm64') || v.contains('aarch64')) return 'arm64';
    return 'x64';
  }
}

/// Represents an upstream archive (`zip`/`tgz`) that would have been downloaded in full
/// by standard Flutter because one or more of its constituent files were updated.
class TriggeredPackageDownload {
  final int packageIndex;
  final String packageName;
  final String category;
  final int wireBytes;
  final int updatedFilesCount;

  const TriggeredPackageDownload({
    required this.packageIndex,
    required this.packageName,
    this.category = 'Engine / SDK Archive',
    required this.wireBytes,
    required this.updatedFilesCount,
  });

  Map<String, dynamic> toJson() => {
    'package_index': packageIndex,
    'package_name': packageName,
    'category': category,
    'wire_bytes': wireBytes,
    'updated_files_count': updatedFilesCount,
  };
}

/// Aggregated upstream download comparison metrics for a specific upgrade or install session.
class UpstreamComparisonStats {
  final String? sourceRelease;
  final String? sourceEngineRevision;
  final String? targetEngineRevision;
  final String hostOs;
  final String hostArch;

  /// Sum of HTTP `HEAD` sizes for standard `flutter precache` (`bin/cache/downloads`) on [hostOs]-[hostArch].
  final int precacheWireBytes;

  /// HTTP `HEAD` size of `dart-sdk-<hostOs>-<hostArch>.zip` downloaded by `update_dart_sdk.sh`.
  final int dartSdkWireBytes;

  /// Sum of HTTP `HEAD` sizes for upstream archives matching the active [ComponentFilter] (including Dart SDK).
  final int filteredUpstreamWireBytes;

  /// Uncompressed on-disk byte size of the full unfiltered multi-host manifest.
  final int fullManifestUncompressedBytes;

  /// Uncompressed on-disk byte size of a standard single-host install (all default `flutter precache` components for [hostOs]-[hostArch]).
  final int standardHostInstallUncompressedBytes;

  /// Ordered breakdown of `flutter precache` category -> `(wireBytes, archiveCount)`.
  final Map<String, ({int wireBytes, int count})> categoryBreakdown;

  /// Individual matched `flutter precache` and `update_dart_sdk` artifacts.
  final List<UpstreamDownloadArtifact> hostArtifacts;

  /// Specific upstream archives triggered by the files that were actually updated in this session (`artifactsToUpdate`).
  final List<TriggeredPackageDownload> triggeredPackages;

  /// Count of updated files that map to upstream binary packages.
  final int updatedPackageFilesCount;

  const UpstreamComparisonStats({
    this.sourceRelease,
    this.sourceEngineRevision,
    this.targetEngineRevision,
    required this.hostOs,
    required this.hostArch,
    required this.precacheWireBytes,
    required this.dartSdkWireBytes,
    required this.filteredUpstreamWireBytes,
    this.fullManifestUncompressedBytes = 0,
    this.standardHostInstallUncompressedBytes = 0,
    this.categoryBreakdown = const {},
    this.hostArtifacts = const [],
    this.triggeredPackages = const [],
    this.updatedPackageFilesCount = 0,
  });

  /// Total wire bytes of the specific upstream packages that would have been downloaded
  /// for the files updated in this session.
  int get triggeredPackagesWireBytes =>
      triggeredPackages.fold<int>(0, (sum, p) => sum + p.wireBytes);

  /// Total wire bytes downloaded by standard `flutter upgrade` + `flutter precache`
  /// (i.e. `update_dart_sdk` zip + `flutter precache` archives).
  int get totalStandardUpgradeWireBytes => precacheWireBytes + dartSdkWireBytes;

  /// True if the engine revision changed between [sourceEngineRevision] and [targetEngineRevision]
  /// (or if doing a fresh install / unknown source revision).
  bool get didEngineChange =>
      sourceEngineRevision == null ||
      targetEngineRevision == null ||
      sourceEngineRevision!.isEmpty ||
      targetEngineRevision!.isEmpty ||
      sourceEngineRevision != targetEngineRevision;

  Map<String, dynamic> toJson() => {
    if (sourceRelease != null) 'source_release': sourceRelease,
    if (sourceEngineRevision != null)
      'source_engine_revision': sourceEngineRevision,
    if (targetEngineRevision != null)
      'target_engine_revision': targetEngineRevision,
    'host_os': hostOs,
    'host_arch': hostArch,
    'engine_changed': didEngineChange,
    'precache_wire_bytes': precacheWireBytes,
    'dart_sdk_wire_bytes': dartSdkWireBytes,
    'total_standard_upgrade_wire_bytes': totalStandardUpgradeWireBytes,
    'filtered_upstream_wire_bytes': filteredUpstreamWireBytes,
    'full_manifest_uncompressed_bytes': fullManifestUncompressedBytes,
    'standard_host_install_uncompressed_bytes':
        standardHostInstallUncompressedBytes,
    'category_breakdown': categoryBreakdown.map(
      (k, v) => MapEntry(k, {'wire_bytes': v.wireBytes, 'count': v.count}),
    ),
    if (triggeredPackages.isNotEmpty) ...{
      'updated_package_files_count': updatedPackageFilesCount,
      'triggered_packages_wire_bytes': triggeredPackagesWireBytes,
      'triggered_packages': triggeredPackages.map((p) => p.toJson()).toList(),
    },
  };
}

/// Queries Google Cloud Storage via HTTP `HEAD` requests to record exact compressed
/// download sizes of upstream `flutter precache` and `update_dart_sdk` archives.
class UpstreamArtifactSizer {
  static const String kDefaultStorageBaseUrl = 'https://storage.googleapis.com';

  /// In-memory cache of probed engine revisions -> list of sized artifacts.
  static final Map<String, List<UpstreamDownloadArtifact>> _memoryCache = {};

  /// Returns true if [engineRevision] looks like a valid 40-character hex Git SHA.
  static bool isValidEngineSha(String? engineRevision) {
    if (engineRevision == null || engineRevision.length != 40) return false;
    if (engineRevision == '0000000000000000000000000000000000000000') {
      return false;
    }
    return RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(engineRevision);
  }

  /// Cached immutable full multi-host catalog of upstream archives.
  static final List<UpstreamDownloadArtifact> _kFullCatalog =
      List<UpstreamDownloadArtifact>.unmodifiable(_createArtifactCatalog());

  /// Precomputed $O(1)$ lookup map from `urlPath` to [UpstreamDownloadArtifact].
  static final Map<String, UpstreamDownloadArtifact> kCatalogByUrlPath =
      Map<String, UpstreamDownloadArtifact>.unmodifiable({
        for (final item in _kFullCatalog) item.urlPath: item,
      });

  /// Enumerates the catalog of upstream archives downloaded by `flutter precache`
  /// and `update_dart_sdk` across supported host platforms (`linux`, `macos`, `windows`)
  /// or for a specific [hostOs] and [hostArch].
  static List<UpstreamDownloadArtifact> buildArtifactCatalog({
    String? hostOs,
    String? hostArch,
  }) => _filterCatalogByHost(_kFullCatalog, hostOs: hostOs, hostArch: hostArch);

  static List<UpstreamDownloadArtifact> _filterCatalogByHost(
    List<UpstreamDownloadArtifact> items, {
    String? hostOs,
    String? hostArch,
  }) {
    if (hostOs == null && hostArch == null) {
      return items;
    }
    return items
        .where((item) => _matchesHostTuple(item, hostOs, hostArch))
        .toList();
  }

  static bool _matchesHostTuple(
    UpstreamDownloadArtifact item,
    String? hostOs,
    String? hostArch,
  ) {
    final osMatch =
        hostOs == null ||
        hostOs == 'any' ||
        item.hostOs == 'any' ||
        item.hostOs == hostOs;
    final archMatch =
        hostArch == null ||
        hostArch == 'any' ||
        item.hostArch == 'any' ||
        item.hostArch == hostArch;
    return osMatch && archMatch;
  }

  static const List<(String, String, String)> _kHostPlatformTuples = [
    ('linux', 'x64', 'linux-x64'),
    ('linux', 'arm64', 'linux-arm64'),
    ('macos', 'x64', 'darwin-x64'),
    ('macos', 'arm64', 'darwin-arm64'),
    ('windows', 'x64', 'windows-x64'),
    ('windows', 'arm64', 'windows-arm64'),
  ];

  static UpstreamDownloadArtifact _art(
    String category,
    String name,
    String urlPath,
    String component,
    String subComponent, {
    String hostOs = 'any',
    String hostArch = 'any',
    String targetAbi = 'any',
    String buildMode = 'any',
    bool isPrecache = true,
  }) {
    return UpstreamDownloadArtifact(
      category: category,
      name: name,
      urlPath: urlPath,
      component: component,
      subComponent: subComponent,
      hostOs: hostOs,
      hostArch: hostArch,
      targetAbi: targetAbi,
      buildMode: buildMode,
      isPrecacheArtifact: isPrecache,
      wireBytes: 0,
    );
  }

  static List<UpstreamDownloadArtifact> _createArtifactCatalog() {
    return <UpstreamDownloadArtifact>[
      // 0. Dart SDK (downloaded by bin/internal/update_dart_sdk.sh)
      for (final (os, arch, dirName) in _kHostPlatformTuples)
        _art(
          'Dart SDK',
          'dart-sdk-$dirName',
          'dart-sdk-$dirName.zip',
          'universal',
          'dart_sdk',
          hostOs: os,
          hostArch: arch,
          isPrecache: false,
        ),

      // 1. Android SDK (gen_snapshot binaries per host OS)
      ..._createAndroidGenSnapshotCatalog(),

      // 2. Android Internal Build Artifacts (10 archives)
      for (final (name, abi, mode) in const [
        ('android-x86', 'x86', 'debug'),
        ('android-x64', 'x64', 'debug'),
        ('android-arm', 'arm', 'debug'),
        ('android-arm-profile', 'arm', 'profile'),
        ('android-arm-release', 'arm', 'release'),
        ('android-arm64', 'arm64', 'debug'),
        ('android-arm64-profile', 'arm64', 'profile'),
        ('android-arm64-release', 'arm64', 'release'),
        ('android-x64-profile', 'x64', 'profile'),
        ('android-x64-release', 'x64', 'release'),
      ])
        _art(
          'Android Internal Build Artifacts',
          name,
          '$name/artifacts.zip',
          'android',
          'maven',
          targetAbi: abi,
          buildMode: mode,
        ),

      // 3. iOS SDK (macOS host)
      for (final (name, mode) in const [
        ('ios', 'debug'),
        ('ios-profile', 'profile'),
        ('ios-release', 'release'),
      ])
        _art(
          'iOS SDK',
          name,
          '$name/artifacts.zip',
          'ios',
          'ios_sdk',
          hostOs: 'macos',
          targetAbi: 'arm64',
          buildMode: mode,
        ),

      // 4. Web SDK
      _art(
        'Web SDK',
        'flutter-web-sdk',
        'flutter-web-sdk.zip',
        'web',
        'web_sdk',
      ),

      // 5. Flutter SDK (sky_engine, flutter_gpu, patched_sdk, host engine tools)
      for (final name in const [
        'sky_engine',
        'flutter_gpu',
        'flutter_patched_sdk',
        'flutter_patched_sdk_product',
      ])
        _art('Flutter SDK', name, '$name.zip', 'universal', 'core'),
      for (final (os, arch, dirName) in _kHostPlatformTuples)
        _art(
          'Flutter SDK',
          dirName,
          '$dirName/artifacts.zip',
          'universal',
          'core',
          hostOs: os,
          hostArch: arch,
        ),

      // 6–8. Desktop SDKs (Windows, MacOS, Linux)
      ..._createDesktopSdkCatalog(),

      // 11. Font Subsets
      for (final (os, arch, dirName) in _kHostPlatformTuples)
        _art(
          'Font Subsets',
          '$dirName/font-subset',
          '$dirName/font-subset.zip',
          'universal',
          'font_subset',
          hostOs: os,
          hostArch: arch,
        ),
    ];
  }

  static List<UpstreamDownloadArtifact> _createAndroidGenSnapshotCatalog() {
    const hosts = [
      ('linux', 'linux-x64'),
      ('macos', 'darwin-x64'),
      ('windows', 'windows-x64'),
    ];
    const targets = [
      ('arm', 'profile'),
      ('arm', 'release'),
      ('arm64', 'profile'),
      ('arm64', 'release'),
      ('x64', 'profile'),
      ('x64', 'release'),
    ];
    return [
      for (final (os, platformDir) in hosts)
        for (final (abi, mode) in targets)
          _art(
            'Android SDK',
            'android-$abi-$mode/$platformDir',
            'android-$abi-$mode/$platformDir.zip',
            'android',
            'gen_snapshot',
            hostOs: os,
            targetAbi: abi,
            buildMode: mode,
          ),
    ];
  }

  static List<UpstreamDownloadArtifact> _createDesktopSdkCatalog() {
    return [
      // 6. Windows SDK
      for (final arch in const ['x64', 'arm64'])
        for (final (name, mode) in [
          ('windows-$arch-debug/windows-$arch-flutter', 'debug'),
          ('windows-$arch/flutter-cpp-client-wrapper', 'any'),
          ('windows-$arch-profile/windows-$arch-flutter', 'profile'),
          ('windows-$arch-release/windows-$arch-flutter', 'release'),
        ])
          _art(
            'Windows SDK',
            name,
            '$name.zip',
            'windows',
            'desktop',
            hostOs: 'windows',
            hostArch: arch,
            buildMode: mode,
          ),

      // 7. MacOS SDK
      for (final (name, mode) in const [
        ('darwin-x64/framework', 'debug'),
        ('darwin-x64/gen_snapshot', 'debug'),
        ('darwin-x64-profile/framework', 'profile'),
        ('darwin-x64-profile/artifacts', 'profile'),
        ('darwin-x64-profile/gen_snapshot', 'profile'),
        ('darwin-x64-release/framework', 'release'),
        ('darwin-x64-release/artifacts', 'release'),
        ('darwin-x64-release/gen_snapshot', 'release'),
      ])
        _art(
          'MacOS SDK',
          name,
          '$name.zip',
          'macos',
          'desktop',
          hostOs: 'macos',
          buildMode: mode,
        ),

      // 8. Linux SDK
      for (final arch in const ['x64', 'arm64'])
        for (final mode in const ['debug', 'profile', 'release'])
          _art(
            'Linux SDK',
            'linux-$arch-$mode/linux-$arch-flutter-gtk',
            'linux-$arch-$mode/linux-$arch-flutter-gtk.zip',
            'linux',
            'desktop',
            hostOs: 'linux',
            hostArch: arch,
            buildMode: mode,
          ),
    ];
  }

  /// Performs an HTTP `HEAD` request for [url] and returns its `content-length`
  /// (or `x-goog-stored-content-length`), or `0` if unavailable.
  /// Retries once with a short backoff on transient network or 5xx/429 errors.
  static Future<int> fetchHeadContentLength(
    Uri url, {
    HttpClient? httpClient,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final client = httpClient ?? HttpClient();
    final shouldClose = httpClient == null;
    try {
      for (int attempt = 0; attempt < 2; attempt++) {
        final res = await _singleHeadAttempt(client, url, timeout);
        if (res.length > 0 || !res.retryable) {
          return res.length;
        }
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      return 0;
    } finally {
      if (shouldClose) {
        client.close(force: true);
      }
    }
  }

  static Future<({int length, bool retryable})> _singleHeadAttempt(
    HttpClient client,
    Uri url,
    Duration timeout,
  ) async {
    try {
      final req = await client.headUrl(url).timeout(timeout);
      final res = await req.close().timeout(timeout);
      await res.drain<void>().timeout(timeout);
      final code = res.statusCode;
      if (code != HttpStatus.ok && code != HttpStatus.partialContent) {
        final retryable = code >= 500 || code == HttpStatus.tooManyRequests;
        return (length: 0, retryable: retryable);
      }
      return (length: _extractResponseLength(res), retryable: false);
    } catch (_) {
      return (length: 0, retryable: true);
    }
  }

  static int _extractResponseLength(HttpClientResponse res) {
    if (res.contentLength > 0) {
      return res.contentLength;
    }
    final storedHeader = res.headers.value('x-goog-stored-content-length');
    if (storedHeader != null) {
      final parsed = int.tryParse(storedHeader.trim());
      if (parsed != null && parsed > 0) return parsed;
    }
    return 0;
  }

  static String _resolveStorageBaseUrl(String? storageBaseUrl) {
    var baseUrl =
        storageBaseUrl ??
        Platform.environment['FLUTTER_STORAGE_BASE_URL'] ??
        kDefaultStorageBaseUrl;
    while (baseUrl.endsWith('/')) {
      baseUrl = baseUrl.substring(0, baseUrl.length - 1);
    }
    return baseUrl;
  }

  /// Queries HTTP `HEAD` sizes for all upstream download artifacts for [engineRevision].
  /// Uses bounded concurrency and caches results in memory and optionally in `~/.flutter_cas/upstream_head_cache.json`.
  static Future<List<UpstreamDownloadArtifact>> probeEngineArtifacts({
    required String engineRevision,
    String? hostOs,
    String? hostArch,
    String? storageBaseUrl,
    HttpClient? httpClient,
    int maxConcurrency = 16,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final cleanSha = engineRevision.trim();
    if (!isValidEngineSha(cleanSha)) {
      return const [];
    }

    final baseUrl = _resolveStorageBaseUrl(storageBaseUrl);
    final cacheKey =
        '${baseUrl}_${cleanSha}_${hostOs ?? "all"}_${hostArch ?? "all"}';
    final allHostsKey = '${baseUrl}_${cleanSha}_all_all';
    final memCached = _memoryCache[cacheKey] ?? _memoryCache[allHostsKey];
    if (memCached != null && memCached.isNotEmpty) {
      return _filterCatalogByHost(
        memCached,
        hostOs: hostOs,
        hostArch: hostArch,
      );
    }

    final diskKey = baseUrl == kDefaultStorageBaseUrl
        ? cleanSha
        : '${baseUrl}_$cleanSha';
    final diskCached = await _loadFromDiskCache(diskKey);
    if (diskCached != null &&
        diskCached.isNotEmpty &&
        diskCached.every((a) => a.wireBytes > 0)) {
      _memoryCache[allHostsKey] = diskCached;
      return _filterCatalogByHost(
        diskCached,
        hostOs: hostOs,
        hostArch: hostArch,
      );
    }

    final catalog = buildArtifactCatalog(hostOs: hostOs, hostArch: hostArch);
    final results = await _probeCatalogWithWorkers(
      catalog,
      baseUrl: baseUrl,
      cleanSha: cleanSha,
      httpClient: httpClient,
      maxConcurrency: maxConcurrency,
      timeout: timeout,
    );

    if (results.isNotEmpty && results.every((r) => r.wireBytes > 0)) {
      _memoryCache[cacheKey] = results;
      if (hostOs == null && hostArch == null) {
        await _saveToDiskCache(diskKey, results);
      }
    }
    return results;
  }

  static Future<List<UpstreamDownloadArtifact>> _probeCatalogWithWorkers(
    List<UpstreamDownloadArtifact> catalog, {
    required String baseUrl,
    required String cleanSha,
    HttpClient? httpClient,
    required int maxConcurrency,
    required Duration timeout,
  }) async {
    if (catalog.isEmpty) return const [];
    final results = List<UpstreamDownloadArtifact>.filled(
      catalog.length,
      catalog.first,
    );
    final client =
        httpClient ?? (HttpClient()..maxConnectionsPerHost = maxConcurrency);
    final shouldClose = httpClient == null;

    try {
      int nextIndex = 0;
      Future<void> worker() async {
        while (true) {
          final idx = nextIndex++;
          if (idx >= catalog.length) break;
          final item = catalog[idx];
          final uri = Uri.parse(
            '$baseUrl/flutter_infra_release/flutter/$cleanSha/${item.urlPath}',
          );
          final length = await fetchHeadContentLength(
            uri,
            httpClient: client,
            timeout: timeout,
          );
          results[idx] = item.copyWith(wireBytes: length);
        }
      }

      final workerCount = catalog.length < maxConcurrency
          ? catalog.length
          : maxConcurrency;
      await Future.wait(List.generate(workerCount, (_) => worker()));
    } finally {
      if (shouldClose) {
        client.close(force: true);
      }
    }
    return results;
  }

  /// Computes a complete [UpstreamComparisonStats] from either pre-recorded
  /// `targetManifest.upstreamArtifacts`, `PackfileHeader.sourcePackages`, or live HTTP `HEAD` probing.
  static Future<UpstreamComparisonStats?> computeComparison({
    required ReleaseManifest targetManifest,
    String? sourceRelease,
    String? sourceEngineRevision,
    String? targetEngineRevision,
    Directory? targetDir,
    ComponentFilter? filter,
    List<ManifestArtifact>? updatedArtifacts,
    List<SourcePackageEntry>? packHeaderPackages,
    bool allowNetworkProbe = true,
    HttpClient? httpClient,
  }) async {
    final hostOs = (filter != null && filter.hostOs != 'any')
        ? filter.hostOs
        : UpstreamDownloadArtifact._detectHostOs();
    final hostArch = (filter != null && filter.hostArch != 'any')
        ? filter.hostArch
        : UpstreamDownloadArtifact._detectHostArch();

    final effectiveTargetSha = _resolveTargetEngineSha(
      targetEngineRevision,
      targetManifest,
      targetDir,
    );
    final allArtifacts = await _resolveComparisonArtifacts(
      targetManifest: targetManifest,
      packHeaderPackages: packHeaderPackages,
      allowNetworkProbe: allowNetworkProbe,
      effectiveTargetSha: effectiveTargetSha,
      hostOs: hostOs,
      hostArch: hostArch,
      httpClient: httpClient,
    );

    if (allArtifacts.isEmpty || allArtifacts.every((a) => a.wireBytes == 0)) {
      return null;
    }

    final hostArtifacts = allArtifacts
        .where((a) => a.matchesDefaultPrecacheForHost(hostOs, hostArch))
        .toList();
    final breakdown = _accumulateHostPrecacheBreakdown(hostArtifacts);
    final filteredUpstreamWireBytes = _sumFilteredUpstreamBytes(
      allArtifacts,
      filter,
      breakdown.precacheWireBytes + breakdown.dartSdkWireBytes,
    );
    final standardHostUncompressed = _computeStandardHostUncompressedBytes(
      targetManifest,
      hostOs,
      hostArch,
    );

    final (
      triggeredPackages,
      updatedPkgFilesCount,
    ) = (updatedArtifacts != null && updatedArtifacts.isNotEmpty)
        ? SourcePackageResolver.computeTriggeredPackages(
            updatedArtifacts: updatedArtifacts,
            upstreamArtifacts: allArtifacts,
            packHeaderPackages: packHeaderPackages,
            hostOs: hostOs,
            hostArch: hostArch,
          )
        : (const <TriggeredPackageDownload>[], 0);

    return UpstreamComparisonStats(
      sourceRelease: sourceRelease,
      sourceEngineRevision: sourceEngineRevision,
      targetEngineRevision: effectiveTargetSha,
      hostOs: hostOs,
      hostArch: hostArch,
      precacheWireBytes: breakdown.precacheWireBytes,
      dartSdkWireBytes: breakdown.dartSdkWireBytes,
      filteredUpstreamWireBytes: filteredUpstreamWireBytes,
      fullManifestUncompressedBytes: targetManifest.totalUncompressedSize,
      standardHostInstallUncompressedBytes: standardHostUncompressed,
      categoryBreakdown: breakdown.categoryBreakdown,
      hostArtifacts: hostArtifacts,
      triggeredPackages: triggeredPackages,
      updatedPackageFilesCount: updatedPkgFilesCount,
    );
  }

  static String? _resolveTargetEngineSha(
    String? targetEngineRevision,
    ReleaseManifest targetManifest,
    Directory? targetDir,
  ) {
    if (targetEngineRevision != null) return targetEngineRevision;
    if (targetManifest.engineRevision != null) {
      return targetManifest.engineRevision;
    }
    return targetDir != null
        ? FlutterPrecacher.readEngineRevision(targetDir)
        : null;
  }

  static Future<List<UpstreamDownloadArtifact>> _resolveComparisonArtifacts({
    required ReleaseManifest targetManifest,
    required List<SourcePackageEntry>? packHeaderPackages,
    required bool allowNetworkProbe,
    required String? effectiveTargetSha,
    required String hostOs,
    required String hostArch,
    required HttpClient? httpClient,
  }) async {
    final manifestArtifacts = targetManifest.upstreamArtifacts ?? const [];
    if (manifestArtifacts.isNotEmpty) {
      return manifestArtifacts;
    }
    if (packHeaderPackages != null && packHeaderPackages.isNotEmpty) {
      return SourcePackageResolver.fromSourcePackageEntries(packHeaderPackages);
    }
    if (allowNetworkProbe && isValidEngineSha(effectiveTargetSha)) {
      return probeEngineArtifacts(
        engineRevision: effectiveTargetSha!,
        hostOs: hostOs,
        hostArch: hostArch,
        httpClient: httpClient,
      );
    }
    return const [];
  }

  static ({
    int precacheWireBytes,
    int dartSdkWireBytes,
    Map<String, ({int wireBytes, int count})> categoryBreakdown,
  })
  _accumulateHostPrecacheBreakdown(
    List<UpstreamDownloadArtifact> hostArtifacts,
  ) {
    int precacheWireBytes = 0;
    int dartSdkWireBytes = 0;
    final categoryBreakdown = <String, ({int wireBytes, int count})>{};

    for (final art in hostArtifacts) {
      if (art.wireBytes <= 0) continue;
      if (art.isPrecacheArtifact) {
        precacheWireBytes += art.wireBytes;
        final prev =
            categoryBreakdown[art.category] ?? (wireBytes: 0, count: 0);
        categoryBreakdown[art.category] = (
          wireBytes: prev.wireBytes + art.wireBytes,
          count: prev.count + 1,
        );
      } else {
        dartSdkWireBytes += art.wireBytes;
      }
    }
    return (
      precacheWireBytes: precacheWireBytes,
      dartSdkWireBytes: dartSdkWireBytes,
      categoryBreakdown: categoryBreakdown,
    );
  }

  static int _sumFilteredUpstreamBytes(
    List<UpstreamDownloadArtifact> allArtifacts,
    ComponentFilter? filter,
    int defaultTotal,
  ) {
    if (filter == null) return defaultTotal;
    int total = 0;
    for (final art in allArtifacts) {
      if (art.matchesComponentFilter(filter)) {
        total += art.wireBytes;
      }
    }
    return total;
  }

  static int _computeStandardHostUncompressedBytes(
    ReleaseManifest targetManifest,
    String hostOs,
    String hostArch,
  ) {
    final standardHostFilter = ComponentFilter(
      components: {
        'universal',
        'android',
        'web',
        hostOs,
        if (hostOs == 'macos') 'ios',
      },
      targetAbis: const {'arm64', 'arm', 'x64', 'x86', 'any'},
      hostOs: hostOs,
      hostArch: hostArch,
    );
    int standardHostUncompressed = 0;
    for (final a in targetManifest.artifacts) {
      if (isArchivePath(a.path)) continue;
      if (standardHostFilter.matches(a)) {
        standardHostUncompressed += a.finalSize;
      }
    }
    return standardHostUncompressed;
  }

  /// Formats bytes in Base-10 MB (matching `flutter precache`'s `getSizeAsPlatformMB`)
  /// e.g. `115.1MB`.
  static String formatDecimalMB(int bytes) {
    return '${(bytes / (1000 * 1000)).toStringAsFixed(1)}MB';
  }

  /// Formats bytes in Base-2 MiB/GiB (matching `du -hs` output) e.g. `866.8 MiB`.
  static String formatBinarySize(
    int bytes, {
    List<String> suffixes = const ['B', 'KiB', 'MiB', 'GiB', 'TiB'],
  }) {
    if (bytes <= 0) return '0 B';
    int i = 0;
    double d = bytes.toDouble();
    while (d >= 1024 && i < suffixes.length - 1) {
      d /= 1024;
      i++;
    }
    return i == 0 ? '$bytes B' : '${d.toStringAsFixed(2)} ${suffixes[i]}';
  }

  /// Formats a detailed tree matching `./bin/flutter precache` output from HTTP `HEAD` results.
  static String formatPrecacheTree({
    required String engineRevision,
    required String hostOs,
    required String hostArch,
    required List<UpstreamDownloadArtifact> artifacts,
  }) {
    final sb = StringBuffer();
    final hostItems = artifacts
        .where(
          (a) =>
              a.matchesDefaultPrecacheForHost(hostOs, hostArch) &&
              a.wireBytes > 0,
        )
        .toList();

    final precacheItems = hostItems.where((a) => a.isPrecacheArtifact).toList();
    final dartSdkItems = hostItems.where((a) => !a.isPrecacheArtifact).toList();

    final grouped = <String, List<UpstreamDownloadArtifact>>{};
    for (final item in precacheItems) {
      grouped.putIfAbsent(item.category, () => []).add(item);
    }

    sb.writeln(
      'Upstream HTTP HEAD Download Breakdown (Engine: $engineRevision, Host: $hostOs-$hostArch):',
    );

    int groupIdx = 1;
    final totalGroups = grouped.length;
    int totalPrecacheBytes = 0;

    for (final entry in grouped.entries) {
      final list = entry.value;
      final groupSum = list.fold<int>(0, (s, i) => s + i.wireBytes);
      totalPrecacheBytes += groupSum;
      _formatPrecacheCategoryGroup(
        sb,
        groupIdx++,
        totalGroups,
        entry.key,
        list,
        groupSum,
      );
    }

    _formatPrecacheTreeFooter(sb, dartSdkItems, totalPrecacheBytes);
    return sb.toString();
  }

  static void _formatPrecacheCategoryGroup(
    StringBuffer sb,
    int groupIdx,
    int totalGroups,
    String category,
    List<UpstreamDownloadArtifact> list,
    int groupSum,
  ) {
    if (list.length == 1) {
      final single = list.first;
      final itemTitle = category == 'Font Subsets' ? single.name : category;
      final label = '[$groupIdx/$totalGroups] $itemTitle';
      sb.writeln(
        '${label.padRight(64)} (${formatDecimalMB(single.wireBytes)} / ${formatBinarySize(single.wireBytes)})',
      );
      return;
    }

    sb.writeln(
      '[$groupIdx/$totalGroups] ${category.padRight(58)} (${formatDecimalMB(groupSum)} / ${formatBinarySize(groupSum)})',
    );
    for (int i = 0; i < list.length; i++) {
      final item = list[i];
      final prefix = (i == list.length - 1) ? '└─' : '├─';
      final subLabel = '  $prefix [${i + 1}/${list.length}] ${item.name}';
      sb.writeln(
        '${subLabel.padRight(64)} (${formatDecimalMB(item.wireBytes)})',
      );
    }
  }

  static void _formatPrecacheTreeFooter(
    StringBuffer sb,
    List<UpstreamDownloadArtifact> dartSdkItems,
    int totalPrecacheBytes,
  ) {
    sb.writeln(
      '--------------------------------------------------------------------------------',
    );
    sb.writeln(
      'flutter precache Total (bin/cache/downloads):   '
      '${formatBinarySize(totalPrecacheBytes)} (${formatDecimalMB(totalPrecacheBytes)})',
    );

    int totalDartSdkBytes = 0;
    for (final d in dartSdkItems) {
      totalDartSdkBytes += d.wireBytes;
      sb.writeln(
        '${'update_dart_sdk (${d.name}.zip):'.padRight(48)}${formatBinarySize(d.wireBytes)} (${formatDecimalMB(d.wireBytes)})',
      );
    }
    if (totalDartSdkBytes > 0) {
      final grandTotal = totalPrecacheBytes + totalDartSdkBytes;
      sb.writeln(
        'Total Standard Upgrade Download (Precache+Dart): '
        '${formatBinarySize(grandTotal)} (${formatDecimalMB(grandTotal)})',
      );
    }
  }

  static Future<File?> _diskCacheFile() async {
    try {
      final home =
          Platform.environment['HOME'] ??
          Platform.environment['USERPROFILE'] ??
          Directory.systemTemp.path;
      final dir = Directory(p.join(home, '.flutter_cas'));
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return File(p.join(dir.path, 'upstream_head_cache.json'));
    } catch (_) {
      return null;
    }
  }

  static Future<List<UpstreamDownloadArtifact>?> _loadFromDiskCache(
    String cacheKey,
  ) async {
    try {
      final file = await _diskCacheFile();
      if (file == null || !await file.exists()) return null;
      final map =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>?;
      if (map == null) return null;
      final entry = map[cacheKey] as List<dynamic>?;
      if (entry == null) return null;
      final parsed = entry
          .map(
            (e) => UpstreamDownloadArtifact.fromJson(e as Map<String, dynamic>),
          )
          .toList();
      if (parsed.isEmpty || parsed.any((a) => a.wireBytes <= 0)) {
        return null;
      }
      return parsed;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _saveToDiskCache(
    String cacheKey,
    List<UpstreamDownloadArtifact> artifacts,
  ) async {
    if (artifacts.isEmpty || artifacts.any((a) => a.wireBytes <= 0)) return;
    try {
      final file = await _diskCacheFile();
      if (file == null) return;
      Map<String, dynamic> map = {};
      if (await file.exists()) {
        try {
          map = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        } catch (_) {}
      }
      map[cacheKey] = artifacts.map((a) => a.toJson()).toList();
      await file.writeAsString(jsonEncode(map));
    } catch (_) {}
  }
}

/// Maps extracted files under `bin/cache/**` to the exact upstream archive (`urlPath`)
/// and `SourcePackageEntry` index (`0..M-1`) that `flutter precache` / `update_dart_sdk` downloaded.
class SourcePackageResolver {
  static const String kIngestionMetadataFilename = '.source_packages.json';

  /// Converts a list of [UpstreamDownloadArtifact] into a compact [SourcePackageEntry] list
  /// for the Packfile (`FPAC` `PKGT`) header.
  static List<SourcePackageEntry> toSourcePackageEntries(
    List<UpstreamDownloadArtifact> upstreamArtifacts,
  ) {
    return upstreamArtifacts
        .map((a) => SourcePackageEntry(name: a.urlPath, wireBytes: a.wireBytes))
        .toList();
  }

  /// Hydrates a full [UpstreamDownloadArtifact] list from a Packfile Header's [SourcePackageEntry] table.
  static List<UpstreamDownloadArtifact> fromSourcePackageEntries(
    List<SourcePackageEntry> entries,
  ) {
    final catalogByUrl = UpstreamArtifactSizer.kCatalogByUrlPath;
    return [
      for (final e in entries)
        if (catalogByUrl[e.name] case final match?)
          match.copyWith(wireBytes: e.wireBytes)
        else
          UpstreamDownloadArtifact(
            category: 'Engine / SDK Archive',
            name: e.name.replaceAll('.zip', '').replaceAll('/artifacts', ''),
            urlPath: e.name,
            component: 'universal',
            subComponent: 'core',
            wireBytes: e.wireBytes,
          ),
    ];
  }

  /// Saves downloaded archive byte sizes (`urlPath -> wireBytes`) to `<sdkDir>/bin/cache/.source_packages.json`
  /// during `FlutterPrecacher` ingestion.
  static void saveIngestionSourcePackages(
    Directory sdkDir,
    Map<String, int> packageSizes,
  ) {
    if (packageSizes.isEmpty) return;
    try {
      final cacheDir = Directory(p.join(sdkDir.path, 'bin', 'cache'));
      if (!cacheDir.existsSync()) {
        cacheDir.createSync(recursive: true);
      }
      final file = File(p.join(cacheDir.path, kIngestionMetadataFilename));
      final merged = <String, int>{};
      _loadRecordedSizesFile(file, merged, allowZero: true);
      merged.addAll(packageSizes);
      file.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(merged),
      );
    } catch (_) {}
  }

  /// Loads recorded archive byte sizes (`urlPath -> wireBytes`) from `<sdkDir>/bin/cache/.source_packages.json`
  /// and/or scans `<sdkDir>/bin/cache/downloads/` if present.
  static Map<String, int> loadIngestionSourcePackages(Directory sdkDir) {
    final result = <String, int>{};
    try {
      final file = File(
        p.join(sdkDir.path, 'bin', 'cache', kIngestionMetadataFilename),
      );
      _loadRecordedSizesFile(file, result, allowZero: false);
      final downloadsDir = Directory(
        p.join(sdkDir.path, 'bin', 'cache', 'downloads'),
      );
      if (downloadsDir.existsSync()) {
        _scanDownloadsDirForPackageSizes(downloadsDir, result);
      }
    } catch (_) {}
    return result;
  }

  static void _loadRecordedSizesFile(
    File file,
    Map<String, int> target, {
    required bool allowZero,
  }) {
    if (!file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, dynamic>) return;
      for (final e in decoded.entries) {
        final sz = (e.value as num).toInt();
        if (allowZero || sz > 0) {
          target[e.key] = sz;
        }
      }
    } catch (_) {}
  }

  static void _scanDownloadsDirForPackageSizes(
    Directory downloadsDir,
    Map<String, int> result,
  ) {
    final catalogByUrl = UpstreamArtifactSizer.kCatalogByUrlPath;
    for (final entity in downloadsDir.listSync(recursive: true)) {
      if (entity is! File) continue;
      final len = entity.lengthSync();
      if (len <= 0) continue;
      final relPath = p
          .relative(entity.path, from: downloadsDir.path)
          .replaceAll('\\', '/')
          .replaceAll('@s@', '/');
      final base = p.basename(entity.path).replaceAll('@s@', '/');
      final matchedUrl = _matchDownloadCatalogUrl(relPath, base, catalogByUrl);
      if (matchedUrl != null) {
        result[matchedUrl] = len;
      }
    }
  }

  static String? _matchDownloadCatalogUrl(
    String relPath,
    String base,
    Map<String, UpstreamDownloadArtifact> catalogByUrl,
  ) {
    if (catalogByUrl.containsKey(relPath)) return relPath;
    if (catalogByUrl.containsKey(base)) return base;
    for (final urlPath in catalogByUrl.keys) {
      if (relPath.endsWith('/$urlPath') || base.endsWith(urlPath)) {
        return urlPath;
      }
    }
    return null;
  }

  /// Deterministically resolves the canonical upstream archive `urlPath` (e.g.
  /// `'android-arm64/artifacts.zip'`, `'dart-sdk-linux-x64.zip'`, `'linux-x64/artifacts.zip'`)
  /// that a given SDK file [artifactPath] originated from, or returns `null` if it is a
  /// git-tracked framework source file outside `bin/cache/`.
  static String? resolveSourcePackageUrlPath(
    String artifactPath, {
    String? hostOs,
    String? hostArch,
  }) {
    final topPath = isArchivePath(artifactPath)
        ? decodeArchivePath(artifactPath).archivePath
        : artifactPath;
    final clean = topPath.replaceAll('\\', '/');
    if (!clean.startsWith('bin/cache/')) {
      return null;
    }

    final sub = clean.substring('bin/cache/'.length);
    final dartPlatform = _resolveDartPlatform(hostOs, hostArch);

    if (sub.startsWith('artifacts/dart-sdk/')) {
      final rest = sub.substring('artifacts/dart-sdk/'.length);
      final slash = rest.indexOf('/');
      final plat = slash > 0 ? rest.substring(0, slash) : dartPlatform;
      return 'dart-sdk-$plat.zip';
    }
    if (sub == 'dart-sdk' || sub.startsWith('dart-sdk/')) {
      return 'dart-sdk-$dartPlatform.zip';
    }
    if (sub == 'flutter_web_sdk' || sub.startsWith('flutter_web_sdk/')) {
      return 'flutter-web-sdk.zip';
    }
    if (sub.startsWith('pkg/sky_engine')) return 'sky_engine.zip';
    if (sub.startsWith('pkg/flutter_gpu')) return 'flutter_gpu.zip';
    if (sub.startsWith('artifacts/engine/')) {
      return _resolveEngineSubPath(sub.substring('artifacts/engine/'.length));
    }
    return null;
  }

  static String _resolveDartPlatform(String? hostOs, String? hostArch) {
    final effOs = (hostOs != null && hostOs != 'any')
        ? (hostOs == 'darwin' ? 'macos' : hostOs)
        : UpstreamDownloadArtifact._detectHostOs();
    final effArch = (hostArch != null && hostArch != 'any')
        ? hostArch
        : UpstreamDownloadArtifact._detectHostArch();
    return effOs == 'macos' ? 'darwin-$effArch' : '$effOs-$effArch';
  }

  static String? _resolveEngineSubPath(String engineRest) {
    final parts = engineRest.split('/');
    if (parts.isEmpty || parts.first.isEmpty) return null;
    final dir0 = parts.first;

    if (dir0 == 'common') {
      return (parts.length > 1 && parts[1] == 'flutter_patched_sdk_product')
          ? 'flutter_patched_sdk_product.zip'
          : 'flutter_patched_sdk.zip';
    }
    if (dir0.startsWith('android-')) {
      return _resolveAndroidEnginePackage(dir0, parts);
    }
    if (dir0 == 'ios' || dir0 == 'ios-profile' || dir0 == 'ios-release') {
      return '$dir0/artifacts.zip';
    }
    if (dir0.startsWith('linux-')) {
      return _resolveLinuxEnginePackage(dir0, parts);
    }
    if (dir0.startsWith('windows-')) {
      return _resolveWindowsEngineDir(dir0, parts);
    }
    if (dir0.startsWith('darwin-')) {
      return _resolveDarwinEngineDir(dir0, parts, engineRest);
    }
    return null;
  }

  static String _resolveAndroidEnginePackage(String dir0, List<String> parts) {
    if (parts.length >= 2) {
      final hostDir = parts[1];
      if (hostDir == 'linux-x64' ||
          hostDir == 'darwin-x64' ||
          hostDir == 'windows-x64') {
        return '$dir0/$hostDir.zip';
      }
    }
    return '$dir0/artifacts.zip';
  }

  static String? _resolveLinuxEnginePackage(String dir0, List<String> parts) {
    if (dir0 == 'linux-x64' || dir0 == 'linux-arm64') {
      final fileName = parts.last;
      if (fileName == 'font-subset' ||
          fileName == 'const_finder.dart.snapshot') {
        return '$dir0/font-subset.zip';
      }
      if (fileName == 'libflutter_linux_gtk.so' ||
          parts.contains('flutter_linux')) {
        return '$dir0-debug/$dir0-flutter-gtk.zip';
      }
      return '$dir0/artifacts.zip';
    }
    if (dir0.startsWith('linux-x64-') || dir0.startsWith('linux-arm64-')) {
      final arch = dir0.startsWith('linux-arm64') ? 'arm64' : 'x64';
      return '$dir0/linux-$arch-flutter-gtk.zip';
    }
    return null;
  }

  static String? _resolveWindowsEngineDir(String dir0, List<String> parts) {
    if (dir0 == 'windows-x64' || dir0 == 'windows-arm64') {
      return _resolveWindowsEnginePackage(dir0, parts);
    }
    if (dir0.startsWith('windows-x64-') || dir0.startsWith('windows-arm64-')) {
      final arch = dir0.startsWith('windows-arm64') ? 'arm64' : 'x64';
      return '$dir0/windows-$arch-flutter.zip';
    }
    return null;
  }

  static String _resolveWindowsEnginePackage(String dir0, List<String> parts) {
    final fileName = parts.last.toLowerCase();
    if (fileName == 'font-subset.exe' ||
        fileName == 'const_finder.dart.snapshot') {
      return '$dir0/font-subset.zip';
    }
    if (parts.contains('cpp_client_wrapper')) {
      return '$dir0/flutter-cpp-client-wrapper.zip';
    }
    if (fileName.startsWith('flutter_windows.dll') ||
        (fileName.startsWith('flutter_') && fileName.endsWith('.h'))) {
      return '$dir0-debug/$dir0-flutter.zip';
    }
    return '$dir0/artifacts.zip';
  }

  static String? _resolveDarwinEngineDir(
    String dir0,
    List<String> parts,
    String engineRest,
  ) {
    if (dir0 == 'darwin-x64' || dir0 == 'darwin-arm64') {
      return _resolveDarwinEnginePackage(
        dir0,
        parts,
        engineRest,
        frameworkDir: 'darwin-x64',
      );
    }
    if (dir0 == 'darwin-x64-profile' || dir0 == 'darwin-x64-release') {
      return _resolveDarwinEnginePackage(
        dir0,
        parts,
        engineRest,
        frameworkDir: dir0,
      );
    }
    return null;
  }

  static String _resolveDarwinEnginePackage(
    String dir0,
    List<String> parts,
    String engineRest, {
    required String frameworkDir,
  }) {
    final fileName = parts.last;
    if (fileName == 'font-subset' || fileName == 'const_finder.dart.snapshot') {
      return '$dir0/font-subset.zip';
    }
    if (engineRest.contains('FlutterMacOS.framework') ||
        engineRest.contains('FlutterMacOS.dSYM')) {
      return '$frameworkDir/framework.zip';
    }
    if (fileName.startsWith('gen_snapshot')) {
      return '$frameworkDir/gen_snapshot.zip';
    }
    return '$dir0/artifacts.zip';
  }

  static Map<String, int> _buildUrlToIndexMap(
    List<UpstreamDownloadArtifact> upstreamArtifacts, [
    List<SourcePackageEntry>? packHeaderPackages,
  ]) {
    final urlToIndex = <String, int>{
      for (int i = 0; i < upstreamArtifacts.length; i++)
        upstreamArtifacts[i].urlPath: i,
    };
    if (packHeaderPackages != null) {
      for (int i = 0; i < packHeaderPackages.length; i++) {
        urlToIndex.putIfAbsent(packHeaderPackages[i].name, () => i);
      }
    }
    return urlToIndex;
  }

  /// Tags every [ManifestArtifact] in [artifacts] with its corresponding `sourcePackageIndex` (`0..M-1`)
  /// into [upstreamArtifacts].
  static List<ManifestArtifact> assignSourcePackageIndices(
    List<ManifestArtifact> artifacts,
    List<UpstreamDownloadArtifact> upstreamArtifacts,
  ) {
    if (upstreamArtifacts.isEmpty) return artifacts;
    final urlToIndex = _buildUrlToIndexMap(upstreamArtifacts);

    return artifacts.map((a) {
      final urlPath = resolveSourcePackageUrlPath(
        a.path,
        hostOs: a.hostOs,
        hostArch: a.hostArch,
      );
      final idx = urlPath != null ? urlToIndex[urlPath] : null;
      if (idx != null && idx != a.sourcePackageIndex) {
        return a.copyWith(sourcePackageIndex: idx);
      }
      return a;
    }).toList();
  }

  /// Computes the deduplicated list of upstream packages (`List<TriggeredPackageDownload>`)
  /// and count of updated binary files for a set of [updatedArtifacts].
  static (List<TriggeredPackageDownload>, int) computeTriggeredPackages({
    required List<ManifestArtifact> updatedArtifacts,
    required List<UpstreamDownloadArtifact> upstreamArtifacts,
    List<SourcePackageEntry>? packHeaderPackages,
    required String hostOs,
    required String hostArch,
  }) {
    if (updatedArtifacts.isEmpty) {
      return (const <TriggeredPackageDownload>[], 0);
    }

    final urlToIndex = _buildUrlToIndexMap(
      upstreamArtifacts,
      packHeaderPackages,
    );
    final countsByPkgIdx = <int, int>{};
    int updatedBinaryFiles = 0;

    for (final art in updatedArtifacts) {
      if (isArchivePath(art.path) || art.routingType == 'dir') continue;
      final pkgIdx = _resolveArtifactPackageIndex(
        art,
        urlToIndex,
        upstreamArtifacts,
        hostOs,
        hostArch,
      );
      if (pkgIdx != null) {
        countsByPkgIdx[pkgIdx] = (countsByPkgIdx[pkgIdx] ?? 0) + 1;
        updatedBinaryFiles++;
      }
    }

    final sortedIndices = countsByPkgIdx.keys.toList()..sort();
    final triggered = <TriggeredPackageDownload>[
      for (final idx in sortedIndices)
        if (_buildTriggeredPackageEntry(
              idx,
              countsByPkgIdx[idx]!,
              upstreamArtifacts,
              packHeaderPackages,
            )
            case final entry?)
          entry,
    ]..sort((a, b) => b.wireBytes.compareTo(a.wireBytes));

    return (triggered, updatedBinaryFiles);
  }

  static int? _resolveArtifactPackageIndex(
    ManifestArtifact art,
    Map<String, int> urlToIndex,
    List<UpstreamDownloadArtifact> upstreamArtifacts,
    String hostOs,
    String hostArch,
  ) {
    final pkgIdx = art.sourcePackageIndex;
    if (pkgIdx == null || pkgIdx < 0 || pkgIdx >= 0xFFFF) {
      final effOs = art.hostOs != 'any' ? art.hostOs : hostOs;
      final effArch = art.hostArch != 'any' ? art.hostArch : hostArch;
      final urlPath = resolveSourcePackageUrlPath(
        art.path,
        hostOs: effOs,
        hostArch: effArch,
      );
      return urlToIndex[urlPath];
    }
    return _remapMismatchedHostPackageIndex(
      pkgIdx,
      art.path,
      urlToIndex,
      upstreamArtifacts,
      hostOs,
      hostArch,
    );
  }

  static int _remapMismatchedHostPackageIndex(
    int pkgIdx,
    String artPath,
    Map<String, int> urlToIndex,
    List<UpstreamDownloadArtifact> upstreamArtifacts,
    String hostOs,
    String hostArch,
  ) {
    if (pkgIdx >= upstreamArtifacts.length) return pkgIdx;
    final cand = upstreamArtifacts[pkgIdx];
    if (cand.hostOs == 'any' || cand.hostOs == hostOs) return pkgIdx;
    final remappedUrl = resolveSourcePackageUrlPath(
      artPath,
      hostOs: hostOs,
      hostArch: hostArch,
    );
    return urlToIndex[remappedUrl] ?? pkgIdx;
  }

  static TriggeredPackageDownload? _buildTriggeredPackageEntry(
    int idx,
    int fileCount,
    List<UpstreamDownloadArtifact> upstreamArtifacts,
    List<SourcePackageEntry>? packHeaderPackages,
  ) {
    String pkgName = 'archive_$idx.zip';
    String category = 'Engine / SDK Archive';
    int wireBytes = 0;

    if (packHeaderPackages != null && idx < packHeaderPackages.length) {
      pkgName = packHeaderPackages[idx].name;
      wireBytes = packHeaderPackages[idx].wireBytes;
    }
    if (idx < upstreamArtifacts.length) {
      final u = upstreamArtifacts[idx];
      pkgName = u.urlPath;
      category = u.category;
      if (wireBytes <= 0) {
        wireBytes = u.wireBytes;
      }
    }
    if (wireBytes <= 0) return null;
    return TriggeredPackageDownload(
      packageIndex: idx,
      packageName: pkgName,
      category: category,
      wireBytes: wireBytes,
      updatedFilesCount: fileCount,
    );
  }
}
