import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;

import '../common/archive_util.dart';
import '../common/component_filter.dart';
import '../common/schema.dart';
import '../manifest_model.dart';

/// Represents the persisted state of installed components in a Flutter SDK root directory.
/// Conforms to `docs/component_aware_delivery_design.md` Section 7.1.
class ComponentState {
  final String manifestVersion;
  final String installedVersion;
  final Set<String> installedComponents;
  final Set<String> targetAbis;
  final bool includeWindowsPdbs;
  final bool includeMacosDsym;
  final bool includeIosDsym;
  final bool cacheOnly;
  final String hostOs;
  final String hostArch;
  final String installedAt;

  const ComponentState({
    this.manifestVersion = '3.0',
    required this.installedVersion,
    required this.installedComponents,
    this.targetAbis = const {'arm64', 'arm', 'x64', 'x86', 'any'},
    this.includeWindowsPdbs = false,
    this.includeMacosDsym = false,
    this.includeIosDsym = true,
    this.cacheOnly = false,
    this.hostOs = 'any',
    this.hostArch = 'any',
    this.installedAt = '',
  });

  bool get includeDebugSymbols =>
      includeWindowsPdbs && includeMacosDsym && includeIosDsym;

  factory ComponentState.fromJson(Map<String, dynamic> json) {
    // 1. Version
    final sdkVersion = switch (json['sdk_version'] ??
        json['installed_version']) {
      String s => s,
      _ => '',
    };

    // 2. Components
    final components =
        (json['installed_components'] as List?)
            ?.map((e) => e.toString())
            .toSet() ??
        {'universal'};

    // 3. ABIs
    final abis =
        (json['android_abis'] as List?)?.map((e) => e.toString()).toSet() ??
        (json['target_abis'] as List?)?.map((e) => e.toString()).toSet() ??
        {'arm64', 'arm', 'x64', 'x86', 'any'};

    // 4. Host OS and Arch
    final (hostOs, hostArch) = switch (json['host_platform']) {
      String hp when hp.isNotEmpty => switch (hp.split('-')) {
        [final os, final arch, ...] => (os, arch),
        [final os] => (os, json['host_arch'] as String? ?? 'any'),
        _ => (
          json['host_os'] as String? ?? 'any',
          json['host_arch'] as String? ?? 'any',
        ),
      },
      _ => (
        json['host_os'] as String? ?? 'any',
        json['host_arch'] as String? ?? 'any',
      ),
    };

    // 5. Options
    final (winPdbs, macDsym, iosDsym, cacheOnlyOpt) = switch (json['options']) {
      Map<String, dynamic> opts => (
        opts['include_windows_pdbs'] as bool? ?? false,
        opts['include_macos_dsym'] as bool? ?? false,
        opts['include_ios_dsym'] as bool? ?? true,
        opts['cache_only'] as bool? ?? false,
      ),
      _ => switch (json['include_debug_symbols']) {
        true || 1 => (true, true, true, false),
        _ => (false, false, true, false),
      },
    };

    final installedAt = json['installed_at'] as String? ?? '';

    return ComponentState(
      manifestVersion: json['manifest_version'] as String? ?? '3.0',
      installedVersion: sdkVersion,
      installedComponents: components,
      targetAbis: abis,
      includeWindowsPdbs: winPdbs,
      includeMacosDsym: macDsym,
      includeIosDsym: iosDsym,
      cacheOnly: cacheOnlyOpt,
      hostOs: hostOs,
      hostArch: hostArch,
      installedAt: installedAt,
    );
  }

  Map<String, dynamic> toJson() {
    final hostPlatformStr = (hostOs != 'any' && hostArch != 'any')
        ? '$hostOs-$hostArch'
        : (hostOs != 'any' ? hostOs : 'any');

    return {
      'manifest_version': manifestVersion,
      'sdk_version': installedVersion,
      'host_platform': hostPlatformStr,
      'installed_components': installedComponents.toList()..sort(),
      'android_abis': targetAbis.where((a) => a != 'any').toList()..sort(),
      'options': {
        'include_windows_pdbs': includeWindowsPdbs,
        'include_macos_dsym': includeMacosDsym,
        'include_ios_dsym': includeIosDsym,
        'cache_only': cacheOnly,
      },
      'installed_at': installedAt.isNotEmpty
          ? installedAt
          : clock.now().toUtc().toIso8601String(),
    };
  }

  ComponentFilter toFilter() {
    return ComponentFilter(
      components: installedComponents,
      targetAbis: targetAbis.contains('any')
          ? targetAbis
          : {...targetAbis, 'any'},
      hostOs: hostOs,
      hostArch: hostArch,
      includeDebugSymbols:
          includeWindowsPdbs && includeMacosDsym && includeIosDsym,
      includeWindowsPdbs: includeWindowsPdbs,
      includeMacosDsym: includeMacosDsym,
      includeIosDsym: includeIosDsym,
      cacheOnly: cacheOnly,
    );
  }

  static ComponentState fromFilter({
    required String version,
    required ComponentFilter filter,
    String? installedAt,
  }) {
    return ComponentState(
      manifestVersion: '3.0',
      installedVersion: version,
      installedComponents: filter.components,
      targetAbis: filter.targetAbis,
      hostOs: filter.hostOs,
      hostArch: filter.hostArch,
      includeWindowsPdbs: filter.includeWindowsPdbs,
      includeMacosDsym: filter.includeMacosDsym,
      includeIosDsym: filter.includeIosDsym,
      cacheOnly: filter.cacheOnly,
      installedAt: installedAt ?? clock.now().toUtc().toIso8601String(),
    );
  }
}

/// Helper managing the read/write lifecycle of `.flutter_components.json` and selective uninstallation.
class ComponentStateManager {
  static const String kStateFileName = '.flutter_components.json';

  static File getStateFile(Directory sdkDir) {
    return File(p.join(sdkDir.path, kStateFileName));
  }

  static ComponentState? load(Directory sdkDir) {
    final file = getStateFile(sdkDir);
    if (!file.existsSync()) return null;
    try {
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      return ComponentState.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  static void save(Directory sdkDir, ComponentState state) {
    if (!sdkDir.existsSync()) {
      sdkDir.createSync(recursive: true);
    }
    final file = getStateFile(sdkDir);
    final tmpFile = File(
      '${file.path}.tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}',
    );
    tmpFile.writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(state.toJson()),
    );
    ArchiveUtil.atomicRenameWithTombstone(tmpFile, file);
  }

  /// Selectively uninstalls [component] from [sdkDir], deleting its unique files and updating state.
  static int uninstallComponent({
    required Directory sdkDir,
    required String component,
    required ReleaseManifest manifest,
  }) {
    if (component == 'universal') {
      throw ArgumentError('Cannot uninstall universal core component');
    }

    final currentState =
        load(sdkDir) ??
        ComponentState(
          installedVersion: manifest.releaseId,
          installedComponents: {'universal', component},
        );

    final remainingComponents = Set<String>.from(
      currentState.installedComponents,
    )..remove(component);
    // Ensure universal is never removed
    remainingComponents.add('universal');

    final remainingFilter = currentState.toFilter().copyWith(
      components: remainingComponents,
    );

    int deletedCount = _deleteComponentArtifacts(
      sdkDir: sdkDir,
      component: component,
      manifest: manifest,
      remainingFilter: remainingFilter,
    );
    deletedCount += _deleteComponentStamps(sdkDir, component);

    final preservedDirs = _collectPreservedDirs(
      sdkDir,
      manifest,
      remainingFilter,
    );
    _cleanEmptyDirectories(sdkDir, preservedDirs: preservedDirs);

    final updatedState = ComponentState(
      manifestVersion: '3.0',
      installedVersion: currentState.installedVersion,
      installedComponents: remainingComponents,
      targetAbis: currentState.targetAbis,
      hostOs: currentState.hostOs,
      hostArch: currentState.hostArch,
      includeWindowsPdbs: currentState.includeWindowsPdbs,
      includeMacosDsym: currentState.includeMacosDsym,
      includeIosDsym: currentState.includeIosDsym,
      cacheOnly: currentState.cacheOnly,
      installedAt: clock.now().toUtc().toIso8601String(),
    );
    save(sdkDir, updatedState);

    return deletedCount;
  }

  static int _deleteComponentArtifacts({
    required Directory sdkDir,
    required String component,
    required ReleaseManifest manifest,
    required ComponentFilter remainingFilter,
  }) {
    int deletedCount = 0;
    for (final artifact in manifest.artifacts) {
      if (!_shouldDeleteArtifact(artifact, component, remainingFilter)) {
        continue;
      }
      final safePath = _resolveSafeArtifactPath(sdkDir.path, artifact.path);
      if (safePath != null && _tryDeleteEntity(safePath)) {
        deletedCount++;
      }
    }
    return deletedCount;
  }

  static bool _shouldDeleteArtifact(
    ManifestArtifact artifact,
    String component,
    ComponentFilter remainingFilter,
  ) {
    if (isArchivePath(artifact.path)) return false;
    if (artifact.routingType == RoutingType.dir.value) return false;
    if (artifact.component != component || artifact.isRequired) return false;
    return !remainingFilter.matches(artifact);
  }

  static String? _resolveSafeArtifactPath(String rootPath, String relPath) {
    try {
      return sanitizeRelativePath(rootPath, relPath);
    } catch (_) {
      return null;
    }
  }

  static bool _tryDeleteEntity(String targetPath) {
    try {
      if (FileSystemEntity.isLinkSync(targetPath)) {
        Link(targetPath).deleteSync();
        return true;
      }
      final targetFile = File(targetPath);
      if (targetFile.existsSync()) {
        targetFile.deleteSync();
        return true;
      }
    } catch (_) {}
    return false;
  }

  static int _deleteComponentStamps(Directory sdkDir, String component) {
    int deletedCount = 0;
    final stampNames = _componentStamps[component] ?? const <String>[];
    for (final stamp in stampNames) {
      final stampPath = p.join(sdkDir.path, 'bin/cache', stamp);
      if (_tryDeleteEntity(stampPath)) {
        deletedCount++;
      }
    }
    return deletedCount;
  }

  static Set<String> _collectPreservedDirs(
    Directory sdkDir,
    ReleaseManifest manifest,
    ComponentFilter remainingFilter,
  ) {
    final preserved = <String>{};
    for (final artifact in manifest.artifacts) {
      if (artifact.routingType != RoutingType.dir.value) continue;
      if (!artifact.isRequired && !remainingFilter.matches(artifact)) continue;
      final safePath = _resolveSafeArtifactPath(sdkDir.path, artifact.path);
      if (safePath != null) {
        final rel = p
            .relative(safePath, from: sdkDir.path)
            .replaceAll('\\', '/');
        preserved.add(rel);
      }
    }
    return preserved;
  }

  static const Map<String, List<String>> _componentStamps = {
    'ios': [
      'ios-sdk.stamp',
      'ios-deploy.stamp',
      'libimobiledevice.stamp',
      'iproxy.stamp',
    ],
    'web': ['flutter_web_sdk.stamp', 'web-sdk.stamp'],
    'android': ['android-sdk.stamp', 'android-internal-build.stamp'],
    'windows': ['windows-sdk.stamp', 'windows-desktop.stamp'],
    'linux': ['linux-sdk.stamp', 'linux-desktop.stamp'],
    'macos': ['mac-sdk.stamp', 'macos-sdk.stamp', 'macos-desktop.stamp'],
  };

  static void _cleanEmptyDirectories(
    Directory dir, {
    Set<String> preservedDirs = const {},
  }) {
    if (!dir.existsSync()) return;
    final allDirs =
        dir
            .listSync(recursive: true, followLinks: false)
            .whereType<Directory>()
            .toList()
          ..sort((a, b) => b.path.length.compareTo(a.path.length));

    for (final d in allDirs) {
      final rel = p.relative(d.path, from: dir.path).replaceAll('\\', '/');
      if (preservedDirs.contains(rel)) continue;
      _tryDeleteEmptyDir(d);
    }
  }

  static void _tryDeleteEmptyDir(Directory d) {
    try {
      if (d.existsSync() && d.listSync(followLinks: false).isEmpty) {
        d.deleteSync();
      }
    } catch (_) {}
  }
}
