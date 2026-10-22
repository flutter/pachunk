import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as dart_crypto;

import '../src/ffi/libdeflate_ffi.dart';
import '../src/ffi/zstd_ffi.dart';
import '../tri_path_dispatcher.dart';
import '../xxh3_128.dart';
import 'off_heap_arena.dart';
import 'progress_view_model.dart';
import 'schema.dart';

/// Handshake record sent to a worker isolate on startup: `(responsePort, workerId)`.
typedef WorkerInitMsg = (SendPort sendPort, int workerId);

/// Handshake record sent from a worker isolate when ready: `(workerId, commandPort)`.
typedef WorkerReadyMsg = (int workerId, SendPort sendPort);

/// LPT-scheduled work unit record across worker pools.
typedef WorkUnit = ({
  Object task,
  double weight,
  int fileIndex,
  int memberIndex,
});

/// Represents a chunk decompression job to be processed by a worker isolate.
class ChunkDecompressJob {
  final Uint8List compressedData;
  final Uint8List? dict;
  final String expectedHash;
  final int? offHeapAddress;
  final int? offHeapLength;
  final int? dictOffHeapAddress;
  final int? dictOffHeapLength;
  final bool returnOffHeap;

  int get payloadLength => (offHeapLength != null && offHeapLength! > 0)
      ? offHeapLength!
      : compressedData.length;

  ChunkDecompressJob({
    required this.compressedData,
    this.dict,
    required this.expectedHash,
    this.offHeapAddress,
    this.offHeapLength,
    this.dictOffHeapAddress,
    this.dictOffHeapLength,
    this.returnOffHeap = false,
  });

  /// Creates a chunk decompression job from an [OffHeapBuffer].
  factory ChunkDecompressJob.fromOffHeap({
    required OffHeapBuffer buffer,
    Uint8List? dict,
    OffHeapBuffer? dictBuffer,
    required String expectedHash,
    bool returnOffHeap = false,
  }) {
    return ChunkDecompressJob(
      compressedData: Uint8List(0),
      dict: dictBuffer != null ? null : dict,
      expectedHash: expectedHash,
      offHeapAddress: buffer.address,
      offHeapLength: buffer.length,
      dictOffHeapAddress: dictBuffer?.address,
      dictOffHeapLength: dictBuffer?.length,
      returnOffHeap: returnOffHeap,
    );
  }
}

/// Represents the decompressed result.
class ChunkDecompressResult {
  final String hash;
  final Uint8List data;
  final OffHeapChunkRef? offHeapRef;
  final bool success;
  final String? error;

  int get byteLength => offHeapRef?.length ?? data.length;

  ChunkDecompressResult({
    required this.hash,
    required this.data,
    this.offHeapRef,
    required this.success,
    this.error,
  });
}

/// Represents a chunk compression job to be processed by a worker isolate.
class ChunkCompressJob {
  final Uint8List hashBlob;
  final Uint8List rawData;
  final Uint8List? dict;
  final int level;
  final bool isDictChunk;
  final int? offHeapAddress;
  final int? offHeapLength;
  final int? dictOffHeapAddress;
  final int? dictOffHeapLength;
  final String? casFilePath;
  final int? rawSize;

  static int _resolveEffectiveLength(
    int? offHeapLength,
    int? rawSize,
    Uint8List rawData,
  ) {
    if (offHeapLength != null && offHeapLength > 0) return offHeapLength;
    if (rawSize != null && rawSize > 0) return rawSize;
    return rawData.length;
  }

  int get payloadLength =>
      _resolveEffectiveLength(offHeapLength, rawSize, rawData);

  ChunkCompressJob({
    required this.hashBlob,
    required this.rawData,
    this.dict,
    int? level,
    this.isDictChunk = false,
    this.offHeapAddress,
    this.offHeapLength,
    this.dictOffHeapAddress,
    this.dictOffHeapLength,
    this.casFilePath,
    this.rawSize,
  }) : level =
           level ??
           (_resolveEffectiveLength(offHeapLength, rawSize, rawData) >
                   50 * 1024 * 1024
               ? 9
               : 15);

  /// Creates a chunk compression job from an [OffHeapBuffer] without deep-copying
  /// the native payload across [SendPort].
  factory ChunkCompressJob.fromOffHeap({
    required Uint8List hashBlob,
    required OffHeapBuffer buffer,
    Uint8List? dict,
    OffHeapBuffer? dictBuffer,
    int? level,
    bool isDictChunk = false,
  }) {
    return ChunkCompressJob(
      hashBlob: hashBlob,
      rawData: Uint8List(0),
      dict: dictBuffer != null ? null : dict,
      level: level,
      isDictChunk: isDictChunk,
      offHeapAddress: buffer.address,
      offHeapLength: buffer.length,
      dictOffHeapAddress: dictBuffer?.address,
      dictOffHeapLength: dictBuffer?.length,
    );
  }
}

/// Represents the compressed chunk result.
class ChunkCompressResult {
  final Uint8List hashBlob;
  final Uint8List compressedData;

  ChunkCompressResult({required this.hashBlob, required this.compressedData});
}

typedef _BatchResultMsg<TResult> = ({
  int workerId,
  int batchId,
  List<TResult> results,
  String? error,
  String? stackTrace,
});

typedef _DecompressBatchMsg = (int batchId, List<ChunkDecompressJob> jobs);
typedef _CompressBatchMsg = (int batchId, List<ChunkCompressJob> jobs);

/// Multi-isolate worker pool for parallel chunk compression/decompression
/// and shared isolate lifecycle management across CPU cores.
class WorkerPool {
  static const Duration defaultWorkerExitTimeout = Duration(seconds: 5);
  static const Duration gracefulShutdownTimeout = Duration(milliseconds: 250);

  final int concurrency;
  final Duration workerExitTimeout;

  WorkerPool({
    int? concurrency,
    this.workerExitTimeout = defaultWorkerExitTimeout,
  }) : concurrency = (concurrency != null && concurrency > 0)
           ? concurrency
           : (Platform.numberOfProcessors > 0
                 ? Platform.numberOfProcessors
                 : 4);

  static void registerIsolateExit(
    ReceivePort exitPort,
    List<ReceivePort> exitPorts,
    List<Future<void>> exitFutures, {
    void Function()? onExit,
  }) {
    exitPorts.add(exitPort);
    final exitCompleter = Completer<void>();
    void handleExit() {
      if (!exitCompleter.isCompleted) {
        exitCompleter.complete();
        if (onExit != null) {
          Timer.run(onExit);
        }
      }
    }

    exitPort.listen((_) {
      handleExit();
      exitPort.close();
    }, onDone: handleExit);
    exitFutures.add(exitCompleter.future);
  }

  /// Waits for all [exitFutures] to complete up to [timeout] (defaults to [workerExitTimeout]).
  /// Returns `true` if all worker isolates exited cleanly, or `false` on timeout.
  Future<bool> awaitWorkerIsolatesExit(
    List<Future<Object?>> exitFutures,
    List<ReceivePort> exitPorts, {
    Duration? timeout,
  }) async {
    var allExited = true;
    try {
      if (exitFutures.isNotEmpty) {
        await Future.wait(exitFutures).timeout(
          timeout ?? workerExitTimeout,
          onTimeout: () {
            allExited = false;
            return const [];
          },
        );
      }
    } catch (_) {
      allExited = false;
    } finally {
      for (final port in exitPorts) {
        port.close();
      }
    }
    return allExited;
  }

  Future<SendPort> _spawnSingleWorker({
    required int workerId,
    required int numWorkers,
    required void Function(WorkerInitMsg) entryPoint,
    required ReceivePort responsePort,
    required Stream<dynamic> responseStream,
    required List<Isolate> isolates,
    required List<ReceivePort> exitPorts,
    required List<Future<void>> exitFutures,
    required List<StreamSubscription<dynamic>> activeSubscriptions,
    void Function(int workerId)? onWorkerExited,
    ProgressViewModel? progress,
    String? workerKindLabel,
  }) async {
    if (workerKindLabel != null) {
      progress?.update(
        detail:
            'Spawning $numWorkers $workerKindLabel workers (${workerId + 1}/$numWorkers)...',
      );
    }
    final initCompleter = Completer<SendPort>();
    late final StreamSubscription<dynamic> sub;
    sub = responseStream.listen((msg) {
      if (msg is WorkerReadyMsg && msg.$1 == workerId) {
        sub.cancel();
        if (!initCompleter.isCompleted) {
          initCompleter.complete(msg.$2);
        }
      } else if (msg is List && msg.length >= 2) {
        sub.cancel();
        if (!initCompleter.isCompleted) {
          initCompleter.completeError(
            StateError('Isolate spawn failed: ${msg[0]}\n${msg[1]}'),
          );
        }
      }
    });
    activeSubscriptions.add(sub);

    final exitPort = ReceivePort();
    registerIsolateExit(
      exitPort,
      exitPorts,
      exitFutures,
      onExit: () {
        if (!initCompleter.isCompleted) {
          sub.cancel();
          initCompleter.completeError(
            StateError(
              'Worker isolate $workerId exited unexpectedly before initialization completed',
            ),
          );
        }
        onWorkerExited?.call(workerId);
      },
    );
    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        entryPoint,
        (responsePort.sendPort, workerId),
        onError: responsePort.sendPort,
        onExit: exitPort.sendPort,
      );
    } catch (_) {
      exitPort.close();
      rethrow;
    }
    isolates.add(isolate);
    return initCompleter.future;
  }

  /// Spawns [numWorkers] isolates concurrently using [Future.wait] while preserving
  /// the per-worker `(workerId, SendPort)` [WorkerReadyMsg] handshake order.
  Future<void> spawnWorkers({
    required int numWorkers,
    required void Function(WorkerInitMsg) entryPoint,
    required ReceivePort responsePort,
    required Stream<dynamic> responseStream,
    required List<SendPort> workerSendPorts,
    required List<Isolate> isolates,
    required List<ReceivePort> exitPorts,
    required List<Future<void>> exitFutures,
    required List<StreamSubscription<dynamic>> activeSubscriptions,
    void Function(int workerId)? onWorkerExited,
    ProgressViewModel? progress,
    String? workerKindLabel,
  }) async {
    final orderedPorts = List<SendPort?>.filled(numWorkers, null);
    try {
      await Future.wait(
        List.generate(numWorkers, (i) async {
          orderedPorts[i] = await _spawnSingleWorker(
            workerId: i,
            numWorkers: numWorkers,
            entryPoint: entryPoint,
            responsePort: responsePort,
            responseStream: responseStream,
            isolates: isolates,
            exitPorts: exitPorts,
            exitFutures: exitFutures,
            activeSubscriptions: activeSubscriptions,
            onWorkerExited: onWorkerExited,
            progress: progress,
            workerKindLabel: workerKindLabel,
          );
        }),
      );
    } finally {
      for (final port in orderedPorts) {
        if (port != null) {
          workerSendPorts.add(port);
        }
      }
    }
  }

  /// Gracefully shuts down a worker pool by sending `null` to all [workerSendPorts],
  /// waiting up to [gracePeriod] (`250ms`) for workers to free native FFI contexts
  /// and exit, and only calling [Isolate.kill] + [awaitWorkerIsolatesExit] if any
  /// workers are still running. Returns `true` if all workers exited before return.
  Future<bool> shutdownWorkerPool({
    required List<SendPort> workerSendPorts,
    required List<Isolate> isolates,
    required List<Future<void>> exitFutures,
    required List<ReceivePort> exitPorts,
    required List<StreamSubscription<dynamic>> activeSubscriptions,
    required ReceivePort responsePort,
    Duration gracePeriod = gracefulShutdownTimeout,
  }) async {
    for (final sendPort in workerSendPorts) {
      try {
        sendPort.send(null);
      } catch (_) {}
    }

    var exitedGracefully = true;
    if (exitFutures.isNotEmpty) {
      try {
        await Future.wait(exitFutures).timeout(
          gracePeriod,
          onTimeout: () {
            exitedGracefully = false;
            return const [];
          },
        );
      } catch (_) {
        exitedGracefully = false;
      }
    }

    final bool allExited;
    if (exitedGracefully) {
      for (final port in exitPorts) {
        port.close();
      }
      allExited = true;
    } else {
      for (final iso in isolates) {
        iso.kill(priority: Isolate.immediate);
      }
      allExited = await awaitWorkerIsolatesExit(exitFutures, exitPorts);
    }

    for (final sub in activeSubscriptions) {
      await sub.cancel();
    }
    responsePort.close();
    return allExited;
  }

  /// Computes the estimated processing weight for an archive member entry using:
  /// W_entry = EntrySize * (1.5 if binary (.so, .dll, .dex, .dylib, .exe, .mach-o) else 1.0)
  static double computeArchiveMemberWeight(String memberName, int size) {
    final lower = memberName.toLowerCase();
    double multiplier = 1.0;
    if (lower.endsWith('.so') ||
        lower.endsWith('.dll') ||
        lower.endsWith('.dex') ||
        lower.endsWith('.dylib') ||
        lower.endsWith('.exe') ||
        lower.endsWith('.mach-o')) {
      multiplier = 1.5;
    }
    return size * multiplier;
  }

  static String computeSha256(Uint8List bytes) {
    return 'sha256:${dart_crypto.sha256.convert(bytes).toString()}';
  }

  static int _computeBatchSize(int totalJobs, int concurrency) {
    const maxBatchSize = 250;
    if (totalJobs < concurrency * maxBatchSize) {
      return (totalJobs / (concurrency * 2)).ceil().clamp(1, maxBatchSize);
    }
    return maxBatchSize;
  }

  static ({List<List<T>> batches, List<int> batchBytes}) _partitionIntoBatches<
    T
  >(List<T> jobs, int batchSize, int Function(T job) byteLengthOf) {
    final totalJobs = jobs.length;
    final batches = <List<T>>[];
    final batchBytes = <int>[];
    for (int i = 0; i < totalJobs; i += batchSize) {
      final end = (i + batchSize < totalJobs) ? i + batchSize : totalJobs;
      final sub = jobs.sublist(i, end);
      batches.add(sub);
      var bytes = 0;
      for (int j = 0; j < sub.length; j++) {
        bytes += byteLengthOf(sub[j]);
      }
      batchBytes.add(bytes);
    }
    return (batches: batches, batchBytes: batchBytes);
  }

  static void _freeDecompressResults(Iterable<ChunkDecompressResult> results) {
    for (final r in results) {
      r.offHeapRef?.free();
    }
  }

  static List<ChunkDecompressResult> _decompressSequential(
    List<ChunkDecompressJob> jobs, {
    ProgressViewModel? progress,
    void Function(int completed, int total)? onProgress,
  }) {
    final results = <ChunkDecompressResult>[];
    var succeeded = false;
    try {
      for (int i = 0; i < jobs.length; i++) {
        results.add(_processDecompressJob(jobs[i]));
        onProgress?.call(i + 1, jobs.length);
        progress?.incrementItems(1, jobs[i].payloadLength);
      }
      succeeded = true;
    } finally {
      if (!succeeded) {
        _freeDecompressResults(results);
      }
      _cachedOffHeapDictAddress = null;
      _cachedOffHeapDictLength = null;
      _cachedOffHeapDictView = null;
    }
    return results;
  }

  void _handleBatchWorkerMessage<TJob, TResult>({
    required Object? msg,
    required Completer<void> completer,
    required bool Function() isShuttingDown,
    required List<List<TResult>?> batchResults,
    required List<int> batchBytes,
    required void Function(int count) addCompletedCount,
    required int Function() getCompletedCount,
    required int totalJobs,
    required int numWorkers,
    required String progressVerb,
    required void Function(int workerId) dispatchNextBatch,
    void Function(Iterable<TResult> results)? onDiscardResults,
    ProgressViewModel? progress,
    void Function(int completed, int total)? onProgress,
  }) {
    if (msg is List && msg.length >= 2) {
      if (!completer.isCompleted) {
        completer.completeError(
          StateError('Uncaught isolate error: ${msg[0]}\n${msg[1]}'),
        );
      }
      return;
    }
    if (msg is! _BatchResultMsg<TResult>) return;

    if (isShuttingDown() || completer.isCompleted || msg.error != null) {
      onDiscardResults?.call(msg.results);
      if (msg.error != null && !completer.isCompleted) {
        completer.completeError(
          StateError(
            'Worker ${msg.workerId} failed: ${msg.error}\n${msg.stackTrace ?? ""}',
          ),
        );
      }
      return;
    }

    batchResults[msg.batchId] = msg.results;
    final batchLen = msg.results.length;
    addCompletedCount(batchLen);
    final completedCount = getCompletedCount();
    onProgress?.call(completedCount, totalJobs);
    progress?.incrementItems(
      batchLen,
      batchBytes[msg.batchId],
      progress.isRenderDue
          ? '$progressVerb across $numWorkers workers ($completedCount/$totalJobs chunks)'
          : null,
    );

    dispatchNextBatch(msg.workerId);
    if (completedCount == totalJobs && !completer.isCompleted) {
      completer.complete();
    }
  }

  static void _discardUnfinishedBatches<TResult>(
    List<List<TResult>?> batchResults,
    void Function(Iterable<TResult> results)? onDiscardResults,
  ) {
    if (onDiscardResults == null) return;
    for (final batch in batchResults) {
      if (batch != null) {
        onDiscardResults(batch);
      }
    }
  }

  Future<List<TResult>> _runBatchWorkerPool<TJob, TResult>({
    required List<TJob> jobs,
    required int Function(TJob job) byteLengthOf,
    required void Function(WorkerInitMsg) entryPoint,
    required String workerKindLabel,
    required String progressVerb,
    void Function(Iterable<TResult> results)? onDiscardResults,
    void Function(bool allExited)? onShutdownComplete,
    ProgressViewModel? progress,
    void Function(int completed, int total)? onProgress,
  }) async {
    final batchSize = _computeBatchSize(jobs.length, concurrency);
    final (:batches, :batchBytes) = _partitionIntoBatches(
      jobs,
      batchSize,
      byteLengthOf,
    );
    final totalJobs = jobs.length;
    final totalBatches = batches.length;
    final numWorkers = concurrency.clamp(1, totalBatches);

    final responsePort = ReceivePort();
    final responseStream = responsePort.asBroadcastStream();
    final workerSendPorts = <SendPort>[];
    final isolates = <Isolate>[];
    final exitPorts = <ReceivePort>[];
    final exitFutures = <Future<void>>[];
    final activeSubscriptions = <StreamSubscription<dynamic>>[];

    final completer = Completer<void>();
    final batchResults = List<List<TResult>?>.filled(totalBatches, null);
    final retiredWorkers = <int>{};
    var nextBatchIdx = 0;
    var completedCount = 0;
    var shuttingDown = false;
    var succeeded = false;

    void dispatchNextBatch(int workerId) {
      if (nextBatchIdx < totalBatches) {
        workerSendPorts[workerId].send((nextBatchIdx, batches[nextBatchIdx++]));
      } else {
        retiredWorkers.add(workerId);
        workerSendPorts[workerId].send(null);
      }
    }

    try {
      await spawnWorkers(
        numWorkers: numWorkers,
        entryPoint: entryPoint,
        responsePort: responsePort,
        responseStream: responseStream,
        workerSendPorts: workerSendPorts,
        isolates: isolates,
        exitPorts: exitPorts,
        exitFutures: exitFutures,
        activeSubscriptions: activeSubscriptions,
        onWorkerExited: (workerId) {
          if (!shuttingDown &&
              !completer.isCompleted &&
              !retiredWorkers.contains(workerId)) {
            completer.completeError(
              StateError(
                'Worker isolate $workerId terminated unexpectedly during $workerKindLabel',
              ),
            );
          }
        },
        progress: progress,
        workerKindLabel: workerKindLabel,
      );

      final resultSub = responseStream.listen((msg) {
        try {
          _handleBatchWorkerMessage<TJob, TResult>(
            msg: msg,
            completer: completer,
            isShuttingDown: () => shuttingDown,
            batchResults: batchResults,
            batchBytes: batchBytes,
            addCompletedCount: (c) => completedCount += c,
            getCompletedCount: () => completedCount,
            totalJobs: totalJobs,
            numWorkers: numWorkers,
            progressVerb: progressVerb,
            dispatchNextBatch: dispatchNextBatch,
            onDiscardResults: onDiscardResults,
            progress: progress,
            onProgress: onProgress,
          );
        } catch (e, st) {
          if (!completer.isCompleted) {
            completer.completeError(e, st);
          }
        }
      });
      activeSubscriptions.add(resultSub);

      for (int i = 0; i < numWorkers; i++) {
        dispatchNextBatch(i);
      }

      await completer.future;
      succeeded = true;
    } finally {
      shuttingDown = true;
      final allExited = await shutdownWorkerPool(
        workerSendPorts: workerSendPorts,
        isolates: isolates,
        exitFutures: exitFutures,
        exitPorts: exitPorts,
        activeSubscriptions: activeSubscriptions,
        responsePort: responsePort,
      );
      onShutdownComplete?.call(allExited);
      if (!succeeded && allExited) {
        _discardUnfinishedBatches(batchResults, onDiscardResults);
      }
    }

    return [for (final batch in batchResults) ...?batch];
  }

  /// Decompresses [jobs] in parallel using persistent multi-isolate workers with dynamic batching.
  Future<List<ChunkDecompressResult>> decompressChunksParallel(
    List<ChunkDecompressJob> jobs, {
    ProgressViewModel? progress,
    void Function(int completed, int total)? onProgress,
  }) async {
    if (jobs.isEmpty) return [];

    var totalCompressedBytes = 0;
    for (int i = 0; i < jobs.length; i++) {
      totalCompressedBytes += jobs[i].payloadLength;
    }

    if (concurrency <= 1 ||
        (jobs.length <= 4 && totalCompressedBytes <= 64 * 1024)) {
      return _decompressSequential(
        jobs,
        progress: progress,
        onProgress: onProgress,
      );
    }

    return _runBatchWorkerPool<ChunkDecompressJob, ChunkDecompressResult>(
      jobs: jobs,
      byteLengthOf: (j) => j.payloadLength,
      entryPoint: _decompressWorkerEntryPoint,
      workerKindLabel: 'decompression',
      progressVerb: 'Decompressing',
      onDiscardResults: _freeDecompressResults,
      progress: progress,
      onProgress: onProgress,
    );
  }

  /// Creates a persistent multi-isolate decompression session that reuses
  /// worker isolates across streaming chunk batches (such as HTTP Range
  /// responses) instead of spawning and tearing down isolates per batch.
  DecompressSession createDecompressSession({int? maxWorkers}) =>
      DecompressSession._(this, maxWorkers: maxWorkers);

  static (List<ChunkCompressJob>, List<OffHeapBuffer>) _pinCompressJobDicts(
    List<ChunkCompressJob> jobs,
  ) {
    Map<Uint8List, OffHeapBuffer>? pinnedDicts;
    List<ChunkCompressJob>? rewritten;
    try {
      for (var i = 0; i < jobs.length; i++) {
        final job = jobs[i];
        final dict = job.dict;
        final hasOffHeapDict =
            job.dictOffHeapAddress != null &&
            job.dictOffHeapAddress != 0 &&
            job.dictOffHeapLength != null &&
            job.dictOffHeapLength! > 0;
        if (job.isDictChunk || hasOffHeapDict || dict == null || dict.isEmpty) {
          continue;
        }
        pinnedDicts ??= Map<Uint8List, OffHeapBuffer>.identity();
        rewritten ??= List<ChunkCompressJob>.of(jobs, growable: false);
        final buf = pinnedDicts.putIfAbsent(
          dict,
          () => OffHeapBuffer.fromBytes(dict, zeroMemory: false),
        );
        rewritten[i] = ChunkCompressJob(
          hashBlob: job.hashBlob,
          rawData: job.rawData,
          dict: null,
          level: job.level,
          isDictChunk: job.isDictChunk,
          offHeapAddress: job.offHeapAddress,
          offHeapLength: job.offHeapLength,
          dictOffHeapAddress: buf.address,
          dictOffHeapLength: buf.length,
          casFilePath: job.casFilePath,
          rawSize: job.rawSize,
        );
      }
      return (
        rewritten ?? jobs,
        pinnedDicts != null ? pinnedDicts.values.toList() : const [],
      );
    } catch (_) {
      if (pinnedDicts != null) {
        for (final buf in pinnedDicts.values) {
          buf.free();
        }
      }
      rethrow;
    }
  }

  /// Compresses [jobs] in parallel using persistent multi-isolate workers with dynamic batching.
  Future<List<ChunkCompressResult>> compressChunksParallel(
    List<ChunkCompressJob> jobs, {
    ProgressViewModel? progress,
    void Function(int completed, int total)? onProgress,
  }) async {
    if (jobs.isEmpty) return [];

    if (concurrency <= 1 || jobs.length <= 4) {
      final results = <ChunkCompressResult>[];
      try {
        for (int i = 0; i < jobs.length; i++) {
          results.add(_processCompressJob(jobs[i]));
          onProgress?.call(i + 1, jobs.length);
          progress?.incrementItems(1, jobs[i].payloadLength);
        }
      } finally {
        _cachedOffHeapDictAddress = null;
        _cachedOffHeapDictLength = null;
        _cachedOffHeapDictView = null;
      }
      return results;
    }

    final (effectiveJobs, pinnedDictBuffers) = _pinCompressJobDicts(jobs);
    var safeToFreeDicts = true;
    try {
      return await _runBatchWorkerPool<ChunkCompressJob, ChunkCompressResult>(
        jobs: effectiveJobs,
        byteLengthOf: (j) => j.payloadLength,
        entryPoint: _compressWorkerEntryPoint,
        workerKindLabel: 'compression',
        progressVerb: 'Compressing',
        onShutdownComplete: (allExited) {
          safeToFreeDicts = allExited;
        },
        progress: progress,
        onProgress: onProgress,
      );
    } finally {
      if (safeToFreeDicts) {
        for (final buf in pinnedDictBuffers) {
          buf.free();
        }
      }
    }
  }

  static int? _cachedOffHeapDictAddress;
  static int? _cachedOffHeapDictLength;
  static Uint8List? _cachedOffHeapDictView;

  static Uint8List? _resolveDictBytes(
    Uint8List? dict,
    int? dictOffHeapAddress,
    int? dictOffHeapLength,
  ) {
    final hasDictOffHeap =
        dictOffHeapAddress != null &&
        dictOffHeapAddress != 0 &&
        dictOffHeapLength != null &&
        dictOffHeapLength > 0;
    if (!hasDictOffHeap) return dict;

    if (_cachedOffHeapDictAddress == dictOffHeapAddress &&
        _cachedOffHeapDictLength == dictOffHeapLength &&
        _cachedOffHeapDictView != null) {
      return _cachedOffHeapDictView;
    }
    _cachedOffHeapDictAddress = dictOffHeapAddress;
    _cachedOffHeapDictLength = dictOffHeapLength;
    _cachedOffHeapDictView = Pointer<Uint8>.fromAddress(dictOffHeapAddress)
        .asTypedList(dictOffHeapLength);
    return _cachedOffHeapDictView;
  }

  static void _clearCachedOffHeapDictView() {
    _cachedOffHeapDictAddress = null;
    _cachedOffHeapDictLength = null;
    _cachedOffHeapDictView = null;
  }

  static Uint8List? _resolveEffectiveDict(ChunkDecompressJob job) =>
      _resolveDictBytes(
        job.dict,
        job.dictOffHeapAddress,
        job.dictOffHeapLength,
      );

  static Uint8List? _resolveCompressDict(ChunkCompressJob job) =>
      _resolveDictBytes(
        job.dict,
        job.dictOffHeapAddress,
        job.dictOffHeapLength,
      );

  static String _computeExpectedDigest(
    Uint8List bytes, {
    required bool isSha256Expected,
  }) {
    if (isSha256Expected) {
      return cleanHashPrefix(computeSha256(bytes)).toLowerCase();
    }
    return xxh3_128(bytes).toHex().toLowerCase();
  }

  static bool _hasZstdFrameMagic(Uint8List bytes) {
    return bytes.length >= 4 &&
        bytes[0] == 0x28 &&
        bytes[1] == 0xB5 &&
        bytes[2] == 0x2F &&
        bytes[3] == 0xFD;
  }

  static ChunkDecompressResult _wrapDecompressSuccess(
    ChunkDecompressJob job,
    Uint8List rawBytes,
  ) {
    if (job.returnOffHeap) {
      final buf = OffHeapBuffer.fromBytes(rawBytes, zeroMemory: false);
      return ChunkDecompressResult(
        hash: job.expectedHash,
        data: Uint8List(0),
        offHeapRef: OffHeapChunkRef(buf.address, buf.length),
        success: true,
      );
    }
    return ChunkDecompressResult(
      hash: job.expectedHash,
      data: rawBytes,
      success: true,
    );
  }

  static ChunkDecompressResult _wrapPrecompressedPayload(
    ChunkDecompressJob job,
    Uint8List compressedBytes, {
    required bool hasOffHeap,
  }) {
    if (job.returnOffHeap) {
      return _wrapDecompressSuccess(job, compressedBytes);
    }
    final isSubView =
        compressedBytes.offsetInBytes != 0 ||
        compressedBytes.lengthInBytes != compressedBytes.buffer.lengthInBytes;
    final isolatedBytes = (hasOffHeap || isSubView)
        ? Uint8List.fromList(compressedBytes)
        : compressedBytes;
    return ChunkDecompressResult(
      hash: job.expectedHash,
      data: isolatedBytes,
      success: true,
    );
  }

  static ({ChunkDecompressResult? result, String digest})
  _tryDecompressToOffHeap(
    ChunkDecompressJob job,
    Uint8List compressedBytes, {
    required bool hasOffHeap,
    required Uint8List? dict,
    required String expectedCleanHash,
    required bool isSha256Expected,
  }) {
    final res = TriPathDispatcher.decompressZstdToOffHeap(
      compressedBytes,
      srcAddress: hasOffHeap ? job.offHeapAddress : null,
      srcLength: hasOffHeap ? job.offHeapLength : null,
      dict: dict,
    );
    final view = (res.length > 0 && res.address != 0)
        ? Pointer<Uint8>.fromAddress(res.address).asTypedList(res.length)
        : Uint8List(0);
    final digest = _computeExpectedDigest(
      view,
      isSha256Expected: isSha256Expected,
    );
    if (digest == expectedCleanHash) {
      return (
        result: ChunkDecompressResult(
          hash: job.expectedHash,
          data: Uint8List(0),
          offHeapRef: OffHeapChunkRef(res.address, res.length),
          success: true,
        ),
        digest: digest,
      );
    }
    if (res.address != 0) {
      OffHeapBuffer.freeAddress(res.address);
    }
    return (result: null, digest: digest);
  }

  static ChunkDecompressResult _decompressJobOffHeap(
    ChunkDecompressJob job,
    Uint8List compressedBytes, {
    required bool hasOffHeap,
    required Uint8List? effectiveDict,
    required String expectedCleanHash,
    required bool isSha256Expected,
    required bool hasZstdFrameMagic,
  }) {
    if (hasZstdFrameMagic &&
        _computeExpectedDigest(
              compressedBytes,
              isSha256Expected: isSha256Expected,
            ) ==
            expectedCleanHash) {
      return _wrapPrecompressedPayload(
        job,
        compressedBytes,
        hasOffHeap: hasOffHeap,
      );
    }

    String? mismatchDigest;
    Object? primaryError;
    try {
      final primary = _tryDecompressToOffHeap(
        job,
        compressedBytes,
        hasOffHeap: hasOffHeap,
        dict: effectiveDict,
        expectedCleanHash: expectedCleanHash,
        isSha256Expected: isSha256Expected,
      );
      if (primary.result != null) return primary.result!;
      mismatchDigest = primary.digest;
    } catch (e) {
      primaryError = e;
    }

    if (effectiveDict != null) {
      try {
        final fallback = _tryDecompressToOffHeap(
          job,
          compressedBytes,
          hasOffHeap: hasOffHeap,
          dict: null,
          expectedCleanHash: expectedCleanHash,
          isSha256Expected: isSha256Expected,
        );
        if (fallback.result != null) return fallback.result!;
      } catch (_) {}
    }

    return ChunkDecompressResult(
      hash: job.expectedHash,
      data: Uint8List(0),
      success: false,
      error: primaryError != null
          ? primaryError.toString()
          : 'Hash mismatch: expected ${job.expectedHash}, got $mismatchDigest',
    );
  }

  static ChunkDecompressResult _decompressJobDartHeap(
    ChunkDecompressJob job,
    Uint8List compressedBytes, {
    required bool hasOffHeap,
    required Uint8List? effectiveDict,
    required String expectedCleanHash,
    required bool isSha256Expected,
    required bool hasZstdFrameMagic,
  }) {
    if (hasZstdFrameMagic &&
        _computeExpectedDigest(
              compressedBytes,
              isSha256Expected: isSha256Expected,
            ) ==
            expectedCleanHash) {
      return _wrapPrecompressedPayload(
        job,
        compressedBytes,
        hasOffHeap: hasOffHeap,
      );
    }

    Uint8List? primaryRaw;
    String? mismatchDigest;
    Object? primaryError;
    try {
      final raw = TriPathDispatcher.decompressZstd(
        compressedBytes,
        dict: effectiveDict,
      );
      final digest = _computeExpectedDigest(
        raw,
        isSha256Expected: isSha256Expected,
      );
      if (digest == expectedCleanHash) {
        return _wrapDecompressSuccess(job, raw);
      }
      primaryRaw = raw;
      mismatchDigest = digest;
    } catch (e) {
      primaryError = e;
    }

    if (effectiveDict != null) {
      try {
        final fallback = TriPathDispatcher.decompressZstd(
          compressedBytes,
          dict: null,
        );
        if (_computeExpectedDigest(
              fallback,
              isSha256Expected: isSha256Expected,
            ) ==
            expectedCleanHash) {
          return _wrapDecompressSuccess(job, fallback);
        }
      } catch (_) {}
    }

    return ChunkDecompressResult(
      hash: job.expectedHash,
      data: primaryRaw ?? Uint8List(0),
      success: false,
      error: primaryError != null
          ? primaryError.toString()
          : 'Hash mismatch: expected ${job.expectedHash}, got $mismatchDigest',
    );
  }

  static ChunkDecompressResult _processDecompressJob(ChunkDecompressJob job) {
    final hasOffHeap =
        job.offHeapAddress != null &&
        job.offHeapAddress != 0 &&
        job.offHeapLength != null &&
        job.offHeapLength! > 0;
    final compressedBytes = hasOffHeap
        ? Pointer<Uint8>.fromAddress(job.offHeapAddress!)
              .asTypedList(job.offHeapLength!)
        : job.compressedData;
    final effectiveDict = _resolveEffectiveDict(job);

    final lowerExpected = job.expectedHash.toLowerCase();
    final expectedCleanHash = cleanHashPrefix(lowerExpected).toLowerCase();
    final isSha256Expected = lowerExpected.startsWith('sha256:');
    final hasZstdFrameMagic = _hasZstdFrameMagic(compressedBytes);

    if (!hasZstdFrameMagic &&
        _computeExpectedDigest(
              compressedBytes,
              isSha256Expected: isSha256Expected,
            ) ==
            expectedCleanHash) {
      return _wrapPrecompressedPayload(
        job,
        compressedBytes,
        hasOffHeap: hasOffHeap,
      );
    }

    if (job.returnOffHeap) {
      return _decompressJobOffHeap(
        job,
        compressedBytes,
        hasOffHeap: hasOffHeap,
        effectiveDict: effectiveDict,
        expectedCleanHash: expectedCleanHash,
        isSha256Expected: isSha256Expected,
        hasZstdFrameMagic: hasZstdFrameMagic,
      );
    }
    return _decompressJobDartHeap(
      job,
      compressedBytes,
      hasOffHeap: hasOffHeap,
      effectiveDict: effectiveDict,
      expectedCleanHash: expectedCleanHash,
      isSha256Expected: isSha256Expected,
      hasZstdFrameMagic: hasZstdFrameMagic,
    );
  }

  static Uint8List resolveCompressRawBytes(ChunkCompressJob job) {
    final Uint8List resolved;
    if (job.offHeapAddress != null &&
        job.offHeapAddress != 0 &&
        job.offHeapLength != null &&
        job.offHeapLength! > 0) {
      resolved = Pointer<Uint8>.fromAddress(job.offHeapAddress!)
          .asTypedList(job.offHeapLength!);
    } else if (job.rawData.isEmpty &&
        job.casFilePath != null &&
        job.casFilePath!.isNotEmpty) {
      try {
        resolved = File(job.casFilePath!).readAsBytesSync();
      } on FileSystemException {
        throw StateError(
          'Missing raw data in CAS storage for chunk ${bytesToHex(job.hashBlob)} at ${job.casFilePath}',
        );
      }
    } else {
      resolved = job.rawData;
    }
    if (job.rawSize != null && resolved.length != job.rawSize) {
      throw StateError(
        'Raw size mismatch for chunk ${bytesToHex(job.hashBlob)}: expected ${job.rawSize} bytes, got ${resolved.length}',
      );
    }
    return resolved;
  }

  static ChunkCompressResult _processCompressJob(ChunkCompressJob job) {
    final rawBytes = resolveCompressRawBytes(job);
    final effectiveDict = job.isDictChunk ? null : _resolveCompressDict(job);
    final useDict = effectiveDict != null && effectiveDict.isNotEmpty;
    final comp = TriPathDispatcher.compressZstd(
      rawBytes,
      dict: useDict ? effectiveDict : null,
      level: job.level,
    );
    return ChunkCompressResult(hashBlob: job.hashBlob, compressedData: comp);
  }

  static void _teardownWorkerIsolate(ReceivePort commandPort) {
    _cachedOffHeapDictAddress = null;
    _cachedOffHeapDictLength = null;
    _cachedOffHeapDictView = null;
    ZstdFfi.freeContext();
    LibdeflateFfi.freeContext();
    commandPort.close();
    Isolate.current.kill();
  }

  static void _compressWorkerEntryPoint(WorkerInitMsg init) {
    final (sendPort, workerId) = init;
    final commandPort = ReceivePort();
    sendPort.send((workerId, commandPort.sendPort));

    commandPort.listen((message) {
      if (message is _CompressBatchMsg) {
        final (batchId, jobs) = message;
        try {
          final results = <ChunkCompressResult>[
            for (int i = 0; i < jobs.length; i++) _processCompressJob(jobs[i]),
          ];
          sendPort.send((
            workerId: workerId,
            batchId: batchId,
            results: results,
            error: null,
            stackTrace: null,
          ));
        } catch (e, st) {
          sendPort.send((
            workerId: workerId,
            batchId: batchId,
            results: const <ChunkCompressResult>[],
            error: e.toString(),
            stackTrace: st.toString(),
          ));
        } finally {
          _clearCachedOffHeapDictView();
        }
      } else if (message == null) {
        _teardownWorkerIsolate(commandPort);
      }
    });
  }

  static void _decompressWorkerEntryPoint(WorkerInitMsg init) {
    final (sendPort, workerId) = init;
    final commandPort = ReceivePort();
    sendPort.send((workerId, commandPort.sendPort));

    commandPort.listen((message) {
      if (message is _DecompressBatchMsg) {
        final (batchId, jobs) = message;
        final results = <ChunkDecompressResult>[];
        try {
          for (int i = 0; i < jobs.length; i++) {
            results.add(_processDecompressJob(jobs[i]));
          }
          sendPort.send((
            workerId: workerId,
            batchId: batchId,
            results: results,
            error: null,
            stackTrace: null,
          ));
        } catch (e, st) {
          _freeDecompressResults(results);
          sendPort.send((
            workerId: workerId,
            batchId: batchId,
            results: const <ChunkDecompressResult>[],
            error: e.toString(),
            stackTrace: st.toString(),
          ));
        } finally {
          _clearCachedOffHeapDictView();
        }
      } else if (message == null) {
        _teardownWorkerIsolate(commandPort);
      }
    });
  }
}

/// Persistent multi-isolate session for decompressing streaming chunk batches
/// without spawning and tearing down isolates on every HTTP Range response.
class DecompressSession {
  final WorkerPool _pool;
  final int _maxWorkers;
  ReceivePort? _responsePort;
  final List<SendPort> _workerSendPorts = [];
  final List<Isolate> _isolates = [];
  final List<ReceivePort> _exitPorts = [];
  final List<Future<void>> _exitFutures = [];
  final List<StreamSubscription<dynamic>> _activeSubscriptions = [];
  final Queue<int> _idleWorkers = Queue<int>();
  final Set<int> _deadWorkers = <int>{};
  final Map<int, int> _workerActiveBatch = <int, int>{};
  final Queue<(int batchId, List<ChunkDecompressJob> jobs)> _pendingBatches =
      Queue<(int batchId, List<ChunkDecompressJob> jobs)>();
  final Map<int, Completer<List<ChunkDecompressResult>>> _inFlight = {};

  Future<void>? _initFuture;
  Object? _lastUncaughtError;
  StackTrace? _lastUncaughtStackTrace;
  int _nextBatchId = 0;
  bool _allWorkersFailed = false;
  bool _shuttingDown = false;
  bool _closed = false;
  bool _hasUncleanWorkerExit = false;

  /// Whether any worker isolate failed to exit within the shutdown timeout.
  bool get hasUncleanWorkerExit => _hasUncleanWorkerExit;

  DecompressSession._(this._pool, {int? maxWorkers})
    : _maxWorkers = (maxWorkers ?? _pool.concurrency).clamp(
        1,
        _pool.concurrency.clamp(1, 64),
      );

  /// Pre-spawns background decompression worker isolates so startup latency is
  /// overlapped with network I/O.
  void warmUp() {
    if (_closed || _shuttingDown || _maxWorkers <= 1 || _initFuture != null) {
      return;
    }
    _initFuture = _startWorkers();
  }

  Future<void> _startWorkers() async {
    final responsePort = ReceivePort();
    final responseStream = responsePort.asBroadcastStream();
    _responsePort = responsePort;
    try {
      await _pool.spawnWorkers(
        numWorkers: _maxWorkers,
        entryPoint: WorkerPool._decompressWorkerEntryPoint,
        responsePort: responsePort,
        responseStream: responseStream,
        workerSendPorts: _workerSendPorts,
        isolates: _isolates,
        exitPorts: _exitPorts,
        exitFutures: _exitFutures,
        activeSubscriptions: _activeSubscriptions,
        onWorkerExited: _onWorkerExited,
        workerKindLabel: 'decompression',
      );
      if (_shuttingDown) return;
      final sub = responseStream.listen(_handleWorkerMessage);
      _activeSubscriptions.add(sub);
      for (var i = 0; i < _workerSendPorts.length; i++) {
        if (!_deadWorkers.contains(i)) {
          _idleWorkers.addLast(i);
        }
      }
      if (_deadWorkers.length >= _workerSendPorts.length) {
        _allWorkersFailed = true;
      }
      _pumpQueue();
    } catch (_) {
      _allWorkersFailed = true;
      _pumpQueue();
    }
  }

  void _onWorkerExited(int workerId) {
    if (_shuttingDown) return;
    _deadWorkers.add(workerId);
    _idleWorkers.remove(workerId);
    final activeBatchId = _workerActiveBatch.remove(workerId);
    if (activeBatchId != null) {
      final completer = _inFlight.remove(activeBatchId);
      if (completer != null && !completer.isCompleted) {
        completer.completeError(
          _lastUncaughtError ??
              StateError(
                'Worker isolate $workerId terminated unexpectedly during decompression',
              ),
          _lastUncaughtStackTrace ?? StackTrace.current,
        );
      }
      _lastUncaughtError = null;
      _lastUncaughtStackTrace = null;
    }
    if (_workerSendPorts.isNotEmpty &&
        _deadWorkers.length >= _workerSendPorts.length) {
      _allWorkersFailed = true;
    }
    _pumpQueue();
  }

  void _failPendingNotDispatched(Object error, StackTrace stackTrace) {
    while (_pendingBatches.isNotEmpty) {
      final (batchId, _) = _pendingBatches.removeFirst();
      final completer = _inFlight.remove(batchId);
      if (completer != null && !completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }
  }

  void _failAllInFlight(Object error, StackTrace stackTrace) {
    _failPendingNotDispatched(error, stackTrace);
    _workerActiveBatch.clear();
    final pending = _inFlight.values.toList();
    _inFlight.clear();
    for (final c in pending) {
      if (!c.isCompleted) {
        c.completeError(error, stackTrace);
      }
    }
  }

  void _handleWorkerMessage(Object? msg) {
    if (_shuttingDown) {
      if (msg is _BatchResultMsg<ChunkDecompressResult>) {
        WorkerPool._freeDecompressResults(msg.results);
      }
      return;
    }
    if (msg is List && msg.length >= 2) {
      // Record the uncaught error; `errorsAreFatal: true` causes the isolate's
      // exitPort to fire `_onWorkerExited(workerId)` once the isolate has
      // terminated, ensuring we never complete a batch before the isolate stops
      // reading off-heap input buffers.
      _lastUncaughtError = StateError(
        'Uncaught isolate error: ${msg[0]}\n${msg[1]}',
      );
      _lastUncaughtStackTrace = StackTrace.current;
      return;
    }
    if (msg is! _BatchResultMsg<ChunkDecompressResult>) return;
    _workerActiveBatch.remove(msg.workerId);
    final completer = _inFlight.remove(msg.batchId);
    if (!_deadWorkers.contains(msg.workerId)) {
      _idleWorkers.addLast(msg.workerId);
    }
    _pumpQueue();
    if (completer == null || completer.isCompleted) {
      WorkerPool._freeDecompressResults(msg.results);
      return;
    }
    if (msg.error != null) {
      WorkerPool._freeDecompressResults(msg.results);
      completer.completeError(
        StateError(
          'Worker ${msg.workerId} failed: ${msg.error}\n${msg.stackTrace ?? ""}',
        ),
      );
      return;
    }
    completer.complete(msg.results);
  }

  void _drainPendingSequentially() {
    while (_pendingBatches.isNotEmpty) {
      final (batchId, jobs) = _pendingBatches.removeFirst();
      final completer = _inFlight.remove(batchId);
      if (completer == null || completer.isCompleted) continue;
      try {
        completer.complete(WorkerPool._decompressSequential(jobs));
      } catch (e, st) {
        completer.completeError(e, st);
      }
    }
  }

  void _pumpQueue() {
    if (_shuttingDown) return;
    while (_idleWorkers.isNotEmpty && _pendingBatches.isNotEmpty) {
      final workerId = _idleWorkers.removeFirst();
      if (_deadWorkers.contains(workerId)) continue;
      final batch = _pendingBatches.removeFirst();
      _workerActiveBatch[workerId] = batch.$1;
      _workerSendPorts[workerId].send(batch);
    }
    if (_allWorkersFailed && _pendingBatches.isNotEmpty) {
      _drainPendingSequentially();
    }
  }

  Future<List<ChunkDecompressResult>> _enqueueBatch(
    List<ChunkDecompressJob> jobs,
  ) {
    final batchId = _nextBatchId++;
    final completer = Completer<List<ChunkDecompressResult>>();
    _inFlight[batchId] = completer;
    _pendingBatches.addLast((batchId, jobs));
    _pumpQueue();
    return completer.future;
  }

  /// Decompresses [jobs] on the persistent worker pool (or sequentially on the
  /// current isolate when `_maxWorkers <= 1` or all workers have exited).
  Future<List<ChunkDecompressResult>> decompress(
    List<ChunkDecompressJob> jobs,
  ) async {
    if (jobs.isEmpty) return const [];
    if (_closed || _shuttingDown) {
      throw StateError('DecompressSession is closed');
    }
    if (_maxWorkers <= 1 || _allWorkersFailed) {
      return WorkerPool._decompressSequential(jobs);
    }
    warmUp();
    if (jobs.length <= 4) {
      return _enqueueBatch(jobs);
    }
    final activeWorkers = math.max(1, _maxWorkers - _deadWorkers.length);
    final sliceSize = math.max(2, (jobs.length / activeWorkers).ceil());
    if (sliceSize >= jobs.length) {
      return _enqueueBatch(jobs);
    }
    final subFutures = <Future<List<ChunkDecompressResult>>>[];
    for (var i = 0; i < jobs.length; i += sliceSize) {
      final end = math.min(i + sliceSize, jobs.length);
      subFutures.add(_enqueueBatch(jobs.sublist(i, end)));
    }
    try {
      final subResults = await Future.wait(subFutures);
      return [for (final batch in subResults) ...batch];
    } catch (_) {
      for (final f in subFutures) {
        unawaited(f.then(WorkerPool._freeDecompressResults, onError: (_) {}));
      }
      rethrow;
    }
  }

  /// Shuts down all persistent worker isolates and returns `true` when every
  /// isolate has exited.
  Future<bool> close() async {
    if (_closed) return !_hasUncleanWorkerExit;
    _closed = true;
    _shuttingDown = true;
    final closeErr = StateError(
      'DecompressSession closed before batch completed',
    );
    final closeSt = StackTrace.current;
    _failPendingNotDispatched(closeErr, closeSt);
    final init = _initFuture;
    if (init == null) {
      _responsePort?.close();
      _failAllInFlight(closeErr, closeSt);
      return true;
    }
    try {
      await init;
    } catch (_) {}
    final responsePort = _responsePort;
    final allExited = responsePort == null
        ? true
        : await _pool.shutdownWorkerPool(
            workerSendPorts: _workerSendPorts,
            isolates: _isolates,
            exitFutures: _exitFutures,
            exitPorts: _exitPorts,
            activeSubscriptions: _activeSubscriptions,
            responsePort: responsePort,
          );
    if (!allExited) {
      _hasUncleanWorkerExit = true;
    }
    _failAllInFlight(closeErr, closeSt);
    return allExited;
  }
}
