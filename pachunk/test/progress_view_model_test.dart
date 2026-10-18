import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/cas_storage.dart';
import 'package:pachunk/ci/ci_manifest_builder.dart';
import 'package:pachunk/client/zero_cas_engine.dart';
import 'package:pachunk/common/progress_view.dart';
import 'package:pachunk/common/progress_view_model.dart';

/// Helper IOSink capturing output into a StringBuffer for testing.
class StringSinkAdapter implements IOSink {
  final StringBuffer buffer = StringBuffer();
  final Completer<void> _doneCompleter = Completer<void>();

  String get output => buffer.toString();
  List<String> get lines => LineSplitter.split(output).toList();
  void clear() => buffer.clear();

  @override
  Encoding encoding = utf8;

  @override
  void add(List<int> data) {
    buffer.write(encoding.decode(data));
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> close() async {
    _doneCompleter.complete();
  }

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  Future<void> flush() async {}

  @override
  void write(Object? obj) {
    buffer.write(obj);
  }

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) {
    buffer.writeAll(objects, separator);
  }

  @override
  void writeCharCode(int charCode) {
    buffer.writeCharCode(charCode);
  }

  @override
  void writeln([Object? obj = '']) {
    buffer.writeln(obj);
  }
}

void main() {
  group('ProgressState Unit Tests', () {
    test('Calculates progress percentages and formats accurately', () {
      const state = ProgressState(
        phase: 'Ingesting Files',
        completed: 50,
        total: 100,
        completedBytes: 52428800, // 50 MB
        totalBytes: 104857600, // 100 MB
        elapsed: Duration(seconds: 4, milliseconds: 200),
        rateBytesPerSecond: 12582912, // 12 MB/s
        detail: 'flutter.pdb',
      );

      expect(state.progressFraction, equals(0.5));
      expect(state.progressPercentage, equals(50.0));
      expect(state.bytesFraction, equals(0.5));
      expect(state.bytesPercentage, equals(50.0));
      expect(state.formattedElapsed, equals('00:04.2'));
      expect(state.formattedRate, contains('12.0 MB/s'));
      expect(state.formattedBytes, equals('50.00 MB / 100.00 MB'));
      expect(state.toString(), contains('50.0%'));
    });

    test('Handles zero and boundary edge cases safely', () {
      const emptyState = ProgressState();
      expect(emptyState.progressFraction, equals(0.0));
      expect(emptyState.progressPercentage, equals(0.0));
      expect(emptyState.bytesFraction, equals(0.0));
      expect(emptyState.bytesPercentage, equals(0.0));
      expect(emptyState.formattedRate, equals('0 B/s'));
      expect(emptyState.formattedElapsed, equals('00:00.0'));

      const zeroTotal = ProgressState(completed: 10, total: 0);
      expect(zeroTotal.progressFraction, equals(0.0));

      const smallBytes = ProgressState(completedBytes: 512, totalBytes: 2048);
      expect(smallBytes.formattedBytes, equals('512 B / 2.0 KB'));
      expect(
        const ProgressState(rateBytesPerSecond: 400).formattedRate,
        equals('400.0 B/s'),
      );
      expect(
        const ProgressState(rateBytesPerSecond: 2048).formattedRate,
        equals('2.0 KB/s'),
      );
      expect(
        const ProgressState(rateBytesPerSecond: 2 * 1024 * 1024 * 1024)
            .formattedRate,
        contains('2.00 GB/s'),
      );
    });

    test('copyWith produces updated immutable state', () {
      const initial = ProgressState(phase: 'A', completed: 1);
      final updated = initial.copyWith(phase: 'B', completed: 2);

      expect(initial.phase, equals('A'));
      expect(initial.completed, equals(1));
      expect(updated.phase, equals('B'));
      expect(updated.completed, equals(2));
    });

    test('Tracks and formats RSS memory metrics correctly', () {
      const memState = ProgressState(
        phase: 'Ingesting',
        currentRss: 50 * 1024 * 1024,
        maxRss: 80 * 1024 * 1024,
      );

      expect(memState.formattedCurrentRss, equals('50.0 MB'));
      expect(memState.formattedMaxRss, equals('80.0 MB'));
      expect(memState.toString(), contains('rss: 50.0 MB (peak: 80.0 MB)'));
      expect(ProgressState.formatMemoryBytes(0), equals('0 B'));
      expect(ProgressState.formatMemoryBytes(512), equals('512 B'));
      expect(ProgressState.formatMemoryBytes(2048), equals('2.0 KB'));
      expect(
        ProgressState.formatMemoryBytes(1024 * 1024 * 1024),
        equals('1.00 GB'),
      );
    });
  });

  group('TtyProgressView Unit Tests', () {
    test('Formats elapsed hours properly when duration exceeds 1 hour', () {
      const stateHour = ProgressState(
        elapsed: Duration(hours: 1, minutes: 5, seconds: 16, milliseconds: 200),
      );
      expect(stateHour.formattedElapsed, equals('01:05:16.2'));
    });

    test('Renders ANSI progress bar and status without overflow', () {
      final outSink = StringSinkAdapter();
      final errSink = StringSinkAdapter();
      final view = TtyProgressView(
        outSink: outSink,
        errSink: errSink,
        terminalWidthOverride: 80,
        hideCursor: false,
      );

      const state = ProgressState(
        phase: 'Ingesting',
        completed: 10,
        total: 20,
        completedBytes: 1024 * 1024,
        totalBytes: 2 * 1024 * 1024,
        elapsed: Duration(seconds: 1),
        rateBytesPerSecond: 1024 * 1024,
        detail: 'libflutter.so',
      );

      view.render(state);
      expect(outSink.output, contains('\r\x1B[2K'));
      expect(outSink.output, contains('[Ingesting]'));
      expect(outSink.output, contains('50.0%'));
      expect(outSink.output, contains('(10/20)'));

      // Log line clears dynamic status and appends newline
      view.log('Discovered 20 files');
      expect(outSink.output, contains('Discovered 20 files\n'));

      // Complete line
      view.complete('✨ Finished successfully');
      expect(outSink.output, contains('✨ Finished successfully\n'));

      // Error line
      view.error('Disk full');
      expect(errSink.output, contains('❌ Disk full\n'));

      view.dispose();
    });

    test('Handles indeterminate phase and long detail truncation', () {
      final outSink = StringSinkAdapter();
      final view = TtyProgressView(
        outSink: outSink,
        terminalWidthOverride: 60,
        hideCursor: false,
      );

      const indetState = ProgressState(
        phase: 'Scanning',
        isIndeterminate: true,
        elapsed: Duration(seconds: 2, milliseconds: 500),
        detail: 'very_long_path_that_would_otherwise_overflow_the_terminal_width_60_columns',
      );

      view.render(indetState);
      expect(outSink.output, contains('[Scanning]'));
      expect(outSink.output, contains('[00:02.5]'));
      // Verifies output was constrained and did not overflow width
      final clean = outSink.output.replaceAll('\r\x1B[2K', '');
      expect(clean.length, lessThanOrEqualTo(60));

      view.dispose();
    });

    test('Adapts layout cleanly across various terminal column widths', () {
      for (final width in [120, 80, 60, 40, 25]) {
        final outSink = StringSinkAdapter();
        final view = TtyProgressView(
          outSink: outSink,
          terminalWidthOverride: width,
          hideCursor: false,
        );

        const state = ProgressState(
          phase: 'Ingesting Release Files',
          completed: 250,
          total: 500,
          completedBytes: 50 * 1024 * 1024,
          totalBytes: 100 * 1024 * 1024,
          elapsed: Duration(seconds: 10, milliseconds: 300),
          rateBytesPerSecond: 5 * 1024 * 1024,
          detail: 'bin/cache/artifacts/engine/libflutter.so',
        );

        view.render(state);
        final clean = outSink.output.replaceAll('\r\x1B[2K', '');
        expect(clean.length, lessThanOrEqualTo(width > 20 ? width : 80));
        expect(outSink.output, contains('50.0%'));
        view.dispose();
      }
    });

    test('Deduplicates completion output when rendered multiple times', () {
      final outSink = StringSinkAdapter();
      final view = TtyProgressView(
        outSink: outSink,
        terminalWidthOverride: 80,
        hideCursor: false,
      );

      const completeState = ProgressState(
        phase: 'Ingesting Files',
        completed: 10,
        total: 10,
        isComplete: true,
      );

      view.render(completeState);
      view.render(completeState); // duplicate render

      final completeMatches = RegExp(r'Complete').allMatches(outSink.output);
      expect(completeMatches.length, equals(1));

      view.dispose();
    });
  });

  group('LogProgressView Unit Tests', () {
    test('Outputs timestamped [mm:ss.S] logs with throttled milestones', () {
      final outSink = StringSinkAdapter();
      final errSink = StringSinkAdapter();
      final view = LogProgressView(
        outSink: outSink,
        errSink: errSink,
        throttleInterval: const Duration(milliseconds: 10),
      );

      view.render(
        const ProgressState(
          phase: 'Scanning Directory',
          isIndeterminate: true,
          detail: '/sdk',
        ),
      );
      expect(
        outSink.output,
        matches(
          r'\[\d{2}:\d{2}\.\d\] 🚀 \[Scanning Directory\] Starting\.\.\.',
        ),
      );

      // Milestone update (20%)
      view.render(
        const ProgressState(
          phase: 'Ingesting Files',
          completed: 20,
          total: 100,
          completedBytes: 200,
          totalBytes: 1000,
          elapsed: Duration(milliseconds: 500),
          rateBytesPerSecond: 400,
        ),
      );
      expect(
        outSink.output,
        matches(r'\[\d{2}:\d{2}\.\d\] 🚀 \[Ingesting Files\] Starting'),
      );

      // Progress milestone
      view.render(
        const ProgressState(
          phase: 'Ingesting Files',
          completed: 50,
          total: 100,
          completedBytes: 500,
          totalBytes: 1000,
          elapsed: Duration(seconds: 1),
          rateBytesPerSecond: 500,
        ),
      );
      expect(outSink.output, contains('50/100 (50.0%)'));

      // Completion
      view.render(
        const ProgressState(
          phase: 'Ingesting Files',
          completed: 100,
          total: 100,
          isComplete: true,
          elapsed: Duration(seconds: 2),
        ),
      );
      expect(
        outSink.output,
        matches(r'\[\d{2}:\d{2}\.\d\] ✅ \[Ingesting Files\] Complete'),
      );

      // Duplicate complete render should not log twice
      view.render(
        const ProgressState(
          phase: 'Ingesting Files',
          completed: 100,
          total: 100,
          isComplete: true,
          elapsed: Duration(seconds: 2),
        ),
      );
      final completeMatches = RegExp(r'Complete').allMatches(outSink.output);
      expect(completeMatches.length, equals(1));

      view.log('Information notice');
      expect(outSink.output, contains('Information notice'));

      view.error('Network timeout');
      expect(errSink.output, contains('❌ Network timeout'));

      view.dispose();
    });
  });

  group('ProgressViewModel MVVM State Machine Tests', () {
    test('Manages progress phases, streams, and view lifecycle', () async {
      final outSink = StringSinkAdapter();
      final view = LogProgressView(
        outSink: outSink,
        throttleInterval: const Duration(milliseconds: 1),
      );
      final vm = ProgressViewModel(view: view);

      final stateEvents = <ProgressState>[];
      final sub = vm.stateStream.listen(stateEvents.add);

      vm.startPhase('Phase 1', totalItems: 10, totalBytes: 1000);
      expect(vm.state.phase, equals('Phase 1'));
      expect(vm.state.total, equals(10));
      expect(vm.state.totalBytes, equals(1000));

      vm.setWorkerStatus(0, 'file_1.dart');
      expect(vm.state.workerStatuses[0], equals('file_1.dart'));

      vm.incrementItems(2, 200, 'file_1.dart');
      expect(vm.state.completed, equals(2));
      expect(vm.state.completedBytes, equals(200));

      vm.incrementBytes(100, 'file_2.dart');
      expect(vm.state.completedBytes, equals(300));

      vm.update(completedItems: 5, detail: 'halfway');
      expect(vm.state.completed, equals(5));

      vm.finishPhase(message: 'Phase 1 Done');
      expect(vm.state.isComplete, isTrue);

      vm.complete('✨ All Done');
      expect(outSink.output, contains('✨ All Done'));

      await sub.cancel();
      vm.dispose();

      expect(stateEvents.length, greaterThanOrEqualTo(5));
    });

    test('ProgressViewModel.noop does not crash or print output', () {
      final vm = ProgressViewModel.noop();
      vm.startPhase('Silent Phase', totalItems: 5);
      vm.incrementItems(1);
      vm.log('Silent log');
      vm.complete('Silent complete');
      vm.fail('Silent error');
      vm.dispose();
    });

    test('ProgressView.detect returns TtyProgressView or LogProgressView based on terminal', () {
      final tty = ProgressView.detect(forceInteractive: true);
      expect(tty, isA<TtyProgressView>());

      final log = ProgressView.detect(forceInteractive: false);
      expect(log, isA<LogProgressView>());
    });
  });

  group('CiManifestBuilder & ZeroCasEngine Progress Integration Tests', () {
    late Directory tempDir;
    late Directory sdkDir;
    late CasPool casPool;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('progress_mvvm_test_');
      sdkDir = Directory(p.join(tempDir.path, 'sdk'))
        ..createSync(recursive: true);
      casPool = CasPool(Directory(p.join(tempDir.path, 'cas_pool')));
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test(
      'CiManifestBuilder builds release and updates ProgressViewModel smoothly',
      () async {
        // Create sample release files
        final file1 = File(p.join(sdkDir.path, 'kernel.dill'))
          ..parent.createSync(recursive: true);
        file1.writeAsBytesSync(
          Uint8List.fromList(List.generate(1024, (i) => i % 256)),
        );

        final file2 = File(p.join(sdkDir.path, 'engine.pdb'))
          ..parent.createSync(recursive: true);
        file2.writeAsBytesSync(
          Uint8List.fromList(List.generate(512, (i) => (i * 3) % 256)),
        );

        final outSink = StringSinkAdapter();
        final view = LogProgressView(
          outSink: outSink,
          throttleInterval: const Duration(milliseconds: 1),
        );
        final progress = ProgressViewModel(view: view);

        final phasesSeen = <String>{};
        progress.stateStream.listen((s) {
          if (s.phase.isNotEmpty) phasesSeen.add(s.phase);
        });

        final builder = CiManifestBuilder(
          casPool: casPool,
          concurrency: 2,
          progress: progress,
        );

        final dbPath = p.join(tempDir.path, 'manifest.db');
        final packPath = p.join(tempDir.path, 'release.pack');

        final result = await builder.buildManifest(
          sourceDir: sdkDir,
          version: '1.0.0',
          outputDbPath: dbPath,
          outputPackPath: packPath,
          progress: progress,
        );

        expect(result.totalFiles, equals(2));
        expect(File(dbPath).existsSync(), isTrue);
        expect(File(packPath).existsSync(), isTrue);
        expect(phasesSeen, contains('Scanning Directory'));
        expect(phasesSeen, contains('Ingesting Release Files'));
        expect(phasesSeen, contains('Assembling Manifest & Packfile'));
        expect(outSink.output, contains('Ingesting Release Files'));

        progress.dispose();
      },
    );

    test('ZeroCasEngine upgrades release and updates ProgressViewModel across all phases', () async {
      // 1. Prepare target manifest
      final file1 = File(p.join(sdkDir.path, 'file1.txt'))
        ..parent.createSync(recursive: true);
      file1.writeAsStringSync('Initial content');

      final dbPath = p.join(tempDir.path, 'manifest.db');
      final packPath = p.join(tempDir.path, 'release.pack');
      final builder = CiManifestBuilder(casPool: casPool, concurrency: 1);
      final buildRes = await builder.buildManifest(
        sourceDir: sdkDir,
        version: '1.0.0',
        outputDbPath: dbPath,
        outputPackPath: packPath,
      );

      final targetManifest = buildRes.manifest;

      // 2. Prepare upgrade target directory
      final targetUpgradeDir = Directory(p.join(tempDir.path, 'installed_sdk'))
        ..createSync();

      final outSink = StringSinkAdapter();
      final view = LogProgressView(
        outSink: outSink,
        throttleInterval: const Duration(milliseconds: 1),
      );
      final progress = ProgressViewModel(view: view);

      final phasesSeen = <String>{};
      progress.stateStream.listen((s) {
        if (s.phase.isNotEmpty) phasesSeen.add(s.phase);
      });

      final engine = ZeroCasEngine(progress: progress);
      final upgradeRes = await engine.upgrade(
        targetDir: targetUpgradeDir,
        targetManifest: targetManifest,
        localPackFile: File(packPath),
        progress: progress,
      );

      expect(upgradeRes.isSuccess, isTrue);
      expect(phasesSeen, contains('Fast-Stat Scan'));
      expect(phasesSeen, contains('Delta Resolution'));
      expect(phasesSeen, contains('Assembling Files'));
      expect(phasesSeen, contains('Cleaning Up Obsolete Files'));

      final upgradedFile = File(p.join(targetUpgradeDir.path, 'file1.txt'));
      expect(upgradedFile.existsSync(), isTrue);
      expect(upgradedFile.readAsStringSync(), equals('Initial content'));

      progress.dispose();
    });
  });

  group('TUI Spinner & Periodic Timer Responsiveness Tests', () {
    test('Periodic timer continuously renders and updates elapsed time during long tasks without item progress', () async {
      final renderStates = <ProgressState>[];
      final view = _CapturingProgressView(onRender: renderStates.add);
      final vm = ProgressViewModel(view: view);

      vm.startPhase(
        'Processing 500MB Binary',
        totalItems: 1,
        totalBytes: 500 * 1024 * 1024,
        isIndeterminate: true,
        detail: 'normalizing libflutter.so',
      );

      expect(renderStates.length, equals(1)); // Initial startPhase render

      // Wait 250ms with ZERO item/byte increments (simulating isolate working on large file)
      await Future<void>.delayed(const Duration(milliseconds: 250));

      // Timer ticks every 80ms, so after 250ms we should have received at least 2-3 additional renders
      expect(
        renderStates.length,
        greaterThanOrEqualTo(3),
        reason: 'Timer ticks must continuously render frames even when no items complete',
      );

      // Verify elapsed time strictly increased across timer renders
      for (int i = 1; i < renderStates.length; i++) {
        expect(
          renderStates[i].elapsed,
          greaterThanOrEqualTo(renderStates[i - 1].elapsed),
        );
      }

      final countBeforeFinish = renderStates.length;
      vm.finishPhase(message: 'Normalization complete');
      expect(renderStates.length, equals(countBeforeFinish + 1));

      // Verify timer is stopped after finishPhase - no new renders should arrive
      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(
        renderStates.length,
        equals(countBeforeFinish + 1),
        reason: 'Timer must be cancelled when phase finishes',
      );

      vm.dispose();
    });

    test(
      'TtyProgressView animates spinner frames smoothly over wall-clock time',
      () async {
        final outSink = StringSinkAdapter();
        final view = TtyProgressView(
          outSink: outSink,
          terminalWidthOverride: 80,
          hideCursor: false,
        );

        const state = ProgressState(
          phase: 'Downloading Range',
          isIndeterminate: true,
        );

        view.render(state);
        final out1 = outSink.output;

        // Wait 100ms so the frame index advances by at least 1 (80ms interval)
        await Future<void>.delayed(const Duration(milliseconds: 100));
        view.render(state);
        final out2 = outSink.output;

        // Wait another 100ms
        await Future<void>.delayed(const Duration(milliseconds: 100));
        view.render(state);
        final out3 = outSink.output;

        // Ensure ANSI clears and in-place updates occurred
        expect(out1, contains('\r\x1B[2K'));
        expect(out2, contains('\r\x1B[2K'));
        expect(out3, contains('\r\x1B[2K'));
        expect(outSink.output, contains('[Downloading Range]'));

        view.dispose();
      },
    );

    test('ProgressViewModel.noop does not start or leak timers', () async {
      final noop = ProgressViewModel.noop();
      expect(noop.enableTimer, isFalse);

      noop.startPhase('Silent Phase', totalItems: 10);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      noop.finishPhase();
      noop.dispose();
    });

    test('fail stops the periodic timer immediately', () async {
      final renderStates = <ProgressState>[];
      final view = _CapturingProgressView(onRender: renderStates.add);
      final vm = ProgressViewModel(view: view);

      vm.startPhase('Risky Download', totalItems: 100);
      await Future<void>.delayed(const Duration(milliseconds: 180));

      final countBeforeFail = renderStates.length;
      expect(countBeforeFail, greaterThanOrEqualTo(2));

      vm.fail('Network connection dropped');
      expect(renderStates.length, equals(countBeforeFail + 1));
      expect(renderStates.last.hasError, isTrue);
      expect(
        renderStates.last.errorMessage,
        equals('Network connection dropped'),
      );

      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(renderStates.length, equals(countBeforeFail + 1));

      vm.dispose();
    });

    test('complete stops the periodic timer immediately', () async {
      final renderStates = <ProgressState>[];
      final view = _CapturingProgressView(onRender: renderStates.add);
      final vm = ProgressViewModel(view: view);

      vm.startPhase('Finalizing Build', totalItems: 50);
      await Future<void>.delayed(const Duration(milliseconds: 180));

      final countBeforeComplete = renderStates.length;
      expect(countBeforeComplete, greaterThanOrEqualTo(2));

      vm.complete('✨ Finished all steps');
      final countAfterComplete = renderStates.length;
      expect(countAfterComplete, greaterThan(countBeforeComplete));
      expect(renderStates.last.isComplete, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(renderStates.length, equals(countAfterComplete));

      vm.dispose();
    });

    test(
      'Multi-phase transitions cleanly restart and stop the periodic timer',
      () async {
        final renderStates = <ProgressState>[];
        final view = _CapturingProgressView(onRender: renderStates.add);
        final vm = ProgressViewModel(view: view);

        // Phase 1
        vm.startPhase('Phase 1: Scanning', isIndeterminate: true);
        await Future<void>.delayed(const Duration(milliseconds: 180));
        final phase1Renders = renderStates.length;
        expect(phase1Renders, greaterThanOrEqualTo(2));

        // Phase 2 (automatically finishes Phase 1)
        vm.startPhase('Phase 2: Normalizing Big Binary', totalItems: 1);
        await Future<void>.delayed(const Duration(milliseconds: 180));
        final phase2Renders = renderStates.length;
        expect(phase2Renders, greaterThan(phase1Renders + 1));

        // Phase 3
        vm.startPhase('Phase 3: Assembling', totalItems: 10);
        await Future<void>.delayed(const Duration(milliseconds: 180));
        final phase3Renders = renderStates.length;
        expect(phase3Renders, greaterThan(phase2Renders + 1));

        vm.finishPhase();
        final totalAtFinish = renderStates.length;

        // Verify timer stopped
        await Future<void>.delayed(const Duration(milliseconds: 180));
        expect(renderStates.length, equals(totalAtFinish));

        vm.dispose();
      },
    );
  });

  group('package:clock Deterministic Time & Mocking Tests', () {
    test(
      'ProgressViewModel calculates elapsed time and rate with simulated clock',
      () {
        var currentTime = DateTime(2026, 1, 1, 12, 0, 0);
        withClock(Clock(() => currentTime), () {
          final renderStates = <ProgressState>[];
          final view = _CapturingProgressView(onRender: renderStates.add);
          final vm = ProgressViewModel(view: view, enableTimer: false);

          vm.startPhase(
            'Simulated Download',
            totalItems: 10,
            totalBytes: 100 * 1024 * 1024,
          );
          expect(vm.state.elapsed, equals(Duration.zero));

          // Advance simulated time by 2 seconds and update 50 MB
          currentTime = currentTime.add(const Duration(seconds: 2));
          vm.update(completedItems: 5, completedBytes: 50 * 1024 * 1024);

          expect(vm.state.elapsed, equals(const Duration(seconds: 2)));
          expect(vm.state.rateBytesPerSecond, closeTo(25 * 1024 * 1024, 1000));
          expect(vm.state.formattedElapsed, equals('00:02.0'));
          expect(vm.state.formattedRate, contains('25.0 MB/s'));

          // Advance another 3 seconds and complete phase
          currentTime = currentTime.add(const Duration(seconds: 3));
          vm.finishPhase();

          expect(vm.state.elapsed, equals(const Duration(seconds: 5)));
          expect(vm.state.isComplete, isTrue);

          vm.complete();
          expect(vm.state.elapsed, equals(const Duration(seconds: 5)));

          vm.dispose();
        });
      },
    );

    test('LogProgressView throttles milestones using fake clock time', () {
      var currentTime = DateTime(2026, 1, 1, 12, 0, 0);
      withClock(Clock(() => currentTime), () {
        final outSink = StringSinkAdapter();
        final view = LogProgressView(
          outSink: outSink,
          throttleInterval: const Duration(seconds: 5),
        );

        // Initial starting render
        view.render(
          const ProgressState(phase: 'Precaching', isIndeterminate: true),
        );
        expect(outSink.lines.length, equals(1));
        expect(outSink.output, contains('Starting'));

        // Render at +1s (under throttleInterval) -> should not emit
        currentTime = currentTime.add(const Duration(seconds: 1));
        view.render(
          const ProgressState(phase: 'Precaching', isIndeterminate: true),
        );
        expect(outSink.lines.length, equals(1));

        // Render at +5s (exceeds throttleInterval) -> should emit
        currentTime = currentTime.add(const Duration(seconds: 5));
        view.render(
          const ProgressState(phase: 'Precaching', isIndeterminate: true),
        );
        expect(outSink.lines.length, equals(2));
        expect(outSink.output, contains('Working...'));

        view.dispose();
      });
    });

    test('TtyProgressView spinner frame animates with simulated clock', () {
      var currentTime = DateTime(2026, 1, 1, 12, 0, 0);
      withClock(Clock(() => currentTime), () {
        final outSink = StringSinkAdapter();
        final view = TtyProgressView(
          outSink: outSink,
          terminalWidthOverride: 80,
          hideCursor: false,
        );

        // At t=0 ms -> frame 0 ('⠋')
        view.render(
          const ProgressState(phase: 'Downloading', isIndeterminate: true),
        );
        expect(outSink.output, contains('⠋'));

        // Advance 80 ms -> frame 1 ('⠙')
        outSink.clear();
        currentTime = currentTime.add(const Duration(milliseconds: 80));
        view.render(
          const ProgressState(phase: 'Downloading', isIndeterminate: true),
        );
        expect(outSink.output, contains('⠙'));

        // Advance another 80 ms -> frame 2 ('⠹')
        outSink.clear();
        currentTime = currentTime.add(const Duration(milliseconds: 80));
        view.render(
          const ProgressState(phase: 'Downloading', isIndeterminate: true),
        );
        expect(outSink.output, contains('⠹'));

        view.dispose();
      });
    });

    test('ProgressViewModel tracks multi-phase simulated timing and resets phase elapsed', () {
      var currentTime = DateTime(2026, 1, 1, 12, 0, 0);
      withClock(Clock(() => currentTime), () {
        final renderStates = <ProgressState>[];
        final view = _CapturingProgressView(onRender: renderStates.add);
        final vm = ProgressViewModel(view: view, enableTimer: false);

        // Phase 1
        vm.startPhase('Phase 1', totalItems: 5);
        currentTime = currentTime.add(const Duration(seconds: 4));
        vm.update(completedItems: 5);
        expect(vm.state.elapsed, equals(const Duration(seconds: 4)));

        // Phase 2 automatically resets phase stopwatch
        currentTime = currentTime.add(const Duration(seconds: 1));
        vm.startPhase('Phase 2', totalItems: 10);
        expect(vm.state.elapsed, equals(Duration.zero));

        currentTime = currentTime.add(const Duration(seconds: 3));
        vm.finishPhase();
        expect(vm.state.elapsed, equals(const Duration(seconds: 3)));

        vm.complete();
        expect(vm.state.isComplete, isTrue);

        vm.dispose();
      });
    });

    test('ProgressViewModel lazily snapshots workerStatuses and defers non-boundary renders when timer is active', () {
      var currentTime = DateTime(2026, 1, 1, 12, 0, 0);
      withClock(Clock(() => currentTime), () {
        final renderStates = <ProgressState>[];
        final streamStates = <ProgressState>[];
        final view = _CapturingProgressView(onRender: renderStates.add);
        final vm = ProgressViewModel(view: view, enableTimer: true);
        final sub = vm.stateStream.listen(streamStates.add);

        vm.startPhase('Processing', totalItems: 100);
        expect(renderStates.length, equals(1));
        expect(streamStates.length, equals(1));
        renderStates.clear();
        streamStates.clear();

        // Rapid increments while timer is active do not materialize state, emit to stream, or render synchronously
        for (int i = 0; i < 10; i++) {
          vm.incrementItems(1, 1024, 'file_$i.bin');
          vm.incrementBytes(512, 'file_$i.bin');
        }
        expect(renderStates, isEmpty);
        expect(streamStates, isEmpty);
        expect(vm.state.completed, equals(10));
        expect(vm.state.completedBytes, equals(10 * 1536));

        // Worker statuses map identity is reused across state reads until modified
        vm.setWorkerStatus(0, 'Ingesting a.bin');
        final map1 = vm.state.workerStatuses;
        final map2 = vm.state.workerStatuses;
        expect(identical(map1, map2), isTrue);

        vm.setWorkerStatus(1, 'Ingesting b.bin');
        final map3 = vm.state.workerStatuses;
        expect(identical(map1, map3), isFalse);
        expect(map3[0], equals('Ingesting a.bin'));
        expect(map3[1], equals('Ingesting b.bin'));

        // Phase boundary renders and emits immediately
        renderStates.clear();
        streamStates.clear();
        vm.finishPhase();
        expect(renderStates.length, equals(1));
        expect(streamStates.length, equals(1));

        sub.cancel();
        vm.dispose();
      });
    });

    test('ProgressViewModel renders at 80ms intervals during synchronous loops when timer is starved', () async {
      var currentTime = DateTime(2026, 1, 1, 12, 0, 0);
      await withClock(Clock(() => currentTime), () async {
        final renderStates = <ProgressState>[];
        final streamStates = <ProgressState>[];
        final view = _CapturingProgressView(onRender: renderStates.add);
        final vm = ProgressViewModel(view: view, enableTimer: true);
        final sub = vm.stateStream.listen(streamStates.add);
        try {
          vm.startPhase(
            'Assembling Manifest & Packfile',
            totalItems: 100,
            totalBytes: 100000,
          );
          renderStates.clear();
          streamStates.clear();

          // Simulate a synchronous loop advancing 20ms per iteration (no event loop yield)
          var dueCount = 0;
          for (var i = 1; i <= 10; i++) {
            currentTime = currentTime.add(const Duration(milliseconds: 20));
            final due = vm.isRenderDue;
            if (due) dueCount++;
            vm.incrementItems(1, 1000, due ? 'file_$i.bin' : null);
          }

          // Over 200ms (10 * 20ms), renders should fire at 80ms (i=4) and 160ms (i=8)
          expect(dueCount, equals(2));
          expect(renderStates.length, equals(2));
          expect(streamStates.length, equals(2));
          expect(renderStates[0].completed, equals(4));
          expect(renderStates[0].detail, equals('file_4.bin'));
          expect(renderStates[1].completed, equals(8));
          expect(renderStates[1].detail, equals('file_8.bin'));
        } finally {
          await sub.cancel();
          vm.dispose();
        }
      });
    });

    test('CiManifestBuilder reports CAS staging, dictionary loading, chunk compression throughput, and packfile write hints', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'pachunk_progress_hints_test_',
      );
      try {
        final sdkDir = Directory(p.join(tempDir.path, 'sdk'))..createSync();
        File(p.join(sdkDir.path, 'hello.txt')).writeAsBytesSync(
          Uint8List.fromList(List.generate(64 * 1024, (i) => (i * 31) & 0xFF)),
        );
        Directory(p.join(sdkDir.path, 'empty_dir')).createSync();

        final states = <ProgressState>[];
        final vm = ProgressViewModel(
          view: const NoopProgressView(),
          enableTimer: false,
        );
        final sub = vm.stateStream.listen(states.add);
        try {
          final builder = CiManifestBuilder(
            casPool: CasPool(Directory(p.join(tempDir.path, 'cas'))),
            concurrency: 1,
            progress: vm,
          );
          await builder.buildManifest(
            sourceDir: sdkDir,
            outputDbPath: p.join(tempDir.path, 'manifest.fb.zst'),
            outputPackPath: p.join(tempDir.path, 'release.pack'),
            version: '1.0.0-hints',
          );
        } finally {
          await sub.cancel();
          vm.dispose();
        }

        // Ingesting Release Files reaches 100% (including empty_dir handled via directResults)
        final ingestStates = states
            .where((s) => s.phase == 'Ingesting Release Files')
            .toList();
        expect(ingestStates, isNotEmpty);
        expect(ingestStates.last.completed, equals(ingestStates.last.total));

        // Assembling Manifest & Packfile tracks totalBytes and staging detail
        final assembleStates = states
            .where((s) => s.phase == 'Assembling Manifest & Packfile')
            .toList();
        expect(assembleStates, isNotEmpty);
        expect(assembleStates.first.totalBytes, greaterThan(0));
        expect(
          assembleStates.any((s) => s.detail.contains('Staging CAS')),
          isTrue,
        );

        // Training Zstandard Dictionary reports loading corpus and training
        final dictStates = states
            .where((s) => s.phase == 'Training Zstandard Dictionary')
            .toList();
        expect(dictStates, isNotEmpty);
        expect(dictStates.any((s) => s.detail.contains('Loading')), isTrue);

        // Compressing Pack Chunks tracks totalBytes for throughput calculation
        final compressStates = states
            .where((s) => s.phase == 'Compressing Pack Chunks')
            .toList();
        expect(compressStates, isNotEmpty);
        expect(compressStates.first.totalBytes, greaterThan(0));

        // Writing Packfile reports TOC compression, chunk writing, and FlatBuffer serialization
        final writeStates = states
            .where((s) => s.phase == 'Writing Packfile')
            .toList();
        expect(writeStates, isNotEmpty);
        expect(
          writeStates.any(
            (s) => s.detail.contains('Serializing FlatBuffer manifest'),
          ),
          isTrue,
        );
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('Byte-weighted effectivePercentage, chunk deduplication stats, and TTY/Log rendering work accurately', () {
      const state = ProgressState(
        phase: 'Ingesting Release Files',
        detail: 'bin/cache/dart-sdk/bin/dart',
        completed: 254,
        total: 10114,
        completedBytes: 750 * 1024 * 1024,
        totalBytes: 1500 * 1024 * 1024,
        elapsed: Duration(seconds: 10),
        rateBytesPerSecond: 75 * 1024 * 1024,
        currentRss: 512 * 1024 * 1024,
        maxRss: 640 * 1024 * 1024,
        totalChunks: 12500,
        uniqueChunks: 8200,
        dedupedBytes: 240 * 1024 * 1024,
      );

      // Byte-weighted progress reflects 50% (750MB / 1500MB) instead of 2.5% (254 / 10114)
      expect(state.effectiveFraction, closeTo(0.5, 1e-6));
      expect(state.effectivePercentage, closeTo(50.0, 1e-6));
      expect(state.formattedChunks, contains('8.2k/12.5k'));
      expect(state.formattedChunks, contains('-240.0 MB'));

      final ttyOut = StringSinkAdapter();
      final ttyErr = StringSinkAdapter();
      final ttyView = TtyProgressView(
        outSink: ttyOut,
        errSink: ttyErr,
        terminalWidthOverride: 140,
        hideCursor: false,
      );
      ttyView.render(state);
      final renderedTty = ttyOut.output;
      expect(renderedTty, contains('50.0%'));
      expect(renderedTty, contains('(254/10114)'));
      expect(renderedTty, contains('8.2k/12.5k (-240.0 MB)'));
      expect(renderedTty, contains('[mem: 512.0 MB]'));
      ttyView.dispose();

      final logOut = StringSinkAdapter();
      final logErr = StringSinkAdapter();
      final logView = LogProgressView(
        outSink: logOut,
        errSink: logErr,
        throttleInterval: Duration.zero,
      );
      // First render emits 'Starting...' for the phase; second render emits the milestone
      logView.render(state.copyWith(completed: 10, completedBytes: 1000));
      logView.render(state);
      expect(logOut.output, contains('50.0%'));
      expect(logOut.output, contains('chunks: 8.2k/12.5k (-240.0 MB)'));
      expect(logOut.output, contains('[mem: 512.0 MB]'));
    });
  });
}

class _CapturingProgressView implements ProgressView {
  final void Function(ProgressState state) onRender;
  _CapturingProgressView({required this.onRender});

  @override
  void render(ProgressState state) {
    onRender(state);
  }

  @override
  void log(String message) {}

  @override
  void complete([String? summary]) {}

  @override
  void error(String message) {}

  @override
  void dispose() {}
}
