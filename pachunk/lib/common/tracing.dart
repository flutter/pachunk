import 'dart:convert';
import 'dart:io';
import 'dart:io' as io;
import 'dart:isolate';

import 'package:clock/clock.dart';

/// Represents a single Chrome Trace / Perfetto event.
class TraceEvent {
  final String name;
  final String cat;
  final String ph;
  final int ts;
  final int? dur;
  final int pid;
  final int tid;
  final Object? id;
  final String? s;
  final Map<String, dynamic>? args;

  TraceEvent({
    required this.name,
    this.cat = 'default',
    required this.ph,
    required this.ts,
    this.dur,
    required this.pid,
    required this.tid,
    this.id,
    this.s,
    this.args,
  });

  factory TraceEvent.fromJson(Map<String, dynamic> json) {
    return TraceEvent(
      name: json['name'] as String,
      cat: json['cat'] as String? ?? 'default',
      ph: json['ph'] as String,
      ts: (json['ts'] as num).toInt(),
      dur: json['dur'] != null ? (json['dur'] as num).toInt() : null,
      pid: (json['pid'] as num).toInt(),
      tid: (json['tid'] as num).toInt(),
      id: json['id'],
      s: json['s'] as String?,
      args: json['args'] as Map<String, dynamic>?,
    );
  }

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{
      'name': name,
      'cat': cat,
      'ph': ph,
      'ts': ts,
      'pid': pid,
      'tid': tid,
    };
    if (dur != null) map['dur'] = dur;
    if (id != null) map['id'] = id;
    if (s != null) map['s'] = s;
    if (args != null && args!.isNotEmpty) map['args'] = args;
    return map;
  }
}

/// High-performance Perfetto / Chrome Trace Event recorder.
/// Supports microsecond timestamps, isolate tracking, synchronous (`B`/`E` or `X`)
/// and asynchronous (`b`/`e`) slice events, and export to `trace.json` or `trace.json.gz`.
class TraceRecorder {
  static final TraceRecorder instance = TraceRecorder();
  static const int kDefaultMaxEvents = 100000;

  final List<TraceEvent> _events = [];
  final Stopwatch _stopwatch = clock.stopwatch()..start();
  final int _baseEpochMicros = clock.now().microsecondsSinceEpoch;
  final int pid;
  final int defaultTid;
  final int maxEvents;
  bool enabled;
  int _asyncIdCounter = 0;

  TraceRecorder({
    int? pid,
    int? defaultTid,
    bool recordMetadata = true,
    this.enabled = true,
    this.maxEvents = kDefaultMaxEvents,
  }) : pid = pid ?? io.pid,
       defaultTid =
           defaultTid ?? (Isolate.current.debugName?.hashCode.abs() ?? 1) {
    if (recordMetadata) {
      _initMetadata();
    }
  }

  void _initMetadata() {
    _addPhaseEvent('M', 'process_name', 'default', {'name': 'compressor'});
    _addPhaseEvent('M', 'thread_name', 'default', {
      'name': Isolate.current.debugName ?? 'main',
    });
  }

  int _lastTimestampMicros = 0;

  /// Current timestamp in microseconds since epoch, guaranteeing strictly non-decreasing monotonic timestamps.
  int get currentTimestampMicros {
    final now = _baseEpochMicros + _stopwatch.elapsedMicroseconds;
    if (now <= _lastTimestampMicros) {
      _lastTimestampMicros++;
      return _lastTimestampMicros;
    }
    _lastTimestampMicros = now;
    return now;
  }

  /// Adds a raw event to the recorder, respecting [enabled] and [maxEvents].
  void addEvent(TraceEvent event) {
    if (!enabled || _events.length >= maxEvents) return;
    _events.add(event);
  }

  void _addPhaseEvent(
    String ph,
    String name, [
    String category = 'default',
    Map<String, dynamic>? args,
    int? ts,
    int? tid,
    Object? id,
    String? scope,
    int? dur,
  ]) {
    addEvent(
      TraceEvent(
        name: name,
        cat: category,
        ph: ph,
        ts: ts ?? currentTimestampMicros,
        dur: dur,
        pid: pid,
        tid: tid ?? defaultTid,
        id: id,
        s: scope,
        args: args,
      ),
    );
  }

  /// Records a synchronous Begin slice (`ph: "B"`).
  void begin(
    String name, {
    String category = 'default',
    Map<String, dynamic>? args,
    int? ts,
    int? tid,
  }) => _addPhaseEvent('B', name, category, args, ts, tid);

  /// Records a synchronous End slice (`ph: "E"`).
  void end(
    String name, {
    String category = 'default',
    Map<String, dynamic>? args,
    int? ts,
    int? tid,
  }) => _addPhaseEvent('E', name, category, args, ts, tid);

  /// Records a Complete duration slice (`ph: "X"`).
  void complete(
    String name,
    int startMicros,
    int durationMicros, {
    String category = 'default',
    Map<String, dynamic>? args,
    int? tid,
  }) => _addPhaseEvent(
    'X',
    name,
    category,
    args,
    startMicros,
    tid,
    null,
    null,
    durationMicros,
  );

  /// Records an Instant event (`ph: "i"`).
  void instant(
    String name, {
    String category = 'default',
    String scope = 't',
    Map<String, dynamic>? args,
    int? ts,
    int? tid,
  }) => _addPhaseEvent('i', name, category, args, ts, tid, null, scope);

  /// Records an Async Begin slice (`ph: "b"`).
  void asyncBegin(
    String name,
    Object id, {
    String category = 'default',
    Map<String, dynamic>? args,
    int? ts,
    int? tid,
  }) => _addPhaseEvent('b', name, category, args, ts, tid, id);

  /// Records an Async End slice (`ph: "e"`).
  void asyncEnd(
    String name,
    Object id, {
    String category = 'default',
    Map<String, dynamic>? args,
    int? ts,
    int? tid,
  }) => _addPhaseEvent('e', name, category, args, ts, tid, id);

  /// Records a Perfetto Counter event (`ph: "C"`).
  void counter(
    String name,
    Map<String, num> values, {
    String category = 'memory',
    int? ts,
    int? tid,
  }) => _addPhaseEvent(
    'C',
    name,
    category,
    Map<String, dynamic>.from(values),
    ts,
    tid,
  );

  /// Records a process RSS / memory counter snapshot.
  void recordMemorySnapshot({
    int? offHeapChunkTableBytes,
    int? inFlightAssemblyBytes,
    int? activeWorkers,
    int? ts,
  }) {
    final values = <String, num>{
      'current_rss_mb': ProcessInfo.currentRss ~/ (1024 * 1024),
      'max_rss_mb': ProcessInfo.maxRss ~/ (1024 * 1024),
    };
    if (offHeapChunkTableBytes != null) {
      values['chunk_table_mb'] = offHeapChunkTableBytes ~/ (1024 * 1024);
    }
    if (inFlightAssemblyBytes != null) {
      values['in_flight_mb'] = inFlightAssemblyBytes ~/ (1024 * 1024);
    }
    if (activeWorkers != null) {
      values['active_workers'] = activeWorkers;
    }
    counter('memory_footprint', values, ts: ts);
  }

  /// Executes a synchronous block while recording a slice event.
  T traceSync<T>(
    String name,
    T Function() block, {
    String category = 'default',
    Map<String, dynamic>? args,
    bool useCompleteEvent = true,
    int? tid,
  }) {
    final start = currentTimestampMicros;
    if (!useCompleteEvent) {
      begin(name, category: category, args: args, ts: start, tid: tid);
    }
    try {
      return block();
    } finally {
      final endTs = currentTimestampMicros;
      if (useCompleteEvent) {
        complete(
          name,
          start,
          endTs - start,
          category: category,
          args: args,
          tid: tid,
        );
      } else {
        end(name, category: category, ts: endTs, tid: tid);
      }
    }
  }

  /// Executes an asynchronous block while recording async begin/end events.
  Future<T> traceAsync<T>(
    String name,
    Future<T> Function() block, {
    String category = 'default',
    Map<String, dynamic>? args,
    Object? id,
    int? tid,
  }) async {
    final asyncId = id ?? ++_asyncIdCounter;
    final start = currentTimestampMicros;
    asyncBegin(
      name,
      asyncId,
      category: category,
      args: args,
      ts: start,
      tid: tid,
    );
    try {
      return await block();
    } finally {
      final endTs = currentTimestampMicros;
      asyncEnd(name, asyncId, category: category, ts: endTs, tid: tid);
    }
  }

  /// Returns an unmodifiable view of all recorded events.
  List<TraceEvent> get events => List.unmodifiable(_events);

  /// Number of recorded events.
  int get length => _events.length;

  /// Clears all recorded events.
  void clear() {
    _events.clear();
  }

  /// Serializes trace to standard Perfetto / Chrome Trace Event JSON structure with monotonic chronological event ordering.
  Map<String, dynamic> toMap() {
    final sortedEvents = List<TraceEvent>.from(_events)
      ..sort((a, b) {
        final cmp = a.ts.compareTo(b.ts);
        if (cmp != 0) return cmp;
        if (a.ph == 'M' && b.ph != 'M') return -1;
        if (a.ph != 'M' && b.ph == 'M') return 1;
        return 0;
      });
    return {
      'traceEvents': sortedEvents.map((e) => e.toJson()).toList(),
      'displayTimeUnit': 'ms',
    };
  }

  /// Serializes trace to a JSON string.
  String toJsonString({bool pretty = false}) {
    final data = toMap();
    if (pretty) {
      return const JsonEncoder.withIndent('  ').convert(data);
    }
    return jsonEncode(data);
  }

  /// Compresses trace events directly into GZIP format (`.json.gz`).
  List<int> toGzipBytes() {
    final jsonStr = toJsonString();
    return gzip.encode(utf8.encode(jsonStr));
  }

  /// Saves trace events to disk. Automatically applies GZIP compression if [filePath] ends with `.gz`.
  void saveToFile(String filePath) {
    final file = File(filePath);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    if (filePath.endsWith('.gz')) {
      file.writeAsBytesSync(toGzipBytes());
    } else {
      file.writeAsStringSync(toJsonString());
    }
  }
}
