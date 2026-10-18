import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';

import 'progress_view.dart';

/// ViewModel managing progress state and data-binding to [ProgressView].
class ProgressViewModel {
  final ProgressView view;
  final Stopwatch _totalStopwatch = clock.stopwatch()..start();
  final Stopwatch _phaseStopwatch = clock.stopwatch();
  final StreamController<ProgressState> _stateController =
      StreamController<ProgressState>.broadcast(sync: true);

  ProgressState _state = const ProgressState();
  String _phase = '';
  String _detail = '';
  int _completed = 0;
  int _total = 0;
  int _completedBytes = 0;
  int _totalBytes = 0;
  int _totalChunks = 0;
  int _uniqueChunks = 0;
  int _dedupedBytes = 0;
  Duration _elapsed = Duration.zero;
  double _rateBytesPerSecond = 0.0;
  bool _isIndeterminate = false;
  bool _isComplete = false;
  bool _hasError = false;
  String? _errorMessage;
  final Map<int, String> _workerStatuses = {};
  Map<int, String> _unmodifiableWorkerStatuses = const {};
  bool _workerStatusesDirty = false;
  bool _stateDirty = false;
  int _lastCurRss = 0;
  int _lastMaxRss = 0;
  Duration _lastRenderElapsed = Duration.zero;
  bool _disposed = false;
  final bool enableTimer;
  Timer? _renderTimer;

  ProgressViewModel({ProgressView? view, this.enableTimer = true})
    : view = view ?? ProgressView.detect();

  /// Creates a [ProgressViewModel] auto-detecting TTY vs Non-interactive log mode.
  factory ProgressViewModel.detect({
    bool? forceInteractive,
    IOSink? outSink,
    IOSink? errSink,
    bool enableTimer = true,
  }) {
    return ProgressViewModel(
      view: ProgressView.detect(
        forceInteractive: forceInteractive,
        outSink: outSink,
        errSink: errSink,
      ),
      enableTimer: enableTimer,
    );
  }

  /// Creates a silent no-op [ProgressViewModel] for testing.
  factory ProgressViewModel.noop() {
    return ProgressViewModel(
      view: const NoopProgressView(),
      enableTimer: false,
    );
  }

  int get _curRss {
    try {
      return ProcessInfo.currentRss;
    } catch (_) {
      return 0;
    }
  }

  int get _maxRss {
    try {
      return ProcessInfo.maxRss;
    } catch (_) {
      return 0;
    }
  }

  void _sampleRss() {
    if (view is NoopProgressView && !_stateController.hasListener) return;
    _lastCurRss = _curRss;
    _lastMaxRss = _maxRss;
  }

  void _startRenderTimer() {
    if (!enableTimer || _disposed || view is NoopProgressView) return;
    _renderTimer ??= Timer.periodic(
      const Duration(milliseconds: 80),
      _onTimerTick,
    );
  }

  void _stopRenderTimer() {
    _renderTimer?.cancel();
    _renderTimer = null;
  }

  void _onTimerTick(Timer timer) {
    if (_disposed || _isComplete || _phase.isEmpty) {
      _stopRenderTimer();
      return;
    }
    _sampleRss();
    _elapsed = _phaseStopwatch.elapsed;
    _stateDirty = true;
    _notify(isTimerTick: true);
  }

  /// Returns true if a progress update right now will trigger a view render or stream emission.
  /// Callers in tight loops can use this to avoid allocating interpolated detail strings
  /// during the 80ms throttle window.
  bool get isRenderDue {
    if (_disposed) return false;
    final hasStreamListener =
        _stateController.hasListener && !_stateController.isClosed;
    if (view is NoopProgressView && !hasStreamListener) return false;
    final timerActive = enableTimer && _renderTimer != null;
    if (!timerActive) return true;
    return (_phaseStopwatch.elapsed - _lastRenderElapsed) >=
        const Duration(milliseconds: 80);
  }

  ProgressState _materializeState() {
    if (_workerStatusesDirty) {
      _unmodifiableWorkerStatuses = _workerStatuses.isEmpty
          ? const {}
          : Map.unmodifiable(_workerStatuses);
      _workerStatusesDirty = false;
      _stateDirty = true;
    }
    if (_stateDirty) {
      if (!_isComplete && _phase.isNotEmpty) {
        _elapsed = _phaseStopwatch.elapsed;
      }
      _rateBytesPerSecond =
          (_elapsed.inMicroseconds > 10_000 && _completedBytes > 0)
          ? _completedBytes / (_elapsed.inMicroseconds / 1_000_000.0)
          : 0.0;
      _state = ProgressState(
        phase: _phase,
        detail: _detail,
        completed: _completed,
        total: _total,
        completedBytes: _completedBytes,
        totalBytes: _totalBytes,
        elapsed: _elapsed,
        rateBytesPerSecond: _rateBytesPerSecond,
        isIndeterminate: _isIndeterminate,
        isComplete: _isComplete,
        hasError: _hasError,
        errorMessage: _errorMessage,
        workerStatuses: _unmodifiableWorkerStatuses,
        currentRss: _lastCurRss,
        maxRss: _lastMaxRss,
        totalChunks: _totalChunks,
        uniqueChunks: _uniqueChunks,
        dedupedBytes: _dedupedBytes,
      );
      _stateDirty = false;
    }
    return _state;
  }

  /// Current progress state snapshot.
  ProgressState get state => _materializeState();

  /// Stream of state updates.
  Stream<ProgressState> get stateStream => _stateController.stream;

  /// Starts a new progress phase.
  void startPhase(
    String phase, {
    int? totalItems,
    int? totalBytes,
    String? detail,
    bool isIndeterminate = false,
  }) {
    if (_disposed) return;
    if (_phase.isNotEmpty && !_isComplete) {
      finishPhase();
    }
    _phaseStopwatch
      ..reset()
      ..start();
    _workerStatuses.clear();
    _unmodifiableWorkerStatuses = const {};
    _workerStatusesDirty = false;
    _sampleRss();

    _phase = phase;
    _detail = detail ?? '';
    _completed = 0;
    _total = totalItems ?? 0;
    _completedBytes = 0;
    _totalBytes = totalBytes ?? 0;
    _totalChunks = 0;
    _uniqueChunks = 0;
    _dedupedBytes = 0;
    _elapsed = Duration.zero;
    _lastRenderElapsed = Duration.zero;
    _rateBytesPerSecond = 0.0;
    _isIndeterminate =
        isIndeterminate || (totalItems == null || totalItems <= 0);
    _isComplete = false;
    _hasError = false;
    _errorMessage = null;
    _stateDirty = true;

    _startRenderTimer();
    _notify(isPhaseBoundary: true);
  }

  /// Updates progress counters and status details.
  void update({
    int? completedItems,
    int? totalItems,
    int? completedBytes,
    int? totalBytes,
    int? totalChunks,
    int? uniqueChunks,
    int? dedupedBytes,
    String? detail,
    Map<int, String>? workerStatuses,
  }) {
    if (_disposed) return;
    if (completedItems != null) _completed = completedItems;
    if (totalItems != null) {
      _total = totalItems;
      if (totalItems > 0) _isIndeterminate = false;
    }
    if (completedBytes != null) _completedBytes = completedBytes;
    if (totalBytes != null) _totalBytes = totalBytes;
    if (totalChunks != null) _totalChunks = totalChunks;
    if (uniqueChunks != null) _uniqueChunks = uniqueChunks;
    if (dedupedBytes != null) _dedupedBytes = dedupedBytes;
    if (detail != null) _detail = detail;

    if (workerStatuses != null && workerStatuses.isNotEmpty) {
      _workerStatuses.addAll(workerStatuses);
      _workerStatusesDirty = true;
    }
    _stateDirty = true;

    if (_renderTimer == null && !_isComplete && _phase.isNotEmpty) {
      _startRenderTimer();
    }
    _notify();
  }

  /// Increments completed items by [count] and optionally completed bytes.
  void incrementItems([int count = 1, int? bytes, String? detail]) {
    if (_disposed) return;
    _completed += count;
    if (bytes != null) {
      _completedBytes += bytes;
    }
    _recordHotLoopUpdate(detail);
  }

  /// Increments completed items/bytes and updates live chunk deduplication counters.
  void recordIngestProgress({
    int items = 1,
    int bytes = 0,
    int? totalChunks,
    int? uniqueChunks,
    int? dedupedBytes,
    String? detail,
  }) {
    if (_disposed) return;
    _completed += items;
    _completedBytes += bytes;
    if (totalChunks != null) _totalChunks = totalChunks;
    if (uniqueChunks != null) _uniqueChunks = uniqueChunks;
    if (dedupedBytes != null) _dedupedBytes = dedupedBytes;
    _recordHotLoopUpdate(detail);
  }

  /// Increments completed bytes.
  void incrementBytes(int bytes, [String? detail]) {
    if (_disposed) return;
    _completedBytes += bytes;
    _recordHotLoopUpdate(detail);
  }

  void _recordHotLoopUpdate(String? detail) {
    if (detail != null) {
      _detail = detail;
    }
    _stateDirty = true;
    if (_renderTimer == null && !_isComplete && _phase.isNotEmpty) {
      _startRenderTimer();
    }
    _notify(isHotLoop: true);
  }

  /// Updates status of a specific worker thread / isolate.
  void setWorkerStatus(int workerId, String status) {
    if (_disposed) return;
    _workerStatuses[workerId] = status;
    _workerStatusesDirty = true;
    _stateDirty = true;
    if (_renderTimer == null && !_isComplete && _phase.isNotEmpty) {
      _startRenderTimer();
    }
    _notify();
  }

  /// Emits an informational message to the View without disrupting progress.
  void log(String message) {
    if (_disposed) return;
    view.log(message);
  }

  /// Marks current phase as finished.
  void finishPhase({String? message}) {
    if (_disposed) return;
    _stopRenderTimer();
    _phaseStopwatch.stop();
    _sampleRss();
    _isComplete = true;
    if (message != null) {
      _detail = message;
    }
    _elapsed = _phaseStopwatch.elapsed;
    _stateDirty = true;
    _notify(isPhaseBoundary: true);
  }

  /// Marks entire operation as complete.
  void complete([String? summary]) {
    if (_disposed) return;
    _stopRenderTimer();
    if (_phase.isNotEmpty && !_isComplete) {
      finishPhase();
    }
    _totalStopwatch.stop();
    _phaseStopwatch.stop();
    _sampleRss();
    _isComplete = true;
    _elapsed = _totalStopwatch.elapsed;
    _stateDirty = true;
    _notify(isPhaseBoundary: true);
    view.complete(summary);
  }

  /// Signals an error/failure in the current phase or operation.
  void fail(String error) {
    if (_disposed) return;
    _stopRenderTimer();
    _totalStopwatch.stop();
    _phaseStopwatch.stop();
    _sampleRss();
    _isComplete = true;
    _hasError = true;
    _errorMessage = error;
    _elapsed = _totalStopwatch.elapsed;
    _stateDirty = true;
    _notify(isPhaseBoundary: true);
    view.error(error);
  }

  bool get _hasActiveStreamListener =>
      _stateController.hasListener && !_stateController.isClosed;

  bool _refreshElapsedAndCheckPeriodic({required bool isTimerTick}) {
    if (!_isComplete && _phase.isNotEmpty && !isTimerTick) {
      _elapsed = _phaseStopwatch.elapsed;
    }
    if (!enableTimer || _renderTimer == null) return false;
    if (isTimerTick) return true;
    return (_elapsed - _lastRenderElapsed) >= const Duration(milliseconds: 80);
  }

  void _notify({
    bool isPhaseBoundary = false,
    bool isTimerTick = false,
    bool isHotLoop = false,
  }) {
    if (_disposed) return;
    final hasListener = _hasActiveStreamListener;
    if (view is NoopProgressView && !hasListener) return;

    final timerActive = enableTimer && _renderTimer != null;
    final dueForPeriodic = _refreshElapsedAndCheckPeriodic(
      isTimerTick: isTimerTick,
    );
    if (timerActive && isHotLoop && !isPhaseBoundary && !dueForPeriodic) {
      return;
    }
    if (dueForPeriodic && !isPhaseBoundary && !isTimerTick) {
      _sampleRss();
    }
    final shouldRender =
        view is! NoopProgressView &&
        (isPhaseBoundary || !timerActive || dueForPeriodic);
    if (!hasListener && !shouldRender) return;

    _lastRenderElapsed = _elapsed;
    _emitState(hasListener: hasListener, shouldRender: shouldRender);
  }

  void _emitState({required bool hasListener, required bool shouldRender}) {
    final current = _materializeState();
    if (hasListener) {
      _stateController.add(current);
    }
    if (shouldRender) {
      view.render(current);
    }
  }

  /// Disposes resources.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _stopRenderTimer();
    _totalStopwatch.stop();
    _phaseStopwatch.stop();
    _stateController.close();
    view.dispose();
  }
}
