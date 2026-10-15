import 'dart:io';

import 'package:test/test.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/component_filter.dart';

String cleanHash(String h) =>
    h.replaceFirst(RegExp(r'^(xxh128|xxh3|sha256):'), '');

void main() {
  test('generate heatmap', () {
    final m7File = File(
      '/tmp/flutter_releases/served_releases/manifests/manifest_3.44.7.db',
    );
    final m9File = File(
      '/tmp/flutter_releases/served_releases/manifests/manifest_3.44.9.db',
    );
    if (!m7File.existsSync() || !m9File.existsSync()) {
      print(
        'Manifests not found in /tmp/flutter_releases/served_releases/manifests/',
      );
      return;
    }

    final m7 = ManifestConverter.load(m7File.path);
    final m9 = ManifestConverter.load(m9File.path);

    // 1. All chunks in 3.44.7 full release
    final allChunks7 = <String, int>{};
    for (final art in m7.artifacts) {
      if (art.chunks != null) {
        for (final c in art.chunks!) {
          allChunks7[cleanHash(c.hash)] = c.size;
        }
      }
    }

    // 2. Chunks in 3.44.7 when installed with --android-arm64 --web
    final filterArm64Web = ComponentFilter(
      components: {'universal', 'android', 'web'},
      targetAbis: {'arm64', 'any'},
      hostOs: 'linux',
      hostArch: 'x64',
    );

    final arm64WebChunks7 = <String, int>{};
    for (final art in m7.artifacts.where(filterArm64Web.matches)) {
      if (art.chunks != null) {
        for (final c in art.chunks!) {
          arm64WebChunks7[cleanHash(c.hash)] = c.size;
        }
      }
    }

    // 3. Chunks in 3.44.7 when installed with --android --web (all 4 ABIs)
    final filterAllAndroidWeb = ComponentFilter(
      components: {'universal', 'android', 'web'},
      targetAbis: {'arm64', 'arm', 'x64', 'x86', 'any'},
      hostOs: 'linux',
      hostArch: 'x64',
    );
    final allAndroidWebChunks7 = <String, int>{};
    for (final art in m7.artifacts.where(filterAllAndroidWeb.matches)) {
      if (art.chunks != null) {
        for (final c in art.chunks!) {
          allAndroidWebChunks7[cleanHash(c.hash)] = c.size;
        }
      }
    }

    print(
      '======================================================================',
    );
    print('CHUNKS AVAILABLE IN LOCAL POOL (3.44.7):');
    print('  --android-arm64 --web: ${arm64WebChunks7.length} unique chunks');
    print(
      '  --android --web (all ABIs): ${allAndroidWebChunks7.length} unique chunks',
    );
    print('  Full SDK: ${allChunks7.length} unique chunks');
    print(
      '======================================================================\n',
    );

    // Now let's analyze Target 3.44.9 for --android-arm64 --web vs --android --web
    void analyzeTarget(
      String title,
      ComponentFilter filter,
      Map<String, int> localChunks,
    ) {
      print(
        '======================================================================',
      );
      print('TARGET 3.44.9 ANALYSIS: $title');
      print(
        '======================================================================',
      );

      final targetArtifacts = m9.artifacts.where(filter.matches).toList();
      int totalTargetBytes = 0;
      int totalHitBytes = 0;
      int totalMissBytes = 0;
      int totalChunks = 0;
      int hitChunks = 0;
      int missChunks = 0;

      final fileBreakdown = <Map<String, dynamic>>[];

      for (final art in targetArtifacts) {
        totalTargetBytes += art.finalSize;
        if (art.chunks != null && art.chunks!.isNotEmpty) {
          int fHitBytes = 0;
          int fMissBytes = 0;
          int fHits = 0;
          int fMisses = 0;
          for (final c in art.chunks!) {
            totalChunks++;
            final h = cleanHash(c.hash);
            if (localChunks.containsKey(h)) {
              totalHitBytes += c.size;
              hitChunks++;
              fHitBytes += c.size;
              fHits++;
            } else {
              totalMissBytes += c.size;
              missChunks++;
              fMissBytes += c.size;
              fMisses++;
            }
          }
          if (fMissBytes > 0) {
            fileBreakdown.add({
              'path': art.path,
              'component': art.component,
              'subComponent': art.subComponent,
              'missBytes': fMissBytes,
              'hitBytes': fHitBytes,
              'totalBytes': fHitBytes + fMissBytes,
              'missCount': fMisses,
              'hitCount': fHits,
            });
          }
        }
      }

      fileBreakdown.sort(
        (a, b) => (b['missBytes'] as int).compareTo(a['missBytes'] as int),
      );

      print(
        'Target Artifacts: ${targetArtifacts.length} files (${(totalTargetBytes / (1024 * 1024)).toStringAsFixed(2)} MB)',
      );
      print(
        'Chunks: $totalChunks total | $hitChunks hits (${(totalHitBytes / (1024 * 1024)).toStringAsFixed(2)} MB) | $missChunks misses (${(totalMissBytes / (1024 * 1024)).toStringAsFixed(2)} MB)',
      );
      print(
        'Local Reuse Ratio: ${(totalHitBytes / (totalHitBytes + totalMissBytes) * 100).toStringAsFixed(1)}%\n',
      );

      print('HEATMAP OF DOWNLOADED MISS BYTES (Top Misses):');
      for (final f in fileBreakdown.take(20)) {
        final mMb = ((f['missBytes'] as int) / (1024 * 1024))
            .toStringAsFixed(2)
            .padLeft(6);
        final tMb = ((f['totalBytes'] as int) / (1024 * 1024))
            .toStringAsFixed(2)
            .padLeft(6);
        final pct = ((f['hitBytes'] as int) / (f['totalBytes'] as int) * 100)
            .toStringAsFixed(1)
            .padLeft(5);
        print(
          '  $mMb MB miss ($pct% hit / $tMb MB) | [${f['component']}/${f['subComponent']}] ${f['path']}',
        );
      }
      print('\n');
    }

    analyzeTarget(
      'Client has --android-arm64 --web, Upgrades to --android-arm64 --web',
      filterArm64Web,
      arm64WebChunks7,
    );
    analyzeTarget(
      'Client has --android --web (All ABIs), Upgrades to --android --web',
      filterAllAndroidWeb,
      allAndroidWebChunks7,
    );
  });
}
