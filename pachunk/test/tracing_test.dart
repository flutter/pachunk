import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:test/test.dart';

import 'package:pachunk/common/tracing.dart';

void main() {
  group('TraceRecorder & Perfetto Events', () {
    late TraceRecorder tracer;

    setUp(() {
      tracer = TraceRecorder(pid: 42, defaultTid: 100, recordMetadata: true);
    });

    test('Initializes with process and thread metadata', () {
      expect(tracer.length, greaterThanOrEqualTo(2));
      final pName = tracer.events.firstWhere((e) => e.name == 'process_name');
      expect(pName.ph, equals('M'));
      expect(pName.pid, equals(42));
      expect(pName.args?['name'], equals('compressor'));

      final tName = tracer.events.firstWhere((e) => e.name == 'thread_name');
      expect(tName.ph, equals('M'));
      expect(tName.tid, equals(100));
    });

    test('Records synchronous Begin (B) and End (E) slices', () {
      tracer.begin('my_section', category: 'cdc', args: {'file': 'test.bin'});
      tracer.end('my_section', category: 'cdc', args: {'chunks': 5});

      final beginEvent = tracer.events.firstWhere(
        (e) => e.name == 'my_section' && e.ph == 'B',
      );
      expect(beginEvent.cat, equals('cdc'));
      expect(beginEvent.args?['file'], equals('test.bin'));
      expect(beginEvent.ts, greaterThan(0));

      final endEvent = tracer.events.firstWhere(
        (e) => e.name == 'my_section' && e.ph == 'E',
      );
      expect(endEvent.cat, equals('cdc'));
      expect(endEvent.args?['chunks'], equals(5));
      expect(endEvent.ts, greaterThanOrEqualTo(beginEvent.ts));
    });

    test('Records Complete (X) duration slices', () {
      tracer.complete(
        'fast_hash',
        1000000,
        500,
        category: 'crypto',
        args: {'algo': 'xxh3'},
      );

      final event = tracer.events.firstWhere((e) => e.name == 'fast_hash');
      expect(event.ph, equals('X'));
      expect(event.ts, equals(1000000));
      expect(event.dur, equals(500));
      expect(event.args?['algo'], equals('xxh3'));
    });

    test('Records Instant (i) events with scope', () {
      tracer.instant(
        'cache_hit',
        category: 'cas',
        scope: 'p',
        args: {'key': 'abc'},
      );

      final event = tracer.events.firstWhere((e) => e.name == 'cache_hit');
      expect(event.ph, equals('i'));
      expect(event.s, equals('p'));
      expect(event.args?['key'], equals('abc'));
    });

    test('Records Async Begin (b) and End (e) events', () {
      tracer.asyncBegin('download_chunk', 'async_1', category: 'net');
      tracer.asyncEnd('download_chunk', 'async_1', category: 'net');

      final b = tracer.events.firstWhere(
        (e) => e.name == 'download_chunk' && e.ph == 'b',
      );
      expect(b.id, equals('async_1'));

      final e = tracer.events.firstWhere(
        (e) => e.name == 'download_chunk' && e.ph == 'e',
      );
      expect(e.id, equals('async_1'));
    });

    test('traceSync measures execution and records complete event (X)', () {
      final result = tracer.traceSync('compute_work', () {
        int sum = 0;
        for (int i = 0; i < 10000; i++) {
          sum += i;
        }
        return sum;
      }, category: 'math');

      expect(result, equals(49995000));

      final event = tracer.events.firstWhere((e) => e.name == 'compute_work');
      expect(event.ph, equals('X'));
      expect(event.cat, equals('math'));
      expect(event.dur, isNotNull);
      expect(event.dur!, greaterThanOrEqualTo(0));
    });

    test('traceSync records event even when block throws', () {
      expect(
        () => tracer.traceSync('failing_op', () {
          throw Exception('boom');
        }),
        throwsA(isA<Exception>()),
      );

      final event = tracer.events.firstWhere((e) => e.name == 'failing_op');
      expect(event.ph, equals('X'));
    });

    test('traceAsync measures asynchronous execution', () async {
      final res = await tracer.traceAsync('async_op', () async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return 42;
      }, category: 'io');

      expect(res, equals(42));

      final b = tracer.events.firstWhere(
        (e) => e.name == 'async_op' && e.ph == 'b',
      );
      final e = tracer.events.firstWhere(
        (e) => e.name == 'async_op' && e.ph == 'e',
      );
      expect(b.id, equals(e.id));
      expect(e.ts, greaterThan(b.ts));
    });

    test('Export to JSON string and parse back cleanly', () {
      tracer.complete('work', 100, 50);
      final jsonStr = tracer.toJsonString();
      expect(jsonStr, contains('"traceEvents"'));
      expect(jsonStr, contains('"work"'));

      final parsed = jsonDecode(jsonStr) as Map<String, dynamic>;
      final eventsList = parsed['traceEvents'] as List;
      expect(eventsList, isNotEmpty);
    });

    test('Export to .json and .json.gz on disk', () {
      final tempDir = Directory.systemTemp.createTempSync('trace_test_');
      try {
        tracer.complete('disk_test', 200, 100);

        final jsonPath = '${tempDir.path}/trace.json';
        tracer.saveToFile(jsonPath);
        expect(File(jsonPath).existsSync(), isTrue);
        expect(File(jsonPath).readAsStringSync(), contains('"disk_test"'));

        final gzPath = '${tempDir.path}/trace.json.gz';
        tracer.saveToFile(gzPath);
        expect(File(gzPath).existsSync(), isTrue);

        final gzBytes = File(gzPath).readAsBytesSync();
        final decompressed = utf8.decode(gzip.decode(gzBytes));
        expect(decompressed, contains('"disk_test"'));
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('currentTimestampMicros produces strictly non-decreasing monotonic timestamps', () {
      final timestamps = <int>[];
      for (int i = 0; i < 1000; i++) {
        timestamps.add(tracer.currentTimestampMicros);
      }
      for (int i = 1; i < timestamps.length; i++) {
        expect(timestamps[i], greaterThan(timestamps[i - 1]));
      }
    });

    test('toMap sorts events chronologically with metadata priority', () {
      final rec = TraceRecorder(recordMetadata: false);
      rec.complete('late_op', 5000, 100);
      rec.complete('early_op', 1000, 50);
      rec.addEvent(
        TraceEvent(
          name: 'thread_name',
          ph: 'M',
          ts: 1000,
          pid: 1,
          tid: 1,
          args: {'name': 'main'},
        ),
      );

      final map = rec.toMap();
      final events = (map['traceEvents'] as List)
          .map((e) => TraceEvent.fromJson(e as Map<String, dynamic>))
          .toList();

      expect(events[0].name, equals('thread_name'));
      expect(events[0].ph, equals('M'));
      expect(events[1].name, equals('early_op'));
      expect(events[2].name, equals('late_op'));
    });

    test('TraceRecorder respects mock time configured with withClock', () {
      final fixedEpoch = DateTime(2026, 6, 15, 10, 30, 0);
      var simulatedTime = fixedEpoch;
      withClock(Clock(() => simulatedTime), () {
        final rec = TraceRecorder(recordMetadata: false);
        final baseTs = rec.currentTimestampMicros;
        expect(baseTs, equals(fixedEpoch.microsecondsSinceEpoch));

        simulatedTime = simulatedTime.add(const Duration(milliseconds: 50));
        rec.begin('simulated_step');

        final ev = rec.events.first;
        expect(ev.ts, equals(fixedEpoch.microsecondsSinceEpoch + 50000));
      });
    });

    test('TraceRecorder enforces enabled flag and maxEvents safety cap', () {
      final rec = TraceRecorder(recordMetadata: false, maxEvents: 3);
      for (int i = 0; i < 10; i++) {
        rec.instant('event_$i');
      }
      expect(rec.length, equals(3));

      rec.clear();
      rec.enabled = false;
      rec.begin('ignored');
      expect(rec.length, equals(0));
    });
  });
}
