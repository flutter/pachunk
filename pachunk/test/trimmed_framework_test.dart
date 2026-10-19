import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/src/cli/pack_cli_runner.dart';
import 'package:pachunk/src/ffi/native_library_loader.dart'
    show parseRunfilesManifestEntry;

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/manifest_converter.dart';
import 'package:pachunk/common/yaml_profile.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/profiles/flutter/flutter_profile.dart';

void main() {
  group('Trimmed Framework Ingestion (--trim / --strip-cache)', () {
    late Directory tempDir;
    late Directory sourceSdkDir;
    late Directory casDir;
    late CasPool casPool;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('trimmed_sdk_test_');
      sourceSdkDir = Directory(p.join(tempDir.path, 'flutter_sdk'))
        ..createSync(recursive: true);
      casDir = Directory(p.join(tempDir.path, 'cas_pool'))
        ..createSync(recursive: true);
      casPool = CasPool(casDir);

      // Create a representative full Flutter SDK checkout on disk
      // 1. Root files
      File(p.join(sourceSdkDir.path, 'LICENSE'))
          .writeAsStringSync('Flutter SDK BSD-style license content');
      File(p.join(sourceSdkDir.path, 'pubspec.yaml'))
          .writeAsStringSync('name: flutter_sdk\nversion: 3.44.8\n');
      File(p.join(sourceSdkDir.path, 'pubspec.lock'))
          .writeAsStringSync('packages:\n  meta:\n    version: "1.12.0"\n');
      File(p.join(sourceSdkDir.path, 'version')).writeAsStringSync('3.44.8\n');
      File(p.join(sourceSdkDir.path, 'README.md'))
          .writeAsStringSync('# Flutter SDK Readme\n');
      File(p.join(sourceSdkDir.path, '.gitignore'))
          .writeAsStringSync('/bin/cache\n.dart_tool\n');

      // 2. Excluded root directories (.git, .github, .pub-preload-cache, engine, docs)
      File(p.join(sourceSdkDir.path, '.git', 'HEAD'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('ref: refs/heads/master\n');
      File(p.join(sourceSdkDir.path, '.git', 'config'))
          .writeAsStringSync('[core]\n\trepositoryformatversion = 0\n');
      File(p.join(sourceSdkDir.path, '.github', 'workflows', 'ci.yaml'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('name: CI\n');
      File(p.join(sourceSdkDir.path, '.pub-preload-cache', 'hosted', 'pkg.tar'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('cached pkg binary');
      File(p.join(sourceSdkDir.path, 'engine', 'src', 'flutter', 'shell.cc'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() {}');
      File(p.join(sourceSdkDir.path, 'docs', 'README.md'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('Docs markdown');

      // 3. Non-essential dev/ and examples/ directories
      File(p.join(sourceSdkDir.path, 'dev', 'bots', 'bot.dart'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() { print("bot"); }');
      File(p.join(sourceSdkDir.path, 'dev', 'benchmarks', 'bench.dart'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() { print("bench"); }');
      File(
          p.join(
            sourceSdkDir.path,
            'examples',
            'hello_world',
            'lib',
            'main.dart',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() { print("hello world"); }');

      // 4. bin/ scripts & bin/internal
      File(p.join(sourceSdkDir.path, 'bin', 'flutter'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          '#!/usr/bin/env bash\nexec dart flutter_tools.snapshot "\$@"\n',
        );
      const winEntrypointBat =
          '@ECHO off\r\n'
          'FOR %%i IN ("%~dp0..") DO SET FLUTTER_ROOT=%%~fi\r\n'
          'IF NOT EXIST "%flutter_root%\\.git" (\r\n'
          '  ECHO Error: The Flutter directory is not a clone of the GitHub project.\r\n'
          '  ECHO        The flutter tool requires Git in order to operate properly;\r\n'
          '  ECHO        to set up Flutter, run the following command:\r\n'
          '  ECHO        git clone -b stable https://github.com/flutter/flutter.git\r\n'
          '  EXIT 1\r\n'
          ')\r\n'
          'CALL "%FLUTTER_ROOT%\\bin\\internal\\shared.bat"\r\n';
      File(p.join(sourceSdkDir.path, 'bin', 'flutter.bat'))
        ..writeAsStringSync(winEntrypointBat);
      File(p.join(sourceSdkDir.path, 'bin', 'flutter-dev.bat'))
        ..writeAsStringSync(winEntrypointBat);
      File(p.join(sourceSdkDir.path, 'bin', 'dart'))
        ..writeAsStringSync('#!/usr/bin/env bash\n');
      File(p.join(sourceSdkDir.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('abcdef0123456789abcdef0123456789abcdef01\n');
      File(p.join(sourceSdkDir.path, 'bin', 'internal', 'shared.sh'))
        ..writeAsStringSync(
          '#!/usr/bin/env bash\nif [[ ! -e "\$FLUTTER_ROOT/.git" ]]; then\n  exit 1\nfi\n',
        );
      File(p.join(sourceSdkDir.path, 'bin', 'internal', 'shared.bat'))
        ..writeAsStringSync(
          '@ECHO off\n'
          ':subroutine\n'
          '  IF NOT EXIST "%FLUTTER_ROOT%\\.git" (\n'
          '    ECHO Error: not a git repository.\n'
          '    EXIT /B 1\n'
          '  )\n'
          '  CALL :do_ensure_engine_version\n',
        );
      File(
        p.join(
          sourceSdkDir.path,
          'bin',
          'internal',
          'update_engine_version.sh',
        ),
      )..writeAsStringSync(
        '#!/usr/bin/env bash\nif [[ "\$1" == "--indexing" ]]; then\n  exit 0\nfi\n',
      );

      // 5. bin/cache artifacts
      File(p.join(sourceSdkDir.path, 'bin', 'cache', 'flutter_tools.snapshot'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(
          Uint8List.fromList(List.generate(2048, (i) => (i * 7) & 0xFF)),
        );
      File(p.join(sourceSdkDir.path, 'bin', 'cache', 'dart-sdk', 'version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('3.6.0\n');
      File(
          p.join(
            sourceSdkDir.path,
            'bin',
            'cache',
            'pkg',
            'sky_engine',
            'lib',
            'ui.dart',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('library dart.ui;\n');
      File(
          p.join(
            sourceSdkDir.path,
            'bin',
            'cache',
            'artifacts',
            'material_fonts',
            'Roboto.ttf',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(Uint8List.fromList([0x00, 0x01, 0x00, 0x00]));

      // 6. packages/ - Essential vs Non-essential packages, and tests
      // Essential: packages/flutter
      File(p.join(sourceSdkDir.path, 'packages', 'flutter', 'pubspec.yaml'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('name: flutter\nversion: 0.0.0\n');
      File(
        p.join(
          sourceSdkDir.path,
          'packages',
          'flutter',
          'analysis_options.yaml',
        ),
      )..writeAsStringSync('include: ../analysis_options.yaml\n');
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter',
            'lib',
            'src',
            'widgets',
            'framework.dart',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          'abstract class Widget {}\nabstract class StatelessWidget extends Widget {}\n',
        );
      // Test directory under packages/flutter (must be stripped)
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter',
            'test',
            'widgets',
            'framework_test.dart',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() { test("dummy", () {}); }\n');

      // Essential: packages/flutter_tools (with templates, gradle, ide_templates, schema)
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            'pubspec.yaml',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('name: flutter_tools\n');
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            'bin',
            'flutter_tools.dart',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            '.dart_tool',
            'package_config.json',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{"configVersion": 2, "packages": []}\n');
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            'lib',
            'runner.dart',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void runFlutter() {}\n');
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            'templates',
            'app',
            'main.dart.tmpl',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() => runApp(const MyApp());\n');
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            'templates',
            'app',
            'test',
            'widget_test.dart.tmpl',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          'void main() => testWidgets("my test", (tester) async {});\n',
        );
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            'gradle',
            'flutter.groovy',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('class FlutterPlugin {}\n');
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            'ide_templates',
            'android',
            'android.iml',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('<module/>\n');
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            'schema',
            'app.json',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{"title": "Schema"}\n');
      File(
          p.join(
            sourceSdkDir.path,
            'bin',
            'internal',
            'update_engine_version.ps1',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          'if (![string]::IsNullOrEmpty(\$env:FLUTTER_PREBUILT_ENGINE_VERSION)) {\r\n'
          '  \$engineVersion = \$env:FLUTTER_PREBUILT_ENGINE_VERSION\r\n'
          '} elseif (git -C "\$flutterRoot" ls-files bin/internal/engine.version) {\r\n'
          '  \$engineVersion = Get-Content -Path "\$flutterRoot/bin/internal/engine.version"\r\n'
          '}\r\n'
          'if (\$args[0] -eq "--indexing") {\r\n  exit 0\r\n}\r\n',
        );
      // Test directory under packages/flutter_tools (must be stripped)
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_tools',
            'test',
            'general.shard',
            'runner_test.dart',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');

      // Essential other packages
      for (final pkg in [
        'flutter_localizations',
        'flutter_test',
        'flutter_driver',
        'integration_test',
        'flutter_web_plugins',
      ]) {
        File(p.join(sourceSdkDir.path, 'packages', pkg, 'pubspec.yaml'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('name: $pkg\n');
        File(p.join(sourceSdkDir.path, 'packages', pkg, 'lib', '$pkg.dart'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('library $pkg;\n');
        File(
            p.join(
              sourceSdkDir.path,
              'packages',
              pkg,
              'test',
              '${pkg}_test.dart',
            ),
          )
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('void main() {}\n');
      }

      // Non-essential package (must be stripped entirely)
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'fuchsia_remote_debug_protocol',
            'lib',
            'fuchsia.dart',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('library fuchsia;\n');
      File(
          p.join(
            sourceSdkDir.path,
            'packages',
            'flutter_goldens',
            'lib',
            'goldens.dart',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('library goldens;\n');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('1. scanEntities filtering with trim: true and stripCache: false', () {
      final builder = CiManifestBuilder(casPool: casPool);
      final entities = builder.scanEntities(
        sourceSdkDir,
        trim: true,
        stripCache: false,
      );
      final paths = entities
          .map(
            (e) => p
                .relative(e.path, from: sourceSdkDir.path)
                .replaceAll('\\', '/'),
          )
          .toSet();

      // Root files
      expect(paths.contains('LICENSE'), isTrue);
      expect(paths.contains('pubspec.yaml'), isTrue);
      expect(paths.contains('pubspec.lock'), isTrue);
      expect(paths.contains('version'), isTrue);
      expect(paths.contains('README.md'), isFalse);
      expect(paths.contains('.gitignore'), isFalse);

      // Excluded root dirs
      expect(paths.any((p) => p.startsWith('.git')), isFalse);
      expect(paths.any((p) => p.startsWith('.github')), isFalse);
      expect(paths.any((p) => p.startsWith('.pub-preload-cache')), isFalse);
      expect(paths.any((p) => p.startsWith('engine')), isFalse);
      expect(paths.any((p) => p.startsWith('docs')), isFalse);

      // Non-essential dev/ and examples/ stripped
      expect(paths.any((p) => p.startsWith('dev/bots')), isFalse);
      expect(paths.any((p) => p.startsWith('dev/benchmarks')), isFalse);
      expect(paths.any((p) => p.startsWith('examples/hello_world')), isFalse);

      // bin/ preserved
      expect(paths.contains('bin/flutter'), isTrue);
      expect(paths.contains('bin/flutter.bat'), isTrue);
      expect(paths.contains('bin/dart'), isTrue);
      expect(paths.contains('bin/internal/engine.version'), isTrue);
      expect(paths.contains('bin/internal/shared.sh'), isTrue);

      // bin/cache preserved when stripCache is false; snapshot converted to dill
      expect(
        paths.contains('bin/cache/flutter_tools.dill'),
        isFalse,
      ); // synthesized during buildManifest if not scanned
      expect(paths.contains('bin/cache/flutter_tools.snapshot'), isFalse);
      expect(paths.contains('bin/cache/dart-sdk/version'), isTrue);
      expect(paths.contains('bin/cache/pkg/sky_engine/lib/ui.dart'), isTrue);
      expect(
        paths.contains('bin/cache/artifacts/material_fonts/Roboto.ttf'),
        isTrue,
      );

      // Essential packages preserved, tests stripped
      expect(paths.contains('packages/flutter/pubspec.yaml'), isTrue);
      expect(paths.contains('packages/flutter/analysis_options.yaml'), isTrue);
      expect(
        paths.contains('packages/flutter/lib/src/widgets/framework.dart'),
        isTrue,
      );
      expect(paths.any((p) => p.startsWith('packages/flutter/test')), isFalse);

      // flutter_tools tools dirs preserved, including template tests; package unit tests stripped
      expect(
        paths.contains('packages/flutter_tools/templates/app/main.dart.tmpl'),
        isTrue,
      );
      expect(
        paths.contains(
          'packages/flutter_tools/templates/app/test/widget_test.dart.tmpl',
        ),
        isTrue,
      );
      expect(
        paths.contains('packages/flutter_tools/gradle/flutter.groovy'),
        isTrue,
      );
      expect(
        paths.contains(
          'packages/flutter_tools/ide_templates/android/android.iml',
        ),
        isTrue,
      );
      expect(paths.contains('packages/flutter_tools/schema/app.json'), isTrue);
      expect(
        paths.any((p) => p.startsWith('packages/flutter_tools/test')),
        isFalse,
      );

      // Other essential packages preserved
      expect(
        paths.contains(
          'packages/flutter_localizations/lib/flutter_localizations.dart',
        ),
        isTrue,
      );
      expect(
        paths.contains('packages/flutter_test/lib/flutter_test.dart'),
        isTrue,
      );
      expect(
        paths.contains('packages/flutter_driver/lib/flutter_driver.dart'),
        isTrue,
      );
      expect(
        paths.contains('packages/integration_test/lib/integration_test.dart'),
        isTrue,
      );
      expect(
        paths.contains(
          'packages/flutter_web_plugins/lib/flutter_web_plugins.dart',
        ),
        isTrue,
      );

      // Non-essential packages stripped
      expect(
        paths.any(
          (p) => p.startsWith('packages/fuchsia_remote_debug_protocol'),
        ),
        isFalse,
      );
      expect(
        paths.any((p) => p.startsWith('packages/flutter_goldens')),
        isFalse,
      );
    });

    test('2. buildManifest with trim: true synthesizes stubs, version JSON, and taxonomy tags', () async {
      final dbPath = p.join(tempDir.path, 'manifest_3.44.8.db');
      final packPath = p.join(tempDir.path, '3.44.8.pack');
      final builder = CiManifestBuilder(
        casPool: casPool,
        trim: true,
        stripCache: false,
      );

      final result = await builder.buildManifest(
        sourceDir: sourceSdkDir,
        version: '3.44.8',
        outputDbPath: dbPath,
        outputPackPath: packPath,
      );

      expect(File(dbPath).existsSync(), isTrue);
      expect(File(packPath).existsSync(), isTrue);
      expect(result.totalFiles, greaterThan(15));

      final manifest = ManifestConverter.load(dbPath);
      final pathMap = {
        for (final art in manifest.artifacts)
          art.path: {
            'component': art.component,
            'sub_component': art.subComponent,
            'is_required': art.isRequired ? 1 : 0,
            'final_size': art.finalSize,
            'routing_type': art.routingType,
          },
      };

      // Stubs dev/.dartignore & examples/.dartignore synthesized with size 0
      expect(pathMap.containsKey('dev/.dartignore'), isTrue);
      expect(pathMap['dev/.dartignore']!['final_size'], equals(0));
      expect(pathMap['dev/.dartignore']!['component'], equals('universal'));
      expect(pathMap['dev/.dartignore']!['sub_component'], equals('stub'));
      expect(pathMap['dev/.dartignore']!['is_required'], equals(1));

      expect(pathMap.containsKey('examples/.dartignore'), isTrue);
      expect(pathMap['examples/.dartignore']!['final_size'], equals(0));
      expect(
        pathMap['examples/.dartignore']!['component'],
        equals('universal'),
      );
      expect(pathMap['examples/.dartignore']!['sub_component'], equals('stub'));
      expect(pathMap['examples/.dartignore']!['is_required'], equals(1));

      // Synthesized bin/cache/flutter.version.json
      expect(pathMap.containsKey('bin/cache/flutter.version.json'), isTrue);
      expect(
        pathMap['bin/cache/flutter.version.json']!['component'],
        equals('universal'),
      );
      expect(
        pathMap['bin/cache/flutter.version.json']!['sub_component'],
        equals('version'),
      );
      expect(
        pathMap['bin/cache/flutter.version.json']!['is_required'],
        equals(1),
      );

      // Check framework files taxonomy
      expect(
        pathMap.containsKey('packages/flutter/lib/src/widgets/framework.dart'),
        isTrue,
      );
      expect(
        pathMap['packages/flutter/lib/src/widgets/framework.dart']!['component'],
        equals('universal'),
      );
      expect(
        pathMap['packages/flutter/lib/src/widgets/framework.dart']!['sub_component'],
        equals('framework'),
      );
      expect(
        pathMap['packages/flutter/lib/src/widgets/framework.dart']!['is_required'],
        equals(1),
      );

      // Check core wrappers & root files taxonomy
      expect(pathMap.containsKey('LICENSE'), isTrue);
      expect(pathMap['LICENSE']!['component'], equals('universal'));
      expect(pathMap['LICENSE']!['is_required'], equals(1));

      expect(pathMap.containsKey('bin/flutter'), isTrue);
      expect(pathMap['bin/flutter']!['component'], equals('universal'));
      expect(pathMap['bin/flutter']!['is_required'], equals(1));

      expect(pathMap.containsKey('bin/internal/shared.sh'), isTrue);
      expect(
        pathMap['bin/internal/shared.sh']!['component'],
        equals('universal'),
      );
      expect(pathMap['bin/internal/shared.sh']!['is_required'], equals(1));

      // Verify excluded items are not in DB
      expect(pathMap.containsKey('README.md'), isFalse);
      expect(pathMap.containsKey('.gitignore'), isFalse);
      expect(pathMap.keys.any((k) => k.startsWith('.git/')), isFalse);
      expect(pathMap.keys.any((k) => k.startsWith('.github/')), isFalse);
      expect(pathMap.keys.any((k) => k.startsWith('docs/')), isFalse);
      expect(pathMap.keys.any((k) => k.startsWith('engine/')), isFalse);
      expect(
        pathMap.keys.any(
          (k) =>
              k.startsWith('packages/flutter/test/') ||
              k.startsWith('packages/flutter_tools/test/'),
        ),
        isFalse,
      );
      expect(
        pathMap.containsKey(
          'packages/flutter_tools/templates/app/test/widget_test.dart.tmpl',
        ),
        isTrue,
      );
      expect(
        pathMap.keys.any(
          (k) => k.startsWith('packages/fuchsia_remote_debug_protocol'),
        ),
        isFalse,
      );
    });

    test('3. buildManifest with trim: true and stripCache: true omits cache artifacts', () async {
      final dbPath = p.join(tempDir.path, 'manifest_strip_cache.db');
      final packPath = p.join(tempDir.path, 'strip_cache.pack');
      final builder = CiManifestBuilder(
        casPool: casPool,
        trim: true,
        stripCache: true,
      );

      await builder.buildManifest(
        sourceDir: sourceSdkDir,
        version: '3.44.8',
        outputDbPath: dbPath,
        outputPackPath: packPath,
      );

      final manifest = ManifestConverter.load(dbPath);
      final paths = manifest.artifacts.map((a) => a.path).toSet();

      // Version json is still synthesized and preserved under bin/cache
      expect(paths.contains('bin/cache/flutter.version.json'), isTrue);

      // Other bin/cache artifacts are stripped
      expect(paths.contains('bin/cache/flutter_tools.snapshot'), isFalse);
      expect(paths.contains('bin/cache/dart-sdk/version'), isFalse);
      expect(paths.contains('bin/cache/pkg/sky_engine/lib/ui.dart'), isFalse);
      expect(
        paths.contains('bin/cache/artifacts/material_fonts/Roboto.ttf'),
        isFalse,
      );

      // Essential framework packages and launchers remain
      expect(paths.contains('bin/flutter'), isTrue);
      expect(
        paths.contains('packages/flutter/lib/src/widgets/framework.dart'),
        isTrue,
      );
      expect(paths.contains('dev/.dartignore'), isTrue);
      expect(paths.contains('examples/.dartignore'), isTrue);
    });

    test(
      '4. Byte-exact reconstruction of trimmed SDK via ZeroCasEngine',
      () async {
        final dbPath = p.join(tempDir.path, 'manifest_recon.db');
        final packPath = p.join(tempDir.path, 'recon.pack');
        final builder = CiManifestBuilder(
          casPool: casPool,
          trim: true,
          stripCache: false,
        );

        await builder.buildManifest(
          sourceDir: sourceSdkDir,
          version: '3.44.8',
          outputDbPath: dbPath,
          outputPackPath: packPath,
        );

        // Reconstruct into a fresh destination directory
        final targetSdkDir = Directory(
          p.join(tempDir.path, 'reconstructed_sdk'),
        )..createSync(recursive: true);
        final targetManifest = ManifestConverter.load(dbPath);
        final engine = ZeroCasEngine();

        final upgradeResult = await engine.upgrade(
          targetDir: targetSdkDir,
          targetManifest: targetManifest,
          localPackFile: File(packPath),
        );
        expect(upgradeResult.isSuccess, isTrue);

        // Verify reconstructed files on disk
        // 1. dev/.dartignore and examples/.dartignore exist and have size 0
        final devIgnore = File(p.join(targetSdkDir.path, 'dev', '.dartignore'));
        final exIgnore = File(
          p.join(targetSdkDir.path, 'examples', '.dartignore'),
        );
        expect(devIgnore.existsSync(), isTrue);
        expect(devIgnore.lengthSync(), equals(0));
        expect(exIgnore.existsSync(), isTrue);
        expect(exIgnore.lengthSync(), equals(0));

        // 2. bin/cache/flutter.version.json exists and is valid JSON
        final verJson = File(
          p.join(targetSdkDir.path, 'bin', 'cache', 'flutter.version.json'),
        );
        expect(verJson.existsSync(), isTrue);
        final decodedJson =
            jsonDecode(verJson.readAsStringSync()) as Map<String, dynamic>;
        expect(decodedJson['frameworkVersion'], equals('3.44.8'));
        expect(decodedJson['channel'], isNotNull);

        // 3. Essential framework code matches exact bytes
        final widgetDart = File(
          p.join(
            targetSdkDir.path,
            'packages',
            'flutter',
            'lib',
            'src',
            'widgets',
            'framework.dart',
          ),
        );
        expect(widgetDart.existsSync(), isTrue);
        expect(
          widgetDart.readAsStringSync(),
          contains('abstract class StatelessWidget extends Widget'),
        );

        // 4. Flutter tools template files match
        final templateFile = File(
          p.join(
            targetSdkDir.path,
            'packages',
            'flutter_tools',
            'templates',
            'app',
            'main.dart.tmpl',
          ),
        );
        expect(templateFile.existsSync(), isTrue);
        expect(
          templateFile.readAsStringSync(),
          contains('runApp(const MyApp())'),
        );

        // 5. flutter_tools.dill is reconstructed and flutter_tools.snapshot is stripped from manifest
        final dillFile = File(
          p.join(targetSdkDir.path, 'bin', 'cache', 'flutter_tools.dill'),
        );
        expect(dillFile.existsSync(), isTrue);
        expect(dillFile.lengthSync(), greaterThan(0));
        expect(
          targetManifest.artifacts.any(
            (a) => a.path == 'bin/cache/flutter_tools.snapshot',
          ),
          isFalse,
        );
        expect(
          targetManifest.artifacts.any(
            (a) => a.path == 'bin/cache/flutter_tools.dill',
          ),
          isTrue,
        );

        // 6. Excluded files are NOT present on disk
        expect(
          File(p.join(targetSdkDir.path, 'README.md')).existsSync(),
          isFalse,
        );
        expect(
          File(p.join(targetSdkDir.path, '.gitignore')).existsSync(),
          isFalse,
        );
        expect(
          Directory(p.join(targetSdkDir.path, '.git')).existsSync(),
          isFalse,
        );
        expect(
          Directory(p.join(targetSdkDir.path, 'engine')).existsSync(),
          isFalse,
        );
        expect(
          File(
            p.join(
              targetSdkDir.path,
              'packages',
              'flutter',
              'test',
              'widgets',
              'framework_test.dart',
            ),
          ).existsSync(),
          isFalse,
        );
        expect(
          Directory(
            p.join(
              targetSdkDir.path,
              'packages',
              'fuchsia_remote_debug_protocol',
            ),
          ).existsSync(),
          isFalse,
        );
      },
    );

    test(
      '5. CLI BuildCommand & InjectCommand with --trim and --strip-cache flags',
      () async {
        final runner =
            CommandRunner<void>('flutter_patch', 'Flutter binary patcher')
              ..addCommand(BuildCommand())
              ..addCommand(InjectCommand());

        final cliDbPath = p.join(tempDir.path, 'cli_manifest.db');
        final cliPackPath = p.join(tempDir.path, 'cli_manifest.pack');

        // Run BuildCommand (ingest) with --trim
        await runner.run([
          'ingest',
          sourceSdkDir.path,
          '-v',
          '3.44.8',
          '--trim',
          '-o',
          cliDbPath,
          '-p',
          cliPackPath,
        ]);

        expect(File(cliDbPath).existsSync(), isTrue);
        expect(File(cliPackPath).existsSync(), isTrue);

        final cliManifest = ManifestConverter.load(cliDbPath);
        final frameworkCount = cliManifest.artifacts
            .where(
              (a) =>
                  a.component == 'universal' && a.subComponent == 'framework',
            )
            .length;
        expect(frameworkCount, greaterThan(0));

        // Run InjectCommand with --trim and --strip-cache
        final servedDir = p.join(tempDir.path, 'served_releases');
        await runner.run([
          'inject',
          '3.44.8',
          sourceSdkDir.path,
          '--trim',
          '--strip-cache',
          '--dir',
          servedDir,
        ]);

        final injectedManifest = File(
          p.join(servedDir, 'manifests', 'manifest_3.44.8.fb.zst'),
        );
        final injectedPack = File(p.join(servedDir, 'packs', '3.44.8.pack'));
        expect(injectedManifest.existsSync(), isTrue);
        expect(injectedPack.existsSync(), isTrue);

        final injM = ManifestConverter.load(injectedManifest.path);
        final snapCount = injM.artifacts
            .where((a) => a.path.contains('flutter_tools.snapshot'))
            .length;
        expect(snapCount, equals(0)); // Stripped by --strip-cache
        final verJsonCount = injM.artifacts
            .where((a) => a.path == 'bin/cache/flutter.version.json')
            .length;
        expect(verJsonCount, equals(1));
      },
    );

    test('6. Wrapper scripts (sh and ps1) are patched with truncated bypass checks during trimmed build', () async {
      final dbPath = p.join(tempDir.path, 'manifest_wrappers.db');
      final packPath = p.join(tempDir.path, 'wrappers.pack');
      final builder = CiManifestBuilder(casPool: casPool, trim: true);

      await builder.buildManifest(
        sourceDir: sourceSdkDir,
        version: '3.44.8',
        outputDbPath: dbPath,
        outputPackPath: packPath,
      );

      final targetSdkDir = Directory(p.join(tempDir.path, 'recon_wrappers'))
        ..createSync(recursive: true);
      final targetManifest = ManifestConverter.load(dbPath);
      final engine = ZeroCasEngine();

      final result = await engine.upgrade(
        targetDir: targetSdkDir,
        targetManifest: targetManifest,
        localPackFile: File(packPath),
      );
      expect(result.isSuccess, isTrue);

      final reconShared = File(
        p.join(targetSdkDir.path, 'bin', 'internal', 'shared.sh'),
      );
      expect(reconShared.existsSync(), isTrue);
      expect(
        reconShared.readAsStringSync(),
        contains('# TRUNCATED_GIT_BYPASS'),
      );

      final reconUpdate = File(
        p.join(
          targetSdkDir.path,
          'bin',
          'internal',
          'update_engine_version.sh',
        ),
      );
      expect(reconUpdate.existsSync(), isTrue);
      expect(
        reconUpdate.readAsStringSync(),
        contains('# TRUNCATED_FALLBACK_CHECK'),
      );

      for (final batRel in ['flutter.bat', 'flutter-dev.bat']) {
        final reconBat = File(p.join(targetSdkDir.path, 'bin', batRel));
        expect(reconBat.existsSync(), isTrue);
        final batContent = reconBat.readAsStringSync();
        expect(batContent, contains('REM TRUNCATED_GIT_BYPASS\r\n'));
        expect(batContent, isNot(matches(r'(?<!\r)\n')));
        expect(
          batContent,
          contains(
            r'IF NOT EXIST "%FLUTTER_ROOT%\.git" IF NOT EXIST "%FLUTTER_ROOT%\bin\cache\flutter.version.json" (',
          ),
        );
      }

      final reconUpdatePs1 = File(
        p.join(
          targetSdkDir.path,
          'bin',
          'internal',
          'update_engine_version.ps1',
        ),
      );
      expect(reconUpdatePs1.existsSync(), isTrue);
      final updatePs1Text = reconUpdatePs1.readAsStringSync();
      expect(updatePs1Text, contains('# TRUNCATED_FALLBACK_CHECK\r\n'));
      expect(updatePs1Text, isNot(matches(r'(?<!\r)\n')));
      expect(
        updatePs1Text,
        contains(
          r'} elseif (Test-Path "$flutterRoot\bin\internal\engine.version") {',
        ),
      );

      final reconSharedBat = File(
        p.join(targetSdkDir.path, 'bin', 'internal', 'shared.bat'),
      );
      expect(reconSharedBat.existsSync(), isTrue);
      expect(
        reconSharedBat.readAsStringSync(),
        contains('REM TRUNCATED_GIT_BYPASS'),
      );
      expect(
        reconSharedBat.readAsStringSync(),
        contains(
          r'IF NOT EXIST "%FLUTTER_ROOT%\bin\cache\flutter.version.json" CALL :do_ensure_engine_version',
        ),
      );
    });

    test('7. extractOrGenerateVersionMetadata preserves existing JSON or extracts git metadata', () async {
      // Test when flutter.version.json already exists in source
      final existingMeta = {
        'frameworkVersion': '3.44.8',
        'channel': 'beta',
        'repositoryUrl': 'https://github.com/custom/flutter.git',
        'frameworkRevision': '1111222233334444555566667777888899990000',
        'frameworkCommitDate': '2026-08-20',
        'engineRevision': 'abcdef012345',
        'dartSdkVersion': '3.6.0',
        'devToolsVersion': '2.57.0',
        'flutterVersion': '3.44.8',
      };
      final verJsonFile = File(
        p.join(sourceSdkDir.path, 'bin', 'cache', 'flutter.version.json'),
      )..parent.createSync(recursive: true);
      verJsonFile.writeAsStringSync(jsonEncode(existingMeta));

      final extracted =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            sourceSdkDir,
            '3.44.8',
          );
      expect(
        extracted['frameworkRevision'],
        equals('1111222233334444555566667777888899990000'),
      );
      expect(extracted['channel'], equals('beta'));
    });

    test('8. extractOrGenerateVersionMetadata handles git worktree files and produces deterministic fallbacks', () async {
      final worktreeDir = Directory(p.join(tempDir.path, 'worktree_test'))
        ..createSync(recursive: true);
      File(p.join(worktreeDir.path, '.git'))
          .writeAsStringSync('gitdir: /some/path\n');
      File(p.join(worktreeDir.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('9876543210\n');

      final meta1 = await FlutterIngestHooks.extractOrGenerateVersionMetadata(
        worktreeDir,
        '3.44.8',
      );
      final meta2 = await FlutterIngestHooks.extractOrGenerateVersionMetadata(
        worktreeDir,
        '3.44.8',
      );
      expect(
        meta1['frameworkCommitDate'],
        equals(meta2['frameworkCommitDate']),
      );
      expect(meta1['engineRevision'], equals('9876543210'));
    });

    test('9. scanEntities and scanFiles inherit builder properties when not overridden', () {
      final trimmedBuilder = CiManifestBuilder(
        casPool: casPool,
        trim: true,
        stripCache: true,
      );
      final entities = trimmedBuilder.scanEntities(sourceSdkDir);
      final files = trimmedBuilder.scanFiles(sourceSdkDir);
      final paths = entities
          .map(
            (e) => p
                .relative(e.path, from: sourceSdkDir.path)
                .replaceAll('\\', '/'),
          )
          .toSet();

      expect(paths.contains('LICENSE'), isTrue);
      expect(paths.contains('README.md'), isFalse);
      expect(
        paths.contains('bin/cache/flutter_tools.snapshot'),
        isFalse,
      ); // stripCache inherited
      expect(files.every((f) => !f.path.contains('README.md')), isTrue);
    });

    test('10. Excludes duplicate nested bin/cache/artifacts/engine/<platform>/dart-sdk/ and .engine_stamp files', () async {
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/artifacts/engine/linux-x64/dart-sdk/bin/dart',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/artifacts/engine/darwin-x64/dart-sdk/version',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/artifacts/engine/windows-x64/dart-sdk/bin/dart.exe',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/artifacts/engine/linux-x64/.engine_stamp',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/artifacts/dart-sdk/linux-x64/.engine_stamp',
          stripCache: false,
        ),
        isFalse,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/dart-sdk/bin/dart',
          stripCache: false,
        ),
        isTrue,
      );
      expect(
        FlutterIngestHooks.isTrimmedPathAllowed(
          'bin/cache/artifacts/dart-sdk/linux-x64/dart-sdk/bin/dart',
          stripCache: false,
        ),
        isTrue,
      );

      // Also verify buildManifest strips duplicate engine/<platform>/dart-sdk/ even if present on disk
      final dupDartFile =
          File(
              p.join(
                sourceSdkDir.path,
                'bin',
                'cache',
                'artifacts',
                'engine',
                'linux-x64',
                'dart-sdk',
                'bin',
                'dart',
              ),
            )
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('duplicate dart binary');
      final stampFile = File(
        p.join(
          sourceSdkDir.path,
          'bin',
          'cache',
          'artifacts',
          'engine',
          'linux-x64',
          '.engine_stamp',
        ),
      )..writeAsStringSync('abcdef0123456789');

      final outDb = p.join(tempDir.path, 'manifest_no_dup_dart.fb.zst');
      final builder = CiManifestBuilder(
        casPool: casPool,
        compression: CompressionLevel.fast,
        trim: true,
      );
      final res = await builder.buildManifest(
        sourceDir: sourceSdkDir,
        version: '3.44.9',
        outputDbPath: outDb,
      );
      final paths = res.manifest.artifacts.map((a) => a.path).toSet();
      expect(
        paths.any((p) => p.contains('artifacts/engine/linux-x64/dart-sdk')),
        isFalse,
      );
      expect(paths.any((p) => p.contains('.engine_stamp')), isFalse);
      expect(paths.contains('bin/cache/dart-sdk/version'), isTrue);

      dupDartFile.deleteSync();
      stampFile.deleteSync();
    });

    test('11. extractOrGenerateVersionMetadata reads bin/internal/devtools.version dynamically and falls back when absent', () async {
      // 1. Neither bin/internal/devtools.version nor dart-sdk/bin/resources/devtools/version.json exists -> 'unknown'
      final noDevtoolsDir = Directory(p.join(tempDir.path, 'no_devtools_sdk'))
        ..createSync(recursive: true);
      final metaFallback =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            noDevtoolsDir,
            '3.44.8',
          );
      expect(metaFallback['devToolsVersion'], equals('unknown'));

      // 2. Fallback to bin/cache/dart-sdk/bin/resources/devtools/version.json when devtools.version is absent
      File(
          p.join(
            noDevtoolsDir.path,
            'bin',
            'cache',
            'dart-sdk',
            'bin',
            'resources',
            'devtools',
            'version.json',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{"version": "2.64.0"}\n');
      final metaDartSdkDevtools =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            noDevtoolsDir,
            '3.44.8',
          );
      expect(metaDartSdkDevtools['devToolsVersion'], equals('2.64.0'));

      // 3. Primary source bin/internal/devtools.version takes precedence
      File(p.join(noDevtoolsDir.path, 'bin', 'internal', 'devtools.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('2.65.1\n');
      final metaPrimaryDevtools =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            noDevtoolsDir,
            '3.44.8',
          );
      expect(metaPrimaryDevtools['devToolsVersion'], equals('2.65.1'));
    });

    test('12. compile_flutter_tools_dill fails loudly when compilation fails instead of silently writing a 41-byte stub', () async {
      final toolsEntry = File(
        p.join(
          sourceSdkDir.path,
          'packages',
          'flutter_tools',
          'bin',
          'flutter_tools.dart',
        ),
      );
      toolsEntry.writeAsStringSync('THIS IS INVALID DART SYNTAX @@@\n');

      final outDb = p.join(tempDir.path, 'manifest_bad_dill.fb.zst');
      final builder = CiManifestBuilder(
        casPool: casPool,
        compression: CompressionLevel.fast,
        trim: true,
        stripCache: false,
      );

      await expectLater(
        builder.buildManifest(
          sourceDir: sourceSdkDir,
          version: '3.44.8',
          outputDbPath: outDb,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('compile_flutter_tools_dill'),
          ),
        ),
      );
    });

    test('13. applyTextReplacement handles multi-line literal and regex replacements across LF and CRLF content', () {
      // Multi-line literal (YAML `|-' style, no trailing newline) against CRLF content
      final crlfMultiLiteral = YamlIngestHooks.applyTextReplacement(
        'alpha\r\nbeta\r\ngamma\r\n',
        YamlTextReplacement(literal: 'alpha\nbeta', replacement: 'ONE\nTWO\n'),
      );
      expect(crlfMultiLiteral, equals('ONE\r\nTWO\r\ngamma\r\n'));

      // Multi-line literal (YAML `|` style, with trailing newline) against CRLF content
      final crlfTrailingNewline = YamlIngestHooks.applyTextReplacement(
        'alpha\r\nbeta\r\ngamma\r\n',
        YamlTextReplacement(
          literal: 'alpha\nbeta\n',
          replacement: 'ONE\nTWO\n',
        ),
      );
      expect(crlfTrailingNewline, equals('ONE\r\nTWO\r\ngamma\r\n'));

      // Regex replacement with capture group against LF content
      final lfRegex = YamlIngestHooks.applyTextReplacement(
        '  if (check) {\n    run();\n  }\n',
        YamlTextReplacement(
          regexPattern: r'([ \t]*)if \(check\) \{',
          replacement: '\$1// patched\n\$1if (check || fallback) {\n',
        ),
      );
      expect(
        lfRegex,
        equals('  // patched\n  if (check || fallback) {\n    run();\n  }\n'),
      );
    });

    test('14. extractOrGenerateVersionMetadata repairs 0.0.0-unknown, computes GitTagVersion past dev tags, and resolves channel on detached HEAD', () async {
      final repoDir = Directory(p.join(tempDir.path, 'git_tag_version_sdk'))
        ..createSync(recursive: true);
      Process.runSync('git', [
        'init',
        '-b',
        'master',
      ], workingDirectory: repoDir.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'test@flutter.dev',
      ], workingDirectory: repoDir.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'Flutter Test',
      ], workingDirectory: repoDir.path);

      File(p.join(repoDir.path, 'bin', 'internal', 'engine.version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('9988776655443322110099887766554433221100\n');
      File(p.join(repoDir.path, 'bin', 'internal', 'devtools.version'))
          .writeAsStringSync('2.55.0\n');
      File(p.join(repoDir.path, 'bin', 'cache', 'dart-sdk', 'version'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('3.12.0\n');

      // Tagged stable commit: 3.41.5
      File(p.join(repoDir.path, 'marker.txt')).writeAsStringSync('v1\n');
      Process.runSync('git', ['add', '.'], workingDirectory: repoDir.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'Release 3.41.5',
      ], workingDirectory: repoDir.path);
      Process.runSync('git', ['tag', '3.41.5'], workingDirectory: repoDir.path);
      final stableSha =
          (Process.runSync('git', [
                    'rev-parse',
                    'HEAD',
                  ], workingDirectory: repoDir.path).stdout
                  as String)
              .trim();

      // Dev tag 3.42.0-0.2.pre + 3 untagged master commits -> 3.42.0-1.0.pre-3
      File(p.join(repoDir.path, 'marker.txt')).writeAsStringSync('dev0\n');
      Process.runSync('git', [
        'commit',
        '-am',
        'dev tag',
      ], workingDirectory: repoDir.path);
      Process.runSync('git', [
        'tag',
        '3.42.0-0.2.pre',
      ], workingDirectory: repoDir.path);

      for (var i = 1; i <= 3; i++) {
        File(p.join(repoDir.path, 'marker.txt')).writeAsStringSync('c$i\n');
        Process.runSync('git', [
          'commit',
          '-am',
          'master commit $i',
        ], workingDirectory: repoDir.path);
      }
      final masterTipSha =
          (Process.runSync('git', [
                    'rev-parse',
                    'HEAD',
                  ], workingDirectory: repoDir.path).stdout
                  as String)
              .trim();

      // Case A: Detached HEAD on tagged commit with poisoned 0.0.0-unknown + [user-branch]
      Process.runSync('git', [
        'checkout',
        stableSha,
      ], workingDirectory: repoDir.path);
      File(p.join(repoDir.path, 'bin', 'cache', 'flutter.version.json'))
          .writeAsStringSync(
            jsonEncode({
              'frameworkVersion': '0.0.0-unknown',
              'channel': '[user-branch]',
              'repositoryUrl': 'https://github.com/flutter/flutter.git',
              'frameworkRevision': stableSha,
              'frameworkCommitDate': '2026-10-18 10:00:00 -0700',
              'engineRevision': '9988776655443322110099887766554433221100',
              'dartSdkVersion': '3.12.0 (build 3.12.0-custom)',
              'devToolsVersion': '2.55.0',
              'flutterVersion': '0.0.0-unknown',
            }),
          );

      final repairedMeta =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            repoDir,
            stableSha,
          );
      expect(repairedMeta['frameworkVersion'], equals('3.41.5'));
      expect(repairedMeta['flutterVersion'], equals('3.41.5'));
      expect(repairedMeta['channel'], equals('master'));
      expect(
        repairedMeta['dartSdkVersion'],
        equals('3.12.0 (build 3.12.0-custom)'),
      );

      // Case B: Detached HEAD 3 commits past 3.42.0-0.2.pre with no cached JSON
      File(p.join(repoDir.path, 'bin', 'cache', 'flutter.version.json'))
          .deleteSync();
      Process.runSync('git', [
        'checkout',
        masterTipSha,
      ], workingDirectory: repoDir.path);

      final computedMeta =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            repoDir,
            masterTipSha,
          );
      expect(computedMeta['frameworkVersion'], equals('3.42.0-1.0.pre-3'));
      expect(computedMeta['flutterVersion'], equals('3.42.0-1.0.pre-3'));
      expect(computedMeta['channel'], equals('master'));
      expect(computedMeta['frameworkRevision'], equals(masterTipSha));
    });

    test('15. shared.bat and shared.sh guard flutter.version.json deletion when .git is absent without corrupting CALL :subroutine', () async {
      File(p.join(sourceSdkDir.path, 'bin', 'internal', 'shared.sh'))
          .writeAsStringSync(
            '#!/usr/bin/env bash\n'
            'if [[ ! -e "\$FLUTTER_ROOT/.git" ]]; then\n'
            '  exit 1\n'
            'fi\n'
            '  rm -f "\$FLUTTER_ROOT/version"\n'
            '  rm -f "\$FLUTTER_ROOT/bin/cache/flutter.version.json"\n',
          );
      File(p.join(sourceSdkDir.path, 'bin', 'internal', 'shared.bat'))
          .writeAsStringSync(
            '@ECHO off\r\n'
            ':acquire_lock\r\n'
            '  CALL :subroutine %* 2>&3 9> "%cache_dir%\\flutter.bat.lock" || GOTO acquire_lock\r\n'
            '  GOTO :after_subroutine\r\n'
            ':subroutine\r\n'
            '  IF NOT EXIST "%FLUTTER_ROOT%\\.git" (\r\n'
            '    EXIT /B 1\r\n'
            '  )\r\n'
            '  CALL :do_ensure_engine_version\r\n'
            '  :do_snapshot\r\n'
            '    IF EXIST "%FLUTTER_ROOT%\\version" DEL "%FLUTTER_ROOT%\\version"\r\n'
            '    IF EXIST "%FLUTTER_ROOT%\\bin\\cache\\flutter.version.json" DEL "%FLUTTER_ROOT%\\bin\\cache\\flutter.version.json"\r\n',
          );

      final dbPath = p.join(tempDir.path, 'manifest_shared_guards.db');
      final packPath = p.join(tempDir.path, 'shared_guards.pack');
      final builder = CiManifestBuilder(casPool: casPool, trim: true);
      await builder.buildManifest(
        sourceDir: sourceSdkDir,
        version: '3.44.8',
        outputDbPath: dbPath,
        outputPackPath: packPath,
      );

      final targetSdkDir = Directory(
        p.join(tempDir.path, 'recon_shared_guards'),
      )..createSync(recursive: true);
      final upgrade = await ZeroCasEngine().upgrade(
        targetDir: targetSdkDir,
        targetManifest: ManifestConverter.load(dbPath),
        localPackFile: File(packPath),
      );
      expect(upgrade.isSuccess, isTrue);

      final patchedSh = File(
        p.join(targetSdkDir.path, 'bin', 'internal', 'shared.sh'),
      ).readAsStringSync();
      expect(
        patchedSh,
        contains(
          r'if [[ -e "$FLUTTER_ROOT/.git" ]]; then rm -f "$FLUTTER_ROOT/bin/cache/flutter.version.json"; fi',
        ),
      );

      final patchedBat = File(
        p.join(targetSdkDir.path, 'bin', 'internal', 'shared.bat'),
      ).readAsStringSync();
      expect(
        patchedBat,
        contains(
          r'  CALL :subroutine %* 2>&3 9> "%cache_dir%\flutter.bat.lock" || GOTO acquire_lock',
        ),
      );
      expect(
        patchedBat,
        contains(
          ':subroutine\r\n'
          '  REM TRUNCATED_GIT_BYPASS\r\n'
          '  IF EXIST "%FLUTTER_ROOT%\\bin\\cache\\flutter.version.json" IF EXIST "%FLUTTER_ROOT%\\bin\\cache\\flutter_tools.snapshot" EXIT /B 0\r\n',
        ),
      );
      expect(
        patchedBat,
        contains(
          r'IF EXIST "%FLUTTER_ROOT%\.git" IF EXIST "%FLUTTER_ROOT%\bin\cache\flutter.version.json" DEL "%FLUTTER_ROOT%\bin\cache\flutter.version.json"',
        ),
      );
    });

    test('16. Real Flutter SDK flutter_tools overlay compilation has no host file:// URIs and preserves version without .git', () async {
      final hostFlutter = Directory('/opt/flutter/stable');
      final hostToolsEntry = File(
        p.join(
          hostFlutter.path,
          'packages',
          'flutter_tools',
          'bin',
          'flutter_tools.dart',
        ),
      );
      if (!await hostFlutter.exists() || !await hostToolsEntry.exists()) {
        markTestSkipped('Host Flutter SDK not present at /opt/flutter/stable');
        return;
      }

      // Run prepareIngestItems directly against read-only /opt/flutter/stable!
      // Because /opt/flutter/stable is read-only, this also proves at the OS level
      // that text_patches + compile_flutter_tools_dill never mutate sourceDir.
      final synthDir = Directory(p.join(tempDir.path, 'real_flutter_synth'))
        ..createSync(recursive: true);
      final relMap = <String, FileSystemEntity>{};
      final items = await FlutterProjectProfile.yamlProfile.ingestHooks
          .prepareIngestItems(
            sourceDir: hostFlutter,
            scannedEntities: [
              File(
                p.join(
                  hostFlutter.path,
                  'packages',
                  'flutter_tools',
                  'lib',
                  'src',
                  'version.dart',
                ),
              ),
              File(p.join(hostFlutter.path, 'bin', 'flutter')),
              File(p.join(hostFlutter.path, 'bin', 'internal', 'shared.sh')),
              File(
                p.join(
                  hostFlutter.path,
                  'bin',
                  'internal',
                  'update_engine_version.sh',
                ),
              ),
            ],
            version: '3.43.0-1.0.pre-12',
            channel: 'master',
            trim: true,
            stripCache: false,
            strategy: IngestStrategy.sealed,
            ensureSyntheticDir: () => synthDir,
          );
      for (final it in items) {
        relMap[it.manifestRelPath] = it.entity;
      }

      final compiledDill = File(
        p.join(synthDir.path, 'bin', 'cache', 'flutter_tools.dill'),
      );
      expect(compiledDill.existsSync(), isTrue);
      expect(compiledDill.lengthSync(), greaterThan(1024 * 1024));
      final dillLatin1 = latin1.decode(compiledDill.readAsBytesSync());
      expect(dillLatin1, isNot(contains(hostFlutter.path)));
      expect(dillLatin1, isNot(contains(synthDir.path)));
      expect(dillLatin1, isNot(contains('pachunk_vroot_')));

      // Create a dummy parent git repo to verify git-less SDK never climbs into parent .git!
      final parentGitRepo = Directory(p.join(tempDir.path, 'app_monorepo'))
        ..createSync(recursive: true);
      Process.runSync('git', [
        'init',
        '-b',
        'main',
      ], workingDirectory: parentGitRepo.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'app@example.com',
      ], workingDirectory: parentGitRepo.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'App Author',
      ], workingDirectory: parentGitRepo.path);
      File(p.join(parentGitRepo.path, 'README.md')).writeAsStringSync('app\n');
      Process.runSync('git', [
        'add',
        '.',
      ], workingDirectory: parentGitRepo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'Unrelated parent app commit',
      ], workingDirectory: parentGitRepo.path);
      final parentAppSha =
          (Process.runSync('git', [
                    'rev-parse',
                    'HEAD',
                  ], workingDirectory: parentGitRepo.path).stdout
                  as String)
              .trim();

      final extractedSdk = Directory(
        p.join(parentGitRepo.path, 'vendor', 'flutter_sdk'),
      )..createSync(recursive: true);
      Directory(p.join(extractedSdk.path, 'bin', 'internal'))
          .createSync(recursive: true);
      Directory(p.join(extractedSdk.path, 'bin', 'cache'))
          .createSync(recursive: true);

      // Populate stubs, patched launchers, cache stamps, and compiled patched dill
      File(p.join(extractedSdk.path, 'dev', '.dartignore'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('');
      File(p.join(extractedSdk.path, 'examples', '.dartignore'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('');
      for (final stampName in [
        'engine.stamp',
        'engine_stamp.json',
        'flutter_sdk.stamp',
        'material_fonts.stamp',
      ]) {
        final sf = File(p.join(hostFlutter.path, 'bin', 'cache', stampName));
        if (sf.existsSync()) {
          sf.copySync(p.join(extractedSdk.path, 'bin', 'cache', stampName));
        }
      }
      File(relMap['bin/flutter']!.path)
          .copySync(p.join(extractedSdk.path, 'bin', 'flutter'));
      Process.runSync('chmod', [
        '+x',
        p.join(extractedSdk.path, 'bin', 'flutter'),
      ]);
      for (final entity in Directory(
        p.join(hostFlutter.path, 'bin', 'internal'),
      ).listSync()) {
        if (entity is File) {
          final name = p.basename(entity.path);
          final patched = relMap['bin/internal/$name'];
          File(patched?.path ?? entity.path)
              .copySync(p.join(extractedSdk.path, 'bin', 'internal', name));
        }
      }
      Link(p.join(extractedSdk.path, 'bin', 'cache', 'dart-sdk'))
          .createSync(p.join(hostFlutter.path, 'bin', 'cache', 'dart-sdk'));
      Link(p.join(extractedSdk.path, 'packages'))
          .createSync(p.join(hostFlutter.path, 'packages'));
      compiledDill.copySync(
        p.join(extractedSdk.path, 'bin', 'cache', 'flutter_tools.dill'),
      );

      // Synthesize flutter.version.json directly via generate_flutter_version_json on git-less extractedSdk
      final verJsonFile = File(
        p.join(extractedSdk.path, 'bin', 'cache', 'flutter.version.json'),
      );
      final synthMeta =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            extractedSdk,
            '3.43.0-1.0.pre-12',
            channel: 'master',
          );
      verJsonFile.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(synthMeta),
      );

      final warmed = await FlutterClientHooks.warmupFlutterToolsSnapshot(
        targetDir: extractedSdk,
      );
      expect(warmed, isTrue);

      // Run `flutter --version` TWICE in a row to verify 1st run neither deletes nor poisons flutter.version.json!
      final run1 = Process.runSync(
        p.join(extractedSdk.path, 'bin', 'flutter'),
        ['--version', '--suppress-analytics'],
        workingDirectory: parentGitRepo.path,
      );
      expect(
        run1.exitCode,
        equals(0),
        reason: 'stdout: ${run1.stdout}\nstderr: ${run1.stderr}',
      );
      expect(
        run1.stdout.toString(),
        contains(
          'Flutter 3.43.0-1.0.pre-12 • channel master • https://github.com/flutter/flutter.git',
        ),
      );
      expect(run1.stdout.toString(), isNot(contains('(unknown)')));
      expect(run1.stdout.toString(), contains('ago)'));
      expect(
        run1.stdout.toString(),
        isNot(contains(parentAppSha.substring(0, 10))),
      );

      final run2 = Process.runSync(
        p.join(extractedSdk.path, 'bin', 'flutter'),
        ['--version', '--machine', '--suppress-analytics'],
        workingDirectory: parentGitRepo.path,
      );
      expect(
        run2.exitCode,
        equals(0),
        reason: 'stdout: ${run2.stdout}\nstderr: ${run2.stderr}',
      );
      final machineJson =
          jsonDecode(run2.stdout.toString()) as Map<String, dynamic>;
      expect(machineJson['frameworkVersion'], equals('3.43.0-1.0.pre-12'));
      expect(machineJson['channel'], equals('master'));
      expect(verJsonFile.existsSync(), isTrue);
    });

    test('17. Slash branches, explicit channels, engineCommitDate, multi-branch detached HEAD, and git-less 0.0.0-unknown repair', () async {
      final repo = Directory(p.join(tempDir.path, 'channel_edge_cases_sdk'))
        ..createSync(recursive: true);
      Process.runSync('git', [
        'init',
        '-b',
        'master',
      ], workingDirectory: repo.path);
      Process.runSync('git', [
        'config',
        'user.email',
        'test@flutter.dev',
      ], workingDirectory: repo.path);
      Process.runSync('git', [
        'config',
        'user.name',
        'Flutter Test',
      ], workingDirectory: repo.path);
      File(p.join(repo.path, 'bin', 'cache', 'engine_stamp.json'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'git_revision': '11223344556677889900aabbccddeeff00112233',
            'git_revision_date': '2026-10-07T11:09:12-06:00',
            'content_hash': 'ffeeddccbbaa99887766554433221100ffeeddcc',
          }),
        );

      // Historical master commit with dev tag 3.41.0-0.0.pre
      File(p.join(repo.path, 'f.txt')).writeAsStringSync('c1\n');
      Process.runSync('git', ['add', '.'], workingDirectory: repo.path);
      Process.runSync('git', [
        'commit',
        '-m',
        'dev base',
      ], workingDirectory: repo.path);
      Process.runSync('git', [
        'tag',
        '3.41.0-0.0.pre',
      ], workingDirectory: repo.path);
      final oldMasterSha =
          (Process.runSync('git', [
                    'rev-parse',
                    'HEAD',
                  ], workingDirectory: repo.path).stdout
                  as String)
              .trim();

      // Advance branch off into origin/stable and origin/beta
      File(p.join(repo.path, 'f.txt')).writeAsStringSync('stable_release\n');
      Process.runSync('git', [
        'commit',
        '-am',
        'stable tip',
      ], workingDirectory: repo.path);
      final stableTip =
          (Process.runSync('git', [
                    'rev-parse',
                    'HEAD',
                  ], workingDirectory: repo.path).stdout
                  as String)
              .trim();
      Process.runSync('git', [
        'update-ref',
        'refs/remotes/origin/stable',
        stableTip,
      ], workingDirectory: repo.path);

      File(p.join(repo.path, 'f.txt')).writeAsStringSync('beta_release\n');
      Process.runSync('git', [
        'commit',
        '-am',
        'beta tip',
      ], workingDirectory: repo.path);
      final betaTip =
          (Process.runSync('git', [
                    'rev-parse',
                    'HEAD',
                  ], workingDirectory: repo.path).stdout
                  as String)
              .trim();
      Process.runSync('git', [
        'update-ref',
        'refs/remotes/origin/beta',
        betaTip,
      ], workingDirectory: repo.path);

      File(p.join(repo.path, 'f.txt')).writeAsStringSync('master_head\n');
      Process.runSync('git', [
        'commit',
        '-am',
        'master tip',
      ], workingDirectory: repo.path);
      final masterTip =
          (Process.runSync('git', [
                    'rev-parse',
                    'HEAD',
                  ], workingDirectory: repo.path).stdout
                  as String)
              .trim();
      Process.runSync('git', [
        'update-ref',
        'refs/remotes/origin/master',
        masterTip,
      ], workingDirectory: repo.path);

      // 1. Detached HEAD at exact tips resolves stable / beta / master accurately
      Process.runSync('git', [
        'checkout',
        stableTip,
      ], workingDirectory: repo.path);
      final atStable =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            repo,
            '3.41.5',
          );
      expect(atStable['channel'], equals('stable'));
      expect(atStable['engineCommitDate'], equals('2026-10-07 17:09:12.000Z'));

      Process.runSync('git', [
        'checkout',
        betaTip,
      ], workingDirectory: repo.path);
      final atBeta = await FlutterIngestHooks.extractOrGenerateVersionMetadata(
        repo,
        '3.42.0-0.1.pre',
      );
      expect(atBeta['channel'], equals('beta'));

      // 2. Detached HEAD at historical commit contained in BOTH origin/stable AND origin/master resolves master (not stable!)
      Process.runSync('git', [
        'checkout',
        oldMasterSha,
      ], workingDirectory: repo.path);
      final atOldMaster =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            repo,
            '3.41.0-0.0.pre',
          );
      expect(atOldMaster['channel'], equals('master'));

      // 3. Slash branch name with cached [user-branch] does not crash or leak branch name, unless explicit channel passed
      Process.runSync('git', [
        'checkout',
        '-b',
        'feature/slash/test',
      ], workingDirectory: repo.path);
      File(p.join(repo.path, 'bin', 'cache', 'flutter.version.json'))
          .writeAsStringSync(
            jsonEncode({
              'frameworkVersion': '0.0.0-unknown',
              'channel': '[user-branch]',
              'repositoryUrl': 'https://github.com/flutter/flutter.git',
              'frameworkRevision': oldMasterSha,
              'frameworkCommitDate': '2026-10-01 00:00:00 +0000',
              'engineRevision': '11223344556677889900aabbccddeeff00112233',
              'dartSdkVersion': '3.12.0',
              'devToolsVersion': '2.55.0',
              'flutterVersion': '0.0.0-unknown',
            }),
          );
      final slashRedacted =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            repo,
            '3.41.0-0.0.pre',
          );
      expect(slashRedacted['channel'], equals('[user-branch]'));
      expect(
        slashRedacted['engineCommitDate'],
        equals('2026-10-07 17:09:12.000Z'),
      );

      final slashOverridden =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            repo,
            '3.41.0-0.0.pre',
            channel: 'beta',
          );
      expect(slashOverridden['channel'], equals('beta'));

      // 4. Git-less directory with poisoned 0.0.0-unknown repairs version WITHOUT wiping valid frameworkRevision
      Directory(p.join(repo.path, '.git')).deleteSync(recursive: true);
      final gitlessRepaired =
          await FlutterIngestHooks.extractOrGenerateVersionMetadata(
            repo,
            '3.41.5',
            channel: 'stable',
          );
      expect(gitlessRepaired['frameworkVersion'], equals('3.41.5'));
      expect(gitlessRepaired['flutterVersion'], equals('3.41.5'));
      expect(gitlessRepaired['frameworkRevision'], equals(oldMasterSha));
      expect(gitlessRepaired['channel'], equals('stable'));
    });

    test('18. Deterministic zero-file-URI flutter_tools.dill compilation, run/run_windows helper parity, and Bazel 7.4+ runfiles unescaping', () async {
      // 1. Verify run: and run_windows: in flutter_profile.yaml embed byte-identical Dart helpers with valid PowerShell closure
      for (final cmdName in [
        'generate_flutter_version_json',
        'compile_flutter_tools_dill',
      ]) {
        final cmd = FlutterProjectProfile
            .yamlProfile
            .spec
            .trimMutations
            .preIngestCommands
            .firstWhere((c) => c.name == cmdName);
        final posixMatch = RegExp(r"<<'DART_EOF'\n([\s\S]*?)\nDART_EOF\n")
            .firstMatch(cmd.run);
        final winMatch = RegExp(r"@'\n([\s\S]*?)\n'@\n")
            .firstMatch(cmd.runWindows ?? '');
        expect(posixMatch, isNotNull, reason: 'Missing DART_EOF in $cmdName');
        expect(
          winMatch,
          isNotNull,
          reason: 'Missing column-0 PowerShell here-string in $cmdName',
        );
        expect(winMatch!.group(1), equals(posixMatch!.group(1)));
      }

      // 2. Compile identical source across two distinct temp directories (including spaces) and verify byte-identical output + zero host file:// URIs
      Uint8List? firstDill;
      for (final dirName in ['synth_alpha', 'synth beta with spaces 999']) {
        final synth = Directory(p.join(tempDir.path, dirName))
          ..createSync(recursive: true);
        await FlutterProjectProfile.yamlProfile.ingestHooks.prepareIngestItems(
          sourceDir: sourceSdkDir,
          scannedEntities: [
            File(
              p.join(
                sourceSdkDir.path,
                'packages',
                'flutter_tools',
                'bin',
                'flutter_tools.dart',
              ),
            ),
          ],
          version: '3.44.8',
          trim: true,
          stripCache: false,
          strategy: IngestStrategy.sealed,
          ensureSyntheticDir: () => synth,
        );
        final bytes = File(
          p.join(synth.path, 'bin', 'cache', 'flutter_tools.dill'),
        ).readAsBytesSync();
        final text = latin1.decode(bytes);
        final fileUris = RegExp(r'file:///[A-Za-z0-9_./~:-]{1,80}')
            .allMatches(text)
            .map((m) => m.group(0)!)
            .where((u) => !u.startsWith('file:///80443'))
            .toList();
        expect(fileUris, isEmpty);
        expect(text, isNot(contains(tempDir.path)));
        expect(text, isNot(contains('pachunk_vroot_')));
        if (firstDill == null) {
          firstDill = bytes;
        } else {
          expect(bytes, equals(firstDill));
        }
      }

      // 3. Verify Bazel >=7.4 space-prefixed escaped runfiles manifest parsing (\s, \n, \b, and \bs order safety)
      expect(
        parseRunfilesManifestEntry(
          '_main/pachunk/lib/profiles/flutter/flutter_profile.yaml /abs/path/flutter_profile.yaml',
        ),
        equals((
          key: '_main/pachunk/lib/profiles/flutter/flutter_profile.yaml',
          target: '/abs/path/flutter_profile.yaml',
        )),
      );
      expect(
        parseRunfilesManifestEntry(
          r' _main/dir\swith\sspace/file.yaml C:\bUsers\bJohn\sDoe\bfoo\bs\bfile.yaml',
        ),
        equals((
          key: '_main/dir with space/file.yaml',
          target: r'C:\Users\John Doe\foo\s\file.yaml',
        )),
      );
    });

    test('19. Excludes host-specific bin/cache stamp/lock/.dartignore files and suppresses false Windows delta warnings', () async {
      await File(p.join(sourceSdkDir.path, 'bin', 'cache', '.dartignore'))
          .writeAsString('');
      await File(
        p.join(sourceSdkDir.path, 'bin', 'cache', 'flutter_tools.stamp'),
      ).writeAsString('0123456789abcdef0123456789abcdef01234567:\n');
      await File(p.join(sourceSdkDir.path, 'bin', 'cache', 'flutter.bat.lock'))
          .writeAsString('');

      final builder = CiManifestBuilder(
        casPool: casPool,
        compression: CompressionLevel.fast,
        trim: true,
      );
      final dbA = p.join(tempDir.path, 'manifest_win_a.fb.zst');
      final packA = p.join(tempDir.path, 'win_a.pack');
      await builder.buildManifest(
        sourceDir: sourceSdkDir,
        version: '3.47.7',
        outputDbPath: dbA,
        outputPackPath: packA,
      );

      await File(p.join(sourceSdkDir.path, 'version'))
          .writeAsString('3.47.6\n');
      final dbB = p.join(tempDir.path, 'manifest_win_b.fb.zst');
      final packB = p.join(tempDir.path, 'win_b.pack');
      await builder.buildManifest(
        sourceDir: sourceSdkDir,
        version: '3.47.6',
        outputDbPath: dbB,
        outputPackPath: packB,
      );

      final manifestA = ManifestConverter.load(dbA);
      final manifestB = ManifestConverter.load(dbB);
      final pathsA = manifestA.artifacts.map((a) => a.path).toSet();
      expect(pathsA, isNot(contains('bin/cache/.dartignore')));
      expect(pathsA, isNot(contains('bin/cache/flutter_tools.stamp')));
      expect(pathsA, isNot(contains('bin/cache/flutter.bat.lock')));
      expect(pathsA, contains('dev/.dartignore'));
      expect(pathsA, contains('examples/.dartignore'));

      final targetDir = await Directory(p.join(tempDir.path, 'win_target_sdk'))
          .create(recursive: true);
      final engine = ZeroCasEngine();
      await engine.upgrade(
        targetDir: targetDir,
        targetManifest: manifestA,
        localPackFile: File(packA),
      );
      expect(
        await File(p.join(targetDir.path, 'bin', 'cache', '.dartignore'))
            .exists(),
        isTrue,
      );

      // Simulate Windows shared.bat / flutter_windows_*.zip writing CRLF .dartignore,
      // quoted CRLF flutter_tools.stamp, and flutter.bat.lock on disk.
      await File(p.join(targetDir.path, 'bin', 'cache', '.dartignore'))
          .writeAsString('\r\n');
      await File(p.join(targetDir.path, 'bin', 'cache', 'flutter_tools.stamp'))
          .writeAsString('"0123456789abcdef0123456789abcdef01234567:"\r\n');
      await File(p.join(targetDir.path, 'bin', 'cache', 'flutter.bat.lock'))
          .writeAsString('');

      // Even if sourceManifest is a legacy manifest that still listed both files,
      // client_default prevents false "Local file modified" warnings.
      final legacySourceManifest = ReleaseManifest(
        manifestVersion: manifestA.manifestVersion,
        releaseId: manifestA.releaseId,
        totalUncompressedSize: manifestA.totalUncompressedSize,
        artifacts: [
          ...manifestA.artifacts,
          ManifestArtifact(
            path: 'bin/cache/.dartignore',
            routingType: RoutingType.cdc.value,
            finalSize: 0,
            finalHash: 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
            chunks: const [],
          ),
          ManifestArtifact(
            path: 'bin/cache/flutter_tools.stamp',
            routingType: RoutingType.cdc.value,
            finalSize: 42,
            finalHash: '1111111111111111111111111111111111111111111111111111111111111111',
            chunks: const [
              ManifestChunk(hash: '22222222222222222222222222222222', size: 42),
            ],
          ),
        ],
        dictHash: manifestA.dictHash,
        dictSize: manifestA.dictSize,
        packUrl: manifestA.packUrl,
        dictOffset: manifestA.dictOffset,
        dictLength: manifestA.dictLength,
        engineRevision: manifestA.engineRevision,
        infoBlock: manifestA.infoBlock,
      );

      final switchRes = await engine.upgrade(
        targetDir: targetDir,
        sourceManifest: legacySourceManifest,
        targetManifest: manifestB,
        localPackFile: File(packB),
      );
      expect(
        switchRes.warnings.where((w) => w.contains('modified; fetching')),
        isEmpty,
      );
      expect(switchRes.errors, isEmpty);
    });
  });
}
