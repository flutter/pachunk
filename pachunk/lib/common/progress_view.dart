import 'dart:io';

import 'package:clock/clock.dart';

/// Immutable model representing the current progress state.
final class ProgressState {
  final String phase;
  final String detail;
  final int completed;
  final int total;
  final int completedBytes;
  final int totalBytes;
  final Duration elapsed;
  final double rateBytesPerSecond;
  final bool isIndeterminate;
  final bool isComplete;
  final bool hasError;
  final String? errorMessage;
  final Map<int, String> workerStatuses;
  final int currentRss;
  final int maxRss;
  final int totalChunks;
  final int uniqueChunks;
  final int dedupedBytes;

  const ProgressState({
    this.phase = '',
    this.detail = '',
    this.completed = 0,
    this.total = 0,
    this.completedBytes = 0,
    this.totalBytes = 0,
    this.elapsed = Duration.zero,
    this.rateBytesPerSecond = 0.0,
    this.isIndeterminate = false,
    this.isComplete = false,
    this.hasError = false,
    this.errorMessage,
    this.workerStatuses = const {},
    this.currentRss = 0,
    this.maxRss = 0,
    this.totalChunks = 0,
    this.uniqueChunks = 0,
    this.dedupedBytes = 0,
  });

  /// Formatted current RSS memory string (e.g. "45.2 MB").
  String get formattedCurrentRss => formatMemoryBytes(currentRss);

  /// Formatted peak RSS memory string (e.g. "62.1 MB").
  String get formattedMaxRss => formatMemoryBytes(maxRss);

  static String formatMemoryBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// Formats an integer count compactly (e.g. "950", "12.4k", "1.25M").
  static String formatCompactCount(int count) {
    if (count < 1_000) return '$count';
    if (count < 1_000_000) return '${(count / 1_000).toStringAsFixed(1)}k';
    return '${(count / 1_000_000).toStringAsFixed(2)}M';
  }

  /// Fraction of completed items (0.0 to 1.0).
  double get progressFraction =>
      (total > 0) ? (completed / total).clamp(0.0, 1.0) : 0.0;

  /// Percentage of completed items (0.0 to 100.0), clamped so it never displays 100.0% until completed == total.
  double get progressPercentage {
    if (total <= 0) return 0.0;
    if (completed >= total) return 100.0;
    final raw = progressFraction * 100.0;
    return raw > 99.9 ? 99.9 : raw;
  }

  /// Fraction of completed bytes (0.0 to 1.0).
  double get bytesFraction =>
      (totalBytes > 0) ? (completedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;

  /// Percentage of completed bytes (0.0 to 100.0), clamped so it never displays 100.0% until completedBytes == totalBytes.
  double get bytesPercentage {
    if (totalBytes <= 0) return 0.0;
    if (completedBytes >= totalBytes) return 100.0;
    final raw = bytesFraction * 100.0;
    return raw > 99.9 ? 99.9 : raw;
  }

  /// Effective progress fraction (0.0 to 1.0), preferring byte-weighted progress
  /// when [totalBytes] is positive so LPT-ordered phases reflect actual data
  /// processed.
  double get effectiveFraction {
    if (total > 0 && completed >= total) return 1.0;
    if (totalBytes > 0) {
      return bytesFraction;
    }
    return progressFraction;
  }

  /// Effective progress percentage (0.0 to 100.0), preferring byte-weighted
  /// progress when [totalBytes] is positive.
  double get effectivePercentage {
    if (total > 0 && completed >= total) return 100.0;
    if (totalBytes > 0) {
      final raw = bytesFraction * 100.0;
      return raw > 99.9 ? 99.9 : raw;
    }
    return progressPercentage;
  }

  /// Formatted elapsed time string as [mm:ss.S] (or [hh:mm:ss.S] if hours > 0).
  String get formattedElapsed => formatElapsedDuration(elapsed);

  static String formatElapsedDuration(Duration elapsed) {
    final hours = elapsed.inHours;
    final minutes = elapsed.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = elapsed.inSeconds.remainder(60).toString().padLeft(2, '0');
    final tenths = (elapsed.inMilliseconds.remainder(1000) ~/ 100).toString();
    if (hours > 0) {
      final hh = hours.toString().padLeft(2, '0');
      return '$hh:$minutes:$seconds.$tenths';
    }
    return '$minutes:$seconds.$tenths';
  }

  /// Human-readable throughput rate (e.g. "45.2 MB/s").
  String get formattedRate {
    if (rateBytesPerSecond <= 0) return '0 B/s';
    if (rateBytesPerSecond < 1024) {
      return '${rateBytesPerSecond.toStringAsFixed(1)} B/s';
    } else if (rateBytesPerSecond < 1024 * 1024) {
      return '${(rateBytesPerSecond / 1024).toStringAsFixed(1)} KB/s';
    } else if (rateBytesPerSecond < 1024 * 1024 * 1024) {
      return '${(rateBytesPerSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    } else {
      return '${(rateBytesPerSecond / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB/s';
    }
  }

  /// Formatted bytes progress (e.g. "12.3 MB / 45.6 MB").
  String get formattedBytes {
    String formatBytes(int b) {
      if (b < 1024) return '$b B';
      if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
      if (b < 1024 * 1024 * 1024) {
        return '${(b / (1024 * 1024)).toStringAsFixed(2)} MB';
      }
      return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
    }

    if (totalBytes > 0) {
      return '${formatBytes(completedBytes)} / ${formatBytes(totalBytes)}';
    }
    return formatBytes(completedBytes);
  }

  /// Compact bytes progress string (e.g. "5.40 GB/8.80 GB").
  String get formattedCompactBytes {
    if (totalBytes > 0) {
      return '${formatMemoryBytes(completedBytes)}/${formatMemoryBytes(totalBytes)}';
    }
    if (completedBytes > 0) {
      return formatMemoryBytes(completedBytes);
    }
    return '';
  }

  /// Formatted chunk and deduplication summary (e.g. "45.2k/68.1k (-312.4 MB)").
  String get formattedChunks {
    if (totalChunks <= 0) return '';
    final counts =
        '${formatCompactCount(uniqueChunks)}/${formatCompactCount(totalChunks)}';
    if (dedupedBytes > 0) {
      return '$counts (-${formatMemoryBytes(dedupedBytes)})';
    }
    return counts;
  }

  ProgressState copyWith({
    String? phase,
    String? detail,
    int? completed,
    int? total,
    int? completedBytes,
    int? totalBytes,
    Duration? elapsed,
    double? rateBytesPerSecond,
    bool? isIndeterminate,
    bool? isComplete,
    bool? hasError,
    String? errorMessage,
    Map<int, String>? workerStatuses,
    int? currentRss,
    int? maxRss,
    int? totalChunks,
    int? uniqueChunks,
    int? dedupedBytes,
  }) {
    return ProgressState(
      phase: phase ?? this.phase,
      detail: detail ?? this.detail,
      completed: completed ?? this.completed,
      total: total ?? this.total,
      completedBytes: completedBytes ?? this.completedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      elapsed: elapsed ?? this.elapsed,
      rateBytesPerSecond: rateBytesPerSecond ?? this.rateBytesPerSecond,
      isIndeterminate: isIndeterminate ?? this.isIndeterminate,
      isComplete: isComplete ?? this.isComplete,
      hasError: hasError ?? this.hasError,
      errorMessage: errorMessage ?? this.errorMessage,
      workerStatuses: workerStatuses ?? this.workerStatuses,
      currentRss: currentRss ?? this.currentRss,
      maxRss: maxRss ?? this.maxRss,
      totalChunks: totalChunks ?? this.totalChunks,
      uniqueChunks: uniqueChunks ?? this.uniqueChunks,
      dedupedBytes: dedupedBytes ?? this.dedupedBytes,
    );
  }

  @override
  String toString() {
    final rssStr = maxRss > 0
        ? ', rss: $formattedCurrentRss (peak: $formattedMaxRss)'
        : '';
    final chunkStr = totalChunks > 0 ? ', chunks: $formattedChunks' : '';
    return 'ProgressState(phase: $phase, progress: ${(effectivePercentage).toStringAsFixed(1)}% ($completed/$total), bytes: $formattedBytes, rate: $formattedRate, elapsed: $formattedElapsed$chunkStr$rssStr, detail: $detail)';
  }
}

/// Abstract View interface for rendering progress updates.
abstract class ProgressView {
  /// Render state changes.
  void render(ProgressState state);

  /// Emit an informational log line.
  void log(String message);

  /// Signal completion with an optional summary message.
  void complete([String? summary]);

  /// Signal an error / failure.
  void error(String message);

  /// Dispose resources.
  void dispose();

  /// Creates a [ProgressView] automatically detecting TTY vs non-interactive logging.
  factory ProgressView.detect({
    bool? forceInteractive,
    IOSink? outSink,
    IOSink? errSink,
  }) {
    bool isTty = false;
    if (forceInteractive != null) {
      isTty = forceInteractive;
    } else {
      try {
        isTty = stdout.hasTerminal;
      } catch (_) {
        isTty = false;
      }
    }
    if (isTty) {
      return TtyProgressView(outSink: outSink, errSink: errSink);
    } else {
      return LogProgressView(outSink: outSink, errSink: errSink);
    }
  }
}

/// Interactive terminal progress view utilizing ANSI codes for in-place updates.
final class TtyProgressView implements ProgressView {
  final IOSink? outSink;
  final IOSink? errSink;
  final int? terminalWidthOverride;
  final bool hideCursor;

  bool _cursorHidden = false;
  bool _lastPhaseCompleted = false;
  bool _disposed = false;

  static const List<String> _spinnerFrames = [
    '⠋',
    '⠙',
    '⠹',
    '⠸',
    '⠼',
    '⠴',
    '⠦',
    '⠧',
    '⠇',
    '⠏',
  ];

  TtyProgressView({
    this.outSink,
    this.errSink,
    this.terminalWidthOverride,
    this.hideCursor = true,
  });

  IOSink get _out => outSink ?? stdout;
  IOSink get _err => errSink ?? stderr;

  int get _terminalColumns {
    if (terminalWidthOverride != null) return terminalWidthOverride!;
    if (outSink == null) {
      try {
        if (stdout.hasTerminal) {
          return stdout.terminalColumns;
        }
      } catch (_) {}
      final envCols = int.tryParse(Platform.environment['COLUMNS'] ?? '');
      if (envCols != null && envCols > 0) return envCols;
      return 120;
    }
    return 80;
  }

  void _ensureCursorHidden() {
    if (hideCursor && !_cursorHidden) {
      _out.write('\x1B[?25l');
      _cursorHidden = true;
    }
  }

  void _restoreCursor() {
    if (_cursorHidden) {
      _out.write('\x1B[?25h');
      _cursorHidden = false;
    }
  }

  @override
  void render(ProgressState state) {
    if (_disposed) return;
    _ensureCursorHidden();

    if (state.isComplete) {
      _renderPhaseComplete(state);
      return;
    }

    _lastPhaseCompleted = false;
    final spinnerIndex =
        (clock.now().millisecondsSinceEpoch ~/ 80) % _spinnerFrames.length;
    final spinner = _spinnerFrames[spinnerIndex];
    final maxCols = (_terminalColumns > 0 ? _terminalColumns : 80).clamp(
      20,
      240,
    );

    final prefix = _formatPrefix(state.phase, maxCols, spinner);
    final stats = _formatStatsBar(state, maxCols, prefixLen: prefix.length);
    final fullLine = _truncateLineToFit(
      prefix,
      stats,
      state.detail.trim(),
      maxCols,
    );
    _out.write('\r\x1B[2K$fullLine');
  }

  void _renderPhaseComplete(ProgressState state) {
    if (_lastPhaseCompleted) return;
    _lastPhaseCompleted = true;
    _out.write('\r\x1B[2K');
    if (state.hasError) {
      _err.writeln('❌ ${state.errorMessage ?? "Operation failed."}');
      return;
    }
    if (state.phase.isEmpty) return;

    final elapsedStr = '[${state.formattedElapsed}]';
    final stats = _formatCompletedStats(state, elapsedStr);
    final detail = state.detail.isNotEmpty ? ' • ${state.detail}' : '';
    _out.writeln('✅ [${state.phase}] Complete $stats$detail');
  }

  String _formatCompletedStats(ProgressState state, String elapsedStr) {
    final memPart = (state.maxRss > 0 || state.currentRss > 0)
        ? '[mem: ${state.maxRss > 0 ? state.formattedMaxRss : state.formattedCurrentRss}] '
        : '';
    if (state.total <= 0) return '$memPart$elapsedStr';
    final pct = '${state.effectivePercentage.toStringAsFixed(1)}%'.padLeft(6);
    final counts = '(${state.completed}/${state.total})';
    final rateStr = state.rateBytesPerSecond > 0
        ? '[${state.formattedRate}] '
        : '';
    final chunksStr = state.totalChunks > 0
        ? '[chunks: ${state.formattedChunks}] '
        : '';
    final bar = '█' * 16;
    return '[$bar] $pct $counts $rateStr$chunksStr$memPart$elapsedStr';
  }

  String _formatPrefix(String phase, int maxCols, String spinner) {
    if (maxCols < 35) return spinner;
    if (maxCols < 60) {
      final maxPhaseLen = (maxCols ~/ 3).clamp(6, 14);
      final compactPhase = phase.length > maxPhaseLen
          ? '${phase.substring(0, maxPhaseLen - 2)}..'
          : phase;
      return '$spinner [$compactPhase]';
    }
    return '$spinner [$phase]';
  }

  String _buildProgressBar(ProgressState state, int barWidth) {
    final rawFilled = (state.effectiveFraction * barWidth).round().clamp(
      0,
      barWidth,
    );
    final filled = (state.completed < state.total && rawFilled == barWidth)
        ? barWidth - 1
        : rawFilled;
    return '█' * filled + '░' * (barWidth - filled);
  }

  String _formatStatsBar(
    ProgressState state,
    int maxCols, {
    int prefixLen = 0,
  }) {
    final elapsedStr = '[${state.formattedElapsed}]';
    if (state.isIndeterminate) {
      if (state.currentRss > 0 && maxCols >= 80) {
        return '[mem: ${state.formattedCurrentRss}] $elapsedStr';
      }
      return elapsedStr;
    }

    final pct = '${state.effectivePercentage.toStringAsFixed(1)}%'.padLeft(6);
    final counts = '(${state.completed}/${state.total})';
    final rateStr = state.rateBytesPerSecond > 0
        ? '[${state.formattedRate}] '
        : '';

    if (maxCols >= 100) {
      final availCols = maxCols - prefixLen - 1;
      final bar16 = _buildProgressBar(state, 16);
      final bytesAndRateStr = (maxCols >= 115 && state.completedBytes > 0)
          ? (state.rateBytesPerSecond > 0
                ? '[${state.formattedCompactBytes} • ${state.formattedRate}] '
                : '[${state.formattedCompactBytes}] ')
          : rateStr;
      final chunksFullStr = state.totalChunks > 0
          ? '[chunks: ${state.formattedChunks}] '
          : '';
      final memStr = state.currentRss > 0
          ? '[mem: ${state.formattedCurrentRss}] '
          : '';
      final fullCandidate =
          '[$bar16] $pct $counts $bytesAndRateStr$chunksFullStr$memStr$elapsedStr';
      if (fullCandidate.length < availCols) {
        return fullCandidate;
      }

      final bar10 = _buildProgressBar(state, 10);
      final chunksCompactStr = state.totalChunks > 0
          ? '[${state.formattedChunks}] '
          : '';
      final mediumCandidate =
          '[$bar10] $pct $counts $bytesAndRateStr$chunksCompactStr$memStr$elapsedStr';
      if (mediumCandidate.length < availCols) {
        return mediumCandidate;
      }

      final compactCandidate =
          '[$bar10] $pct $counts $rateStr$chunksCompactStr$memStr$elapsedStr';
      if (compactCandidate.length < availCols) {
        return compactCandidate;
      }
      return '[$bar10] $pct $counts $rateStr$memStr$elapsedStr';
    }
    if (maxCols >= 70) {
      final bar = _buildProgressBar(state, 10);
      final ratePart = (maxCols >= 85 && rateStr.isNotEmpty) ? rateStr : '';
      return '[$bar] $pct $counts $ratePart$elapsedStr';
    }
    if (maxCols >= 45) return '$pct $counts $elapsedStr';
    if (maxCols < 28) return pct.trim();
    return '$pct $elapsedStr';
  }

  String _truncateLineToFit(
    String prefix,
    String stats,
    String detail,
    int maxCols,
  ) {
    final base = '$prefix $stats'.trim();
    if (detail.isEmpty || maxCols < 60) {
      return base.length >= maxCols ? base.substring(0, maxCols - 1) : base;
    }
    final withDetail = '$prefix $stats • $detail';
    if (withDetail.length < maxCols) return withDetail;

    final availableForDetail = maxCols - prefix.length - stats.length - 5;
    if (availableForDetail > 8) {
      final shortDetail =
          '...${detail.substring(detail.length - (availableForDetail - 3))}';
      return '$prefix $stats • $shortDetail';
    }
    return base.length >= maxCols ? base.substring(0, maxCols - 1) : base;
  }

  @override
  void log(String message) {
    _out.write('\r\x1B[2K');
    _out.writeln(message);
  }

  @override
  void complete([String? summary]) {
    _out.write('\r\x1B[2K');
    _restoreCursor();
    if (summary != null && summary.isNotEmpty) {
      _out.writeln(summary);
    }
  }

  @override
  void error(String message) {
    _out.write('\r\x1B[2K');
    _restoreCursor();
    _err.writeln('❌ $message');
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _restoreCursor();
  }
}

/// Non-interactive progress view with timestamped [mm:ss.S] logs for CI / piped streams.
final class LogProgressView implements ProgressView {
  final IOSink? outSink;
  final IOSink? errSink;
  final Duration throttleInterval;
  final Stopwatch _stopwatch = clock.stopwatch()..start();

  String? _lastPhase;
  DateTime _lastRenderTime = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastReportedPercentageBucket = -1;
  bool _lastPhaseCompleted = false;
  bool _disposed = false;

  LogProgressView({
    this.outSink,
    this.errSink,
    this.throttleInterval = const Duration(seconds: 2),
  });

  IOSink get _out => outSink ?? stdout;
  IOSink get _err => errSink ?? stderr;

  String _timestamp(Duration elapsed) =>
      '[${ProgressState.formatElapsedDuration(elapsed)}]';

  @override
  void render(ProgressState state) {
    if (_disposed) return;
    final now = clock.now();
    final ts = _timestamp(_stopwatch.elapsed);

    if (state.phase != _lastPhase && state.phase.isNotEmpty) {
      _renderPhaseStart(ts, state, now);
      return;
    }

    if (state.isComplete) {
      _renderPhaseCompletion(ts, state);
      return;
    }

    _lastPhaseCompleted = false;
    _renderPeriodicProgress(ts, state, now);
  }

  void _renderPhaseStart(String ts, ProgressState state, DateTime now) {
    _lastPhase = state.phase;
    _lastReportedPercentageBucket = -1;
    _lastPhaseCompleted = false;
    _lastRenderTime = now;
    if (state.isIndeterminate) {
      final suffix = state.detail.isNotEmpty ? '(${state.detail})' : '';
      _out.writeln('$ts 🚀 [${state.phase}] Starting... $suffix');
    } else {
      _out.writeln(
        '$ts 🚀 [${state.phase}] Starting (${state.total} items, ${state.formattedBytes})...',
      );
    }
  }

  void _renderPhaseCompletion(String ts, ProgressState state) {
    if (_lastPhaseCompleted) return;
    _lastPhaseCompleted = true;
    if (state.hasError) {
      _err.writeln(
        '$ts ❌ [${state.phase}] Failed: ${state.errorMessage ?? "Unknown error"}',
      );
    } else if (state.phase.isNotEmpty) {
      final chunksStr = state.totalChunks > 0
          ? ', chunks: ${state.formattedChunks}'
          : '';
      final memStr = (state.maxRss > 0 || state.currentRss > 0)
          ? ', mem: ${state.maxRss > 0 ? state.formattedMaxRss : state.formattedCurrentRss}'
          : '';
      _out.writeln(
        '$ts ✅ [${state.phase}] Complete (${state.completed}/${state.total} items, ${state.formattedBytes}$chunksStr$memStr) [${state.formattedElapsed}]',
      );
    }
  }

  void _renderPeriodicProgress(String ts, ProgressState state, DateTime now) {
    if (state.isIndeterminate) {
      if (now.difference(_lastRenderTime) >= throttleInterval) {
        _lastRenderTime = now;
        final suffix = state.detail.isNotEmpty ? '(${state.detail})' : '';
        _out.writeln('$ts ⏳ [${state.phase}] Working... $suffix');
      }
      return;
    }

    final currentBucket = state.effectivePercentage ~/ 10;
    if (!_shouldEmitMilestone(state, now, currentBucket)) return;

    _lastRenderTime = now;
    _lastReportedPercentageBucket = currentBucket;
    final bytesStr = state.completedBytes > 0
        ? ' [${state.formattedCompactBytes}]'
        : '';
    final rateStr = state.rateBytesPerSecond > 0
        ? ' - ${state.formattedRate}'
        : '';
    final chunksStr = state.totalChunks > 0
        ? ' [chunks: ${state.formattedChunks}]'
        : '';
    final memStr = state.currentRss > 0
        ? ' [mem: ${state.formattedCurrentRss}]'
        : '';
    _out.writeln(
      '$ts 📦 [${state.phase}] ${state.completed}/${state.total} (${state.effectivePercentage.toStringAsFixed(1)}%)$bytesStr$rateStr$chunksStr$memStr [${state.formattedElapsed}]',
    );
  }

  bool _shouldEmitMilestone(
    ProgressState state,
    DateTime now,
    int currentBucket,
  ) {
    final shouldLogMilestone =
        currentBucket > _lastReportedPercentageBucket && currentBucket > 0;
    final shouldLogTime = now.difference(_lastRenderTime) >= throttleInterval;
    final isFinalItem =
        state.completed >= state.total &&
        state.total > 0 &&
        _lastReportedPercentageBucket < 10;
    return shouldLogMilestone || shouldLogTime || isFinalItem;
  }

  @override
  void log(String message) {
    if (_disposed) return;
    final ts = _timestamp(_stopwatch.elapsed);
    _out.writeln('$ts $message');
  }

  @override
  void complete([String? summary]) {
    if (_disposed) return;
    final ts = _timestamp(_stopwatch.elapsed);
    if (summary != null && summary.isNotEmpty) {
      if (summary.contains('\n')) {
        _out.writeln(summary);
      } else {
        _out.writeln('$ts $summary');
      }
    }
  }

  @override
  void error(String message) {
    if (_disposed) return;
    final ts = _timestamp(_stopwatch.elapsed);
    _err.writeln('$ts ❌ $message');
  }

  @override
  void dispose() {
    _disposed = true;
  }
}

/// No-op progress view for testing or silent mode.
final class NoopProgressView implements ProgressView {
  const NoopProgressView();

  @override
  void render(ProgressState state) {}

  @override
  void log(String message) {}

  @override
  void complete([String? summary]) {}

  @override
  void error(String message) {}

  @override
  void dispose() {}
}
