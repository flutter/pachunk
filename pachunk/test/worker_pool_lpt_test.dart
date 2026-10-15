import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/common/archive_util.dart';
import 'package:pachunk/common/assemble_worker_pool.dart';
import 'package:pachunk/common/ingest_worker_pool.dart';
import 'package:pachunk/common/progress_view_model.dart';
import 'package:pachunk/common/sample_release_generator.dart';
import 'package:pachunk/common/schema.dart';
import 'package:pachunk/common/worker_pool.dart';
import 'package:pachunk/fastcdc.dart';
import 'package:pachunk/manifest_model.dart';
import 'package:pachunk/src/ffi/crypto_ffi.dart';
import 'package:pachunk/tri_path_dispatcher.dart';
import 'package:pachunk/xxh3_128.dart';
import 'package:pachunk/zucchini_process.dart';

void main() {
  group(
    'WorkerPool Size-Weighted / LPT Scheduling & Incremental Progress Tests',
    () {
      late Directory tempDir;

      setUp(() {
        tempDir = Directory.systemTemp.createTempSync('worker_pool_lpt_test_');
      });

      tearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      test('1. LPT scheduling processes heavy files and dispatches across isolates with progress', () async {
        final pool = WorkerPool(concurrency: 4);

        // Create files of distinct sizes:
        // Heavy files: 100KB, 80KB, 60KB
        // Medium files: 20KB, 15KB
        // Light files: 1KB, 2KB, 500B
        final fileSizes = [100000, 80000, 60000, 20000, 15000, 1000, 2000, 500];
        final jobs = <FileIngestJob>[];

        for (int i = 0; i < fileSizes.length; i++) {
          final size = fileSizes[i];
          final file = File(p.join(tempDir.path, 'file_$i.bin'));
          final bytes = Uint8List.fromList(
            List.generate(size, (idx) => (i * 37 + idx) % 256),
          );
          file.writeAsBytesSync(bytes);

          jobs.add(
            FileIngestJob(
              fileIndex: i,
              filePath: file.path,
              relativePath: 'file_$i.bin',
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
              fileSize: size,
            ),
          );
        }

        final progress = ProgressViewModel.noop();
        final progressUpdates = <({int completed, int total, String file})>[];

        final results = await pool.processFilesParallel(
          jobs,
          progress: progress,
          onProgress: (result, completed, total) {
            progressUpdates.add((
              completed: completed,
              total: total,
              file: result.relativePath,
            ));
          },
        );

        // Verify all jobs finished
        expect(results.length, equals(jobs.length));

        // Verify incremental progress fired for every completed file
        expect(progressUpdates.length, equals(jobs.length));
        expect(progressUpdates.first.completed, equals(1));
        expect(progressUpdates.last.completed, equals(jobs.length));
        expect(progressUpdates.last.total, equals(jobs.length));

        // Verify results are strictly sorted by fileIndex for deterministic assembly
        for (int i = 0; i < results.length; i++) {
          expect(results[i].fileIndex, equals(i));
          expect(results[i].relativePath, equals('file_$i.bin'));
          expect(results[i].originalFileSize, equals(fileSizes[i]));
        }

        progress.dispose();
      });

      test('2. Single-worker fallback (concurrency: 1) processes sequentially with progress', () async {
        final pool = WorkerPool(concurrency: 1);
        final file1 = File(p.join(tempDir.path, 'seq1.dat'))
          ..writeAsBytesSync(Uint8List(500));
        final file2 = File(p.join(tempDir.path, 'seq2.dat'))
          ..writeAsBytesSync(Uint8List(1500));

        final jobs = [
          FileIngestJob(
            fileIndex: 0,
            filePath: file1.path,
            relativePath: 'seq1.dat',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
          ),
          FileIngestJob(
            fileIndex: 1,
            filePath: file2.path,
            relativePath: 'seq2.dat',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
          ),
        ];

        int progressCount = 0;
        final results = await pool.processFilesParallel(
          jobs,
          onProgress: (res, done, total) {
            progressCount++;
          },
        );

        expect(results.length, equals(2));
        expect(progressCount, equals(2));
        expect(results[0].fileIndex, equals(0));
        expect(results[1].fileIndex, equals(1));
      });

      test('3. Dynamic scheduling with more jobs than workers keeps isolates saturated', () async {
        final pool = WorkerPool(concurrency: 3);

        final jobs = <FileIngestJob>[];
        for (int i = 0; i < 30; i++) {
          final file = File(p.join(tempDir.path, 'batch_$i.dat'))
            ..writeAsBytesSync(
              Uint8List.fromList(List.generate(200, (idx) => idx % 256)),
            );
          jobs.add(
            FileIngestJob(
              fileIndex: i,
              filePath: file.path,
              relativePath: 'batch_$i.dat',
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
            ),
          );
        }

        final completedOrder = <int>[];
        final results = await pool.processFilesParallel(
          jobs,
          onProgress: (res, done, total) {
            completedOrder.add(res.fileIndex);
          },
        );

        expect(results.length, equals(30));
        expect(completedOrder.length, equals(30));
        for (int i = 0; i < 30; i++) {
          expect(results[i].fileIndex, equals(i));
        }
      });

      test('4. Correctly surfaces error when worker encounters unreadable/invalid file in multi-isolate pool', () async {
        final pool = WorkerPool(concurrency: 2);
        final validFile = File(p.join(tempDir.path, 'valid.dat'))
          ..writeAsBytesSync(Uint8List(100));
        final jobs = [
          FileIngestJob(
            fileIndex: 0,
            filePath: validFile.path,
            relativePath: 'valid.dat',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
          ),
          FileIngestJob(
            fileIndex: 1,
            filePath: p.join(tempDir.path, 'non_existent_file.bin'),
            relativePath: 'non_existent_file.bin',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '1.0.0',
          ),
        ];

        expect(
          () => pool.processFilesParallel(jobs),
          throwsA(isA<StateError>()),
        );
      });

      test(
        '5. Handles empty jobs list gracefully returning empty results',
        () async {
          final pool = WorkerPool(concurrency: 4);
          final results = await pool.processFilesParallel([]);
          expect(results, isEmpty);
        },
      );

      test('6. computeJobWeight correctly computes 2.5x for archives, 1.8x for binaries, and 1.0x for other files', () {
        final archiveJob = FileIngestJob(
          fileIndex: 0,
          filePath: '/tmp/test.zip',
          relativePath: 'artifacts/engine.zip',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );
        final jarJob = FileIngestJob(
          fileIndex: 1,
          filePath: '/tmp/test.jar',
          relativePath: 'engine.jar',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );
        final dllJob = FileIngestJob(
          fileIndex: 2,
          filePath: '/tmp/test.dll',
          relativePath: 'flutter_windows.dll',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );
        final soJob = FileIngestJob(
          fileIndex: 3,
          filePath: '/tmp/libflutter.so',
          relativePath: 'libflutter.so',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );
        final dylibJob = FileIngestJob(
          fileIndex: 4,
          filePath: '/tmp/libpath_ops.dylib',
          relativePath: 'libpath_ops.dylib',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );
        final dillJob = FileIngestJob(
          fileIndex: 5,
          filePath: '/tmp/app.dill',
          relativePath: 'app.dill',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );
        final pdbJob = FileIngestJob(
          fileIndex: 6,
          filePath: '/tmp/app.pdb',
          relativePath: 'app.pdb',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );
        final symJob = FileIngestJob(
          fileIndex: 7,
          filePath: '/tmp/app.sym',
          relativePath: 'app.sym',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );

        expect(IngestWorkerPool.computeJobWeight(archiveJob), equals(2500.0));
        expect(IngestWorkerPool.computeJobWeight(jarJob), equals(2500.0));
        expect(IngestWorkerPool.computeJobWeight(dllJob), equals(1800.0));
        expect(IngestWorkerPool.computeJobWeight(soJob), equals(1800.0));
        expect(IngestWorkerPool.computeJobWeight(dylibJob), equals(1800.0));
        expect(IngestWorkerPool.computeJobWeight(dillJob), equals(1000.0));
        expect(IngestWorkerPool.computeJobWeight(pdbJob), equals(1000.0));
        expect(IngestWorkerPool.computeJobWeight(symJob), equals(1000.0));
      });

      test('7. Balanced Greedy Min-Heap LPT scheduling balances heavy archives and binaries across workers', () async {
        final pool = WorkerPool(concurrency: 3);

        // Create a workload with heavy archives, binaries, and lightweight text files
        final files = <({String name, int size, Uint8List data})>[
          (name: 'archive1.zip', size: 50000, data: Uint8List(50000)),
          (name: 'archive2.zip', size: 40000, data: Uint8List(40000)),
          (
            name: 'flutter_windows.dll',
            size: 30000,
            data: Uint8List.fromList([0x4D, 0x5A, ...List.filled(29998, 0)]),
          ),
          (
            name: 'libflutter.so',
            size: 25000,
            data: Uint8List.fromList([
              0x7F,
              0x45,
              0x4C,
              0x46,
              ...List.filled(24996, 0),
            ]),
          ),
          (name: 'app.dill', size: 10000, data: Uint8List(10000)),
          (name: 'README.md', size: 500, data: Uint8List(500)),
          (name: 'LICENSE', size: 500, data: Uint8List(500)),
        ];

        final jobs = <FileIngestJob>[];
        for (int i = 0; i < files.length; i++) {
          final f = files[i];
          final file = File(p.join(tempDir.path, f.name))
            ..writeAsBytesSync(f.data);
          jobs.add(
            FileIngestJob(
              fileIndex: i,
              filePath: file.path,
              relativePath: f.name,
              cdnBaseUrl: 'https://cdn.flutter.dev',
              version: '1.0.0',
              fileSize: f.size,
            ),
          );
        }

        final results = await pool.processFilesParallel(jobs);
        expect(results.length, equals(files.length));
        for (int i = 0; i < results.length; i++) {
          expect(results[i].fileIndex, equals(i));
          expect(results[i].relativePath, equals(files[i].name));
        }
      });

      test('8. TriPathDispatcher.classifyRoutingType excludes text, markdown, json, headers, dart, yaml, and licenses', () {
        // Excluded from normalized_cdc even if containing binary substrings
        expect(
          TriPathDispatcher.classifyRoutingType('src/libflutter_README.md'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('doc/flutter_tester.txt'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('config/gen_snapshot.json'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('include/libflutter.h'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('src/libflutter.c'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('tool/gen_snapshot.dart'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('spec/flutter_tester.yaml'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('manifest/flutter.xml'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('deps/gen_snapshot.d'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('LICENSE_libflutter'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('README_flutter_tester.md'),
          equals('cdc'),
        );

        // Legitimate binaries and blobs
        expect(
          TriPathDispatcher.classifyRoutingType('bin/flutter_windows.dll'),
          equals('normalized_cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('bin/libflutter.so'),
          equals('normalized_cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('bin/libpath_ops.dylib'),
          equals('normalized_cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('bin/flutter.pdb'),
          equals('blob'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType(
            'bin/FlutterMacOS.framework.dSYM/Contents/Resources/DWARF/FlutterMacOS',
          ),
          equals('normalized_cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('bin/flutter.sym'),
          equals('blob'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('bin/app.jar'),
          equals('archive'),
        );
      });

      test('9. TriPathDispatcher.hasExecutableMagic detects valid libmagic binary headers and rejects truncated/text/Java headers', () {
        // ELF (64-bit, little-endian, EV_CURRENT)
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList([
              0x7F,
              0x45,
              0x4C,
              0x46,
              0x02,
              0x01,
              0x01,
              0x00,
            ]),
          ),
          isTrue,
        );
        // Truncated 4-byte ELF or invalid EI_CLASS is rejected
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList([0x7F, 0x45, 0x4C, 0x46]),
          ),
          isFalse,
        );

        // Windows PE ('MZ' + e_lfanew at 0x3C pointing to 'PE\0\0' at 0x40)
        final peHeader = Uint8List(68);
        peHeader[0] = 0x4D; // 'M'
        peHeader[1] = 0x5A; // 'Z'
        peHeader[0x3C] = 0x40; // e_lfanew = 64
        peHeader[0x40] = 0x50; // 'P'
        peHeader[0x41] = 0x45; // 'E'
        expect(TriPathDispatcher.hasExecutableMagic(peHeader), isTrue);
        // Bare 'MZ' without COFF 'PE\0\0' signature is rejected
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList([0x4D, 0x5A, 0x90, 0x00]),
          ),
          isFalse,
        );

        // Mach-O 64-bit LE (0xCFFAEDFE on disk / 0xFEEDFACF magic, CPU_TYPE_ARM64 = 0x0100000C, MH_EXECUTE = 2)
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList([
              0xCF, 0xFA, 0xED, 0xFE, // MH_CIGAM_64 (LE 64-bit Mach-O)
              0x0C, 0x00, 0x00, 0x01, // CPU_TYPE_ARM64 (LE)
              0x00, 0x00, 0x00, 0x00, // cpusubtype
              0x02, 0x00, 0x00, 0x00, // filetype = MH_EXECUTE (2)
            ]),
          ),
          isTrue,
        );

        // Universal Mach-O Fat Binary (0xCAFEBABE, nfat_arch = 2, slice[0] = CPU_TYPE_X86_64, align = 14)
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList([
              0xCA, 0xFE, 0xBA, 0xBE, // FAT_MAGIC
              0x00, 0x00, 0x00, 0x02, // nfat_arch = 2
              0x01, 0x00, 0x00, 0x07, // cputype = CPU_TYPE_X86_64
              0x00, 0x00, 0x00, 0x03, // cpusubtype
              0x00, 0x00, 0x40, 0x00, // offset = 16384
              0x00, 0x01, 0x00, 0x00, // size = 65536
              0x00, 0x00, 0x00, 0x0E, // align = 14 (2^14)
            ]),
          ),
          isTrue,
        );

        // Java .class file (0xCAFEBABE, minor = 0, major = 65 [Java 21]) must be rejected!
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList([
              0xCA, 0xFE, 0xBA, 0xBE,
              0x00, 0x00, 0x00, 0x41, // major = 65
              0x00, 0x10, 0x0A, 0x00,
              0x01, 0x00, 0x02, 0x07,
              0x00, 0x03, 0x07, 0x00,
              0x04, 0x01, 0x00, 0x06,
              0x3C, 0x69, 0x6E, 0x69,
            ]),
          ),
          isFalse,
        );

        // DEX ('dex\n035\0')
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList([
              0x64,
              0x65,
              0x78,
              0x0A,
              0x30,
              0x33,
              0x35,
              0x00,
            ]),
          ),
          isTrue,
        );

        // Non-binary text / source
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList('#!/bin/bash\n'.codeUnits),
          ),
          isFalse,
        );
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList('// Copyright 2026'.codeUnits),
          ),
          isFalse,
        );
        expect(
          TriPathDispatcher.hasExecutableMagic(
            Uint8List.fromList('{\n  "version": 1\n}'.codeUnits),
          ),
          isFalse,
        );
        expect(TriPathDispatcher.hasExecutableMagic(Uint8List(0)), isFalse);
      });

      test('10. TriPathDispatcher.classifyRoutingType excludes C++, Python, Shell, Swift, Java, Kotlin files', () {
        expect(
          TriPathDispatcher.classifyRoutingType('src/libflutter.cc'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('src/libflutter.cpp'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('include/libflutter.hpp'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('tools/gen_snapshot.py'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('scripts/flutter_tester.sh'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('platform/FlutterView.java'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('platform/FlutterActivity.kt'),
          equals('cdc'),
        );
        expect(
          TriPathDispatcher.classifyRoutingType('platform/FlutterEngine.swift'),
          equals('cdc'),
        );
      });

      test('11. computeJobWeight correctly gives 1.0x to text/source files even with binary substrings', () {
        final textJob = FileIngestJob(
          fileIndex: 0,
          filePath: '/tmp/flutter_tester.txt',
          relativePath: 'doc/flutter_tester.txt',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );
        final ccJob = FileIngestJob(
          fileIndex: 1,
          filePath: '/tmp/libflutter.cc',
          relativePath: 'src/libflutter.cc',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );
        final pyJob = FileIngestJob(
          fileIndex: 2,
          filePath: '/tmp/gen_snapshot.py',
          relativePath: 'tools/gen_snapshot.py',
          cdnBaseUrl: '',
          version: '1.0',
          fileSize: 1000,
        );

        expect(IngestWorkerPool.computeJobWeight(textJob), equals(1000.0));
        expect(IngestWorkerPool.computeJobWeight(ccJob), equals(1000.0));
        expect(IngestWorkerPool.computeJobWeight(pyJob), equals(1000.0));
      });

      test('12. ChunkDecompressJob direct match handles both XXH3 and SHA256 pre-compressed hashes', () async {
        final pool = WorkerPool(concurrency: 2);
        final raw = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
        final compressed = TriPathDispatcher.compressZstd(raw);
        final xxh3Hex = xxh3_128(compressed).toHex();
        final sha256Hex = TriPathDispatcher.computeSha256(compressed);

        final jobs = [
          ChunkDecompressJob(
            compressedData: compressed,
            expectedHash: 'xxh128:$xxh3Hex',
          ),
          ChunkDecompressJob(
            compressedData: compressed,
            expectedHash: sha256Hex,
          ),
        ];

        final results = await pool.decompressChunksParallel(jobs);
        expect(results.length, equals(2));
        expect(results[0].success, isTrue);
        expect(results[0].data, equals(compressed));
        expect(results[1].success, isTrue);
        expect(results[1].data, equals(compressed));
      });

      test('compressChunksParallel and decompressChunksParallel invoke onProgress and update ProgressViewModel', () async {
        final pool = WorkerPool(concurrency: 4);
        final jobs = List.generate(
          100,
          (i) => ChunkCompressJob(
            hashBlob: Uint8List.fromList([i & 0xFF, (i >> 8) & 0xFF]),
            rawData: Uint8List.fromList(
              List.generate(64, (j) => (i + j) & 0xFF),
            ),
          ),
        );

        int progressCallbacks = 0;
        final vm = ProgressViewModel.noop();
        vm.startPhase('Compressing', totalItems: jobs.length);

        final compResults = await pool.compressChunksParallel(
          jobs,
          progress: vm,
          onProgress: (completed, total) {
            progressCallbacks++;
            expect(completed, lessThanOrEqualTo(total));
          },
        );

        expect(compResults.length, equals(100));
        expect(progressCallbacks, greaterThan(0));
        expect(vm.state.completed, equals(100));

        final decompJobs = compResults
            .map(
              (r) => ChunkDecompressJob(
                compressedData: r.compressedData,
                expectedHash: '',
              ),
            )
            .toList();

        final decompVm = ProgressViewModel.noop();
        decompVm.startPhase('Decompressing', totalItems: decompJobs.length);
        int decompCallbacks = 0;

        final decompResults = await pool.decompressChunksParallel(
          decompJobs,
          progress: decompVm,
          onProgress: (completed, total) {
            decompCallbacks++;
            expect(completed, lessThanOrEqualTo(total));
          },
        );

        expect(decompResults.length, equals(100));
        expect(decompCallbacks, greaterThan(0));
        expect(decompVm.state.completed, equals(100));
      });

      test('Intra-jar multi-core spreading processes multi-entry archive in parallel', () async {
        final pool = WorkerPool(concurrency: 4);

        final entries = [
          ArchiveEntry(
            name: 'lib/libflutter.so',
            data: Uint8List.fromList(
              List.generate(50000, (i) => (i * 7) % 256),
            ),
          ),
          ArchiveEntry(
            name: 'classes.dex',
            data: Uint8List.fromList(
              List.generate(40000, (i) => (i * 13) % 256),
            ),
          ),
          ArchiveEntry(
            name: 'res/values.xml',
            data: Uint8List.fromList(
              List.generate(10000, (i) => (i * 19) % 256),
            ),
          ),
          ArchiveEntry(
            name: 'assets/app.dill',
            data: Uint8List.fromList(
              List.generate(30000, (i) => (i * 23) % 256),
            ),
          ),
        ];

        final zipBytes = ArchiveUtil.createDeterministicZip(entries);
        final zipFile = File(p.join(tempDir.path, 'app.jar'))
          ..writeAsBytesSync(zipBytes);

        final job = FileIngestJob(
          fileIndex: 0,
          filePath: zipFile.path,
          relativePath: 'app.jar',
          cdnBaseUrl: 'https://cdn.flutter.dev',
          version: '1.0.0',
          fileSize: zipBytes.length,
        );

        final results = await pool.processFilesParallel([job]);
        expect(results.length, equals(1));
        final res = results.first;
        expect(res.relativePath, equals('app.jar'));
        expect(res.artifacts.length, equals(5)); // 1 container + 4 members
        expect(res.artifacts.first.routingType, equals('archive'));
      });

      test(
        'computeArchiveMemberWeight applies 1.5x multiplier for binaries',
        () {
          expect(
            WorkerPool.computeArchiveMemberWeight('libflutter.so', 1000),
            equals(1500.0),
          );
          expect(
            WorkerPool.computeArchiveMemberWeight('engine.dll', 1000),
            equals(1500.0),
          );
          expect(
            WorkerPool.computeArchiveMemberWeight('classes.dex', 1000),
            equals(1500.0),
          );
          expect(
            WorkerPool.computeArchiveMemberWeight('flutter.dylib', 1000),
            equals(1500.0),
          );
          expect(
            WorkerPool.computeArchiveMemberWeight('binary.exe', 1000),
            equals(1500.0),
          );
          expect(
            WorkerPool.computeArchiveMemberWeight('binary.mach-o', 1000),
            equals(1500.0),
          );
          expect(
            WorkerPool.computeArchiveMemberWeight('index.html', 1000),
            equals(1000.0),
          );
          expect(
            WorkerPool.computeArchiveMemberWeight('data.txt', 1000),
            equals(1000.0),
          );
        },
      );

      test('Intra-jar multi-core spreading works with in-memory OffHeapBuffer archive job', () async {
        final pool = WorkerPool(concurrency: 3);

        final entries = [
          ArchiveEntry(
            name: 'classes.dex',
            data: Uint8List.fromList(
              List.generate(5000, (i) => (i * 11) % 256),
            ),
          ),
          ArchiveEntry(
            name: 'assets/config.json',
            data: Uint8List.fromList('{"key": "value"}'.codeUnits),
          ),
        ];

        final zipBytes = ArchiveUtil.createDeterministicZip(entries);
        final offHeap = OffHeapBuffer.fromBytes(zipBytes);

        try {
          final job = FileIngestJob.fromOffHeap(
            fileIndex: 0,
            relativePath: 'offheap_bundle.jar',
            cdnBaseUrl: 'https://cdn.flutter.dev',
            version: '2.0.0',
            buffer: offHeap,
            zstdLevel: 22,
            deflateLevel: 12,
          );

          final results = await pool.processFilesParallel([job]);
          expect(results.length, equals(1));
          final res = results.first;
          expect(res.relativePath, equals('offheap_bundle.jar'));
          expect(res.artifacts.length, equals(3)); // 1 container + 2 members
          expect(res.artifacts.first.routingType, equals('archive'));
        } finally {
          offHeap.free();
        }
      });
    },
  );

  group('WorkerPool Multi-Isolate Parallel File Assembly Tests', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync(
        'worker_pool_assemble_test_',
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Multi-isolate parallel assembly reconstructs files bit-exactly across CDC, Blob, and Archive containers', () async {
      final targetDir = Directory(p.join(tempDir.path, 'target'))..createSync();
      final inMemoryChunks = <String, Uint8List>{};

      // 1. CDC artifact
      final cdcContent = Uint8List.fromList(
        List.generate(128 * 1024, (i) => (i * 13) % 256),
      );
      final cdcBoundaries = FastCDC.computeBoundaries(cdcContent);
      final cdcChunks = <ManifestChunk>[];
      for (final b in cdcBoundaries) {
        final slice = Uint8List.sublistView(cdcContent, b.$1, b.$2 + 1);
        final isolated = Uint8List.fromList(slice);
        final digest = xxh3_128(isolated).toHex();
        inMemoryChunks[digest] = isolated;
        cdcChunks.add(ManifestChunk(hash: digest, size: isolated.length));
      }
      final cdcArtifact = ManifestArtifact(
        path: 'bin/data.bin',
        routingType: 'cdc',
        finalSize: cdcContent.length,
        finalHash: CryptoFfi.computeSha256(cdcContent),
        chunks: cdcChunks,
      );

      // 2. Blob artifact
      final blobContent = Uint8List.fromList(
        List.generate(1024, (i) => (i * 7) % 256),
      );
      final compressedBlob = TriPathDispatcher.compressZstd(
        blobContent,
        level: 9,
      );
      final blobHash = xxh3_128(compressedBlob).toHex();
      inMemoryChunks[blobHash] = compressedBlob;
      final blobArtifact = ManifestArtifact(
        path: 'assets/small.blob',
        routingType: 'blob',
        finalSize: blobContent.length,
        finalHash: CryptoFfi.computeSha256(blobContent),
        blob: BlobMetadata(
          compressedSize: compressedBlob.length,
          compressionAlgorithm: 'zstd-9',
          blobHash: blobHash,
          blobUrl: 'http://example.com/blob',
        ),
      );

      // 3. Multi-member Archive (.jar)
      final member1Data = Uint8List.fromList(
        'Hello Archive Member 1'.codeUnits,
      );
      final member2Data = Uint8List.fromList(
        List.generate(2048, (i) => (i * 3) % 256),
      );
      final m1Boundaries = FastCDC.computeBoundaries(member1Data);
      final m1Chunks = <ManifestChunk>[];
      for (final b in m1Boundaries) {
        final slice = Uint8List.sublistView(member1Data, b.$1, b.$2 + 1);
        final isolated = Uint8List.fromList(slice);
        final digest = xxh3_128(isolated).toHex();
        inMemoryChunks[digest] = isolated;
        m1Chunks.add(ManifestChunk(hash: digest, size: isolated.length));
      }
      final m2Boundaries = FastCDC.computeBoundaries(member2Data);
      final m2Chunks = <ManifestChunk>[];
      for (final b in m2Boundaries) {
        final slice = Uint8List.sublistView(member2Data, b.$1, b.$2 + 1);
        final isolated = Uint8List.fromList(slice);
        final digest = xxh3_128(isolated).toHex();
        inMemoryChunks[digest] = isolated;
        m2Chunks.add(ManifestChunk(hash: digest, size: isolated.length));
      }

      final m1Artifact = ManifestArtifact(
        path: encodeArchivePath('bundle.jar', 'text/hello.txt'),
        routingType: 'cdc',
        finalSize: member1Data.length,
        finalHash: CryptoFfi.computeSha256(member1Data),
        chunks: m1Chunks,
      );
      final m2Artifact = ManifestArtifact(
        path: encodeArchivePath('bundle.jar', 'lib/libcore.so'),
        routingType: 'cdc',
        finalSize: member2Data.length,
        finalHash: CryptoFfi.computeSha256(member2Data),
        chunks: m2Chunks,
      );

      final canonicalZip = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(name: 'text/hello.txt', data: member1Data),
        ArchiveEntry(name: 'lib/libcore.so', data: member2Data),
      ], level: 9);

      final jarArtifact = ManifestArtifact(
        path: 'bundle.jar',
        routingType: 'archive',
        finalSize: canonicalZip.length,
        finalHash: CryptoFfi.computeSha256(canonicalZip),
      );

      final targetManifest = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: 100000,
        artifacts: [
          cdcArtifact,
          blobArtifact,
          jarArtifact,
          m1Artifact,
          m2Artifact,
        ],
      );

      final pool = WorkerPool(concurrency: 4);
      final progress = ProgressViewModel.noop();
      final progressEvents = <int>[];

      final results = await pool.assembleFilesParallel(
        targetDir: targetDir,
        artifactsToUpdate: [cdcArtifact, blobArtifact, jarArtifact],
        targetManifest: targetManifest,
        inMemoryChunks: inMemoryChunks,
        progress: progress,
        onProgress: (res, completed, total) {
          progressEvents.add(completed);
        },
      );

      expect(results.length, equals(3));
      expect(results.every((r) => r.success), isTrue);

      // Verify deterministic sorting by fileIndex
      expect(results[0].path, equals('bin/data.bin'));
      expect(results[1].path, equals('assets/small.blob'));
      expect(results[2].path, equals('bundle.jar'));

      // Verify files on disk match bit-exactly
      final writtenCdc = File(p.join(targetDir.path, 'bin/data.bin'))
          .readAsBytesSync();
      expect(writtenCdc, equals(cdcContent));

      final writtenBlob = File(p.join(targetDir.path, 'assets/small.blob'))
          .readAsBytesSync();
      expect(writtenBlob, equals(blobContent));

      final writtenJar = File(p.join(targetDir.path, 'bundle.jar'))
          .readAsBytesSync();
      expect(writtenJar, equals(canonicalZip));

      expect(progressEvents.length, equals(3));
      expect(progressEvents.last, equals(3));
      progress.dispose();
    });

    test(
      'Single-worker fallback (concurrency: 1) assembles files sequentially',
      () async {
        final targetDir = Directory(p.join(tempDir.path, 'target_seq'))
          ..createSync();
        final inMemoryChunks = <String, Uint8List>{};

        final data = Uint8List.fromList('Sequential Assembly Test'.codeUnits);
        final hash = xxh3_128(data).toHex();
        inMemoryChunks[hash] = data;

        final artifact = ManifestArtifact(
          path: 'single.txt',
          routingType: 'cdc',
          finalSize: data.length,
          finalHash: CryptoFfi.computeSha256(data),
          chunks: [ManifestChunk(hash: hash, size: data.length)],
        );

        final manifest = ReleaseManifest(
          releaseId: '1.0.0',
          totalUncompressedSize: data.length,
          artifacts: [artifact],
        );

        final pool = WorkerPool(concurrency: 1);
        final results = await pool.assembleFilesParallel(
          targetDir: targetDir,
          artifactsToUpdate: [artifact],
          targetManifest: manifest,
          inMemoryChunks: inMemoryChunks,
        );

        expect(results.length, equals(1));
        expect(results.first.success, isTrue);
        expect(
          File(p.join(targetDir.path, 'single.txt')).readAsBytesSync(),
          equals(data),
        );
      },
    );

    test('Missing chunks produce graceful FileAssembleResult error without crashing worker pool', () async {
      final targetDir = Directory(p.join(tempDir.path, 'target_err'))
        ..createSync();
      final inMemoryChunks = <String, Uint8List>{}; // Empty!

      final artifact = ManifestArtifact(
        path: 'missing.bin',
        routingType: 'cdc',
        finalSize: 100,
        finalHash: 'sha256:0000000000000000000000000000000000000000000000000000000000000000',
        chunks: [ManifestChunk(hash: 'xxh128:deadbeefcafebabe', size: 100)],
      );

      final manifest = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: 100,
        artifacts: [artifact],
      );

      final pool = WorkerPool(concurrency: 2);
      final results = await pool.assembleFilesParallel(
        targetDir: targetDir,
        artifactsToUpdate: [artifact],
        targetManifest: manifest,
        inMemoryChunks: inMemoryChunks,
      );

      expect(results.length, equals(1));
      expect(results.first.success, isFalse);
      expect(results.first.error, contains('Missing chunk'));
    });

    test('Multi-isolate parallel assembly reconstructs archive containing normalized_cdc binary member with Zucchini merge', () async {
      final targetDir = Directory(p.join(tempDir.path, 'target_norm_arch'))
        ..createSync();
      final inMemoryChunks = <String, Uint8List>{};

      final dllBytes = SampleReleaseGenerator.createSyntheticPe32Plus(
        variant: 8,
      );

      final split = ZucchiniRunner.splitBytes(dllBytes);
      expect(split.success, isTrue);
      expect(split.skeletonBytes, isNotNull);
      expect(split.refsBytes, isNotNull);

      final skelBytes = split.skeletonBytes!;
      final refsBytes = split.refsBytes!;
      final compressedRefs = TriPathDispatcher.compressZstd(refsBytes);
      final refsHash = xxh3_128(compressedRefs).toHex();
      inMemoryChunks[refsHash] = compressedRefs;

      final skelBoundaries = FastCDC.computeBoundaries(skelBytes);
      final skelChunks = <ManifestChunk>[];
      for (final b in skelBoundaries) {
        final slice = Uint8List.sublistView(skelBytes, b.$1, b.$2 + 1);
        final isolated = Uint8List.fromList(slice);
        final digest = xxh3_128(isolated).toHex();
        inMemoryChunks[digest] = isolated;
        skelChunks.add(ManifestChunk(hash: digest, size: isolated.length));
      }

      final dllChildArtifact = ManifestArtifact(
        path: encodeArchivePath('engine_bundle.jar', 'lib/x64/path_ops.dll'),
        routingType: 'normalized_cdc',
        finalSize: dllBytes.length,
        finalHash: CryptoFfi.computeSha256(dllBytes),
        mode: 0x1ED,
        chunks: skelChunks,
        normalization: NormalizationMetadata(
          engine: 'zucchini-pe-x64',
          skeletonSize: skelBytes.length,
          skeletonHash: CryptoFfi.computeSha256(skelBytes),
          refsSize: compressedRefs.length,
          refsHash: refsHash,
          refsUrl: 'http://example.com/refs',
        ),
      );

      final textContent = Uint8List.fromList(
        'Manifest metadata text'.codeUnits,
      );
      final textHash = xxh3_128(textContent).toHex();
      inMemoryChunks[textHash] = textContent;
      final textChildArtifact = ManifestArtifact(
        path: encodeArchivePath('engine_bundle.jar', 'META-INF/MANIFEST.MF'),
        routingType: 'cdc',
        finalSize: textContent.length,
        finalHash: CryptoFfi.computeSha256(textContent),
        chunks: [ManifestChunk(hash: textHash, size: textContent.length)],
      );

      final canonicalZip = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(name: 'META-INF/MANIFEST.MF', data: textContent),
        ArchiveEntry(name: 'lib/x64/path_ops.dll', data: dllBytes, mode: 0x1ED),
      ], level: 9);

      final jarArtifact = ManifestArtifact(
        path: 'engine_bundle.jar',
        routingType: 'archive',
        finalSize: canonicalZip.length,
        finalHash: CryptoFfi.computeSha256(canonicalZip),
      );

      final manifest = ReleaseManifest(
        releaseId: '3.44.8',
        totalUncompressedSize: 500000,
        artifacts: [jarArtifact, textChildArtifact, dllChildArtifact],
      );

      final pool = WorkerPool(concurrency: 4);
      final results = await pool.assembleFilesParallel(
        targetDir: targetDir,
        artifactsToUpdate: [jarArtifact],
        targetManifest: manifest,
        inMemoryChunks: inMemoryChunks,
      );

      expect(results.length, equals(1));
      expect(
        results.first.success,
        isTrue,
        reason: 'Error was: ${results.first.error}',
      );
      expect(results.first.path, equals('engine_bundle.jar'));

      final writtenFile = File(p.join(targetDir.path, 'engine_bundle.jar'));
      expect(writtenFile.existsSync(), isTrue);
      expect(writtenFile.readAsBytesSync(), equals(canonicalZip));
    });

    test(
      'Multi-isolate parallel assembly handles allowArchiveSizeMismatch mode',
      () async {
        final targetDir = Directory(p.join(tempDir.path, 'target_mismatch'))
          ..createSync();
        final inMemoryChunks = <String, Uint8List>{};

        final memberData = Uint8List.fromList('Dynamic Content'.codeUnits);
        final mHash = xxh3_128(memberData).toHex();
        inMemoryChunks[mHash] = memberData;

        final memberArtifact = ManifestArtifact(
          path: encodeArchivePath('relaxed.zip', 'content.txt'),
          routingType: 'cdc',
          finalSize: memberData.length,
          finalHash: CryptoFfi.computeSha256(memberData),
          chunks: [ManifestChunk(hash: mHash, size: memberData.length)],
        );

        final jarArtifact = ManifestArtifact(
          path: 'relaxed.zip',
          routingType: 'archive',
          finalSize: 999999, // Intentionally wrong expected container size
          finalHash: 'sha256:0000000000000000000000000000000000000000000000000000000000000000',
        );

        final manifest = ReleaseManifest(
          releaseId: '1.0.0',
          totalUncompressedSize: 100,
          artifacts: [jarArtifact, memberArtifact],
        );

        final pool = WorkerPool(concurrency: 2);
        final results = await pool.assembleFilesParallel(
          targetDir: targetDir,
          artifactsToUpdate: [jarArtifact],
          targetManifest: manifest,
          inMemoryChunks: inMemoryChunks,
          allowArchiveSizeMismatch: true,
        );

        expect(results.length, equals(1));
        expect(results.first.success, isTrue);
        expect(
          File(p.join(targetDir.path, 'relaxed.zip')).existsSync(),
          isTrue,
        );
      },
    );

    test(
      'Archive member failure cleanly propagates failure to parent archive',
      () async {
        final targetDir = Directory(p.join(tempDir.path, 'target_member_fail'))
          ..createSync();
        final inMemoryChunks = <String, Uint8List>{};

        final m1Data = Uint8List.fromList('Member 1'.codeUnits);
        final m1Hash = xxh3_128(m1Data).toHex();
        inMemoryChunks[m1Hash] = m1Data;

        final m1Artifact = ManifestArtifact(
          path: encodeArchivePath('fail_bundle.jar', 'm1.txt'),
          routingType: 'cdc',
          finalSize: m1Data.length,
          finalHash: CryptoFfi.computeSha256(m1Data),
          chunks: [ManifestChunk(hash: m1Hash, size: m1Data.length)],
        );

        // m2 is missing from inMemoryChunks
        final m2Artifact = ManifestArtifact(
          path: encodeArchivePath('fail_bundle.jar', 'm2.txt'),
          routingType: 'cdc',
          finalSize: 100,
          finalHash: 'sha256:1111111111111111111111111111111111111111111111111111111111111111',
          chunks: [ManifestChunk(hash: 'xxh128:missing_hash_chunk', size: 100)],
        );

        final jarArtifact = ManifestArtifact(
          path: 'fail_bundle.jar',
          routingType: 'archive',
          finalSize: 500,
          finalHash: 'sha256:2222222222222222222222222222222222222222222222222222222222222222',
        );

        final manifest = ReleaseManifest(
          releaseId: '1.0.0',
          totalUncompressedSize: 500,
          artifacts: [jarArtifact, m1Artifact, m2Artifact],
        );

        final pool = WorkerPool(concurrency: 4);
        final results = await pool.assembleFilesParallel(
          targetDir: targetDir,
          artifactsToUpdate: [jarArtifact],
          targetManifest: manifest,
          inMemoryChunks: inMemoryChunks,
        );

        expect(results.length, equals(1));
        expect(results.first.success, isFalse);
        expect(results.first.path, equals('fail_bundle.jar'));
        expect(results.first.error, isNotNull);
      },
    );

    test('Standalone file hash mismatch fails gracefully and cleans up temp inode', () async {
      final targetDir = Directory(p.join(tempDir.path, 'target_hash_fail'))
        ..createSync();
      final inMemoryChunks = <String, Uint8List>{};

      final data = Uint8List.fromList('Corrupt Payload Data'.codeUnits);
      final hash = xxh3_128(data).toHex();
      inMemoryChunks[hash] = data;

      final artifact = ManifestArtifact(
        path: 'bin/bad_hash.dat',
        routingType: 'cdc',
        finalSize: data.length,
        finalHash: 'sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff', // Wrong hash
        chunks: [ManifestChunk(hash: hash, size: data.length)],
      );

      final manifest = ReleaseManifest(
        releaseId: '1.0.0',
        totalUncompressedSize: data.length,
        artifacts: [artifact],
      );

      final pool = WorkerPool(concurrency: 2);
      final results = await pool.assembleFilesParallel(
        targetDir: targetDir,
        artifactsToUpdate: [artifact],
        targetManifest: manifest,
        inMemoryChunks: inMemoryChunks,
      );

      expect(results.length, equals(1));
      expect(results.first.success, isFalse);
      expect(results.first.error, contains('Hash mismatch'));

      // Verify destination file does not exist and no temporary files remained
      expect(
        File(p.join(targetDir.path, 'bin/bad_hash.dat')).existsSync(),
        isFalse,
      );
      final allFiles = targetDir.listSync(recursive: true);
      expect(allFiles.whereType<File>(), isEmpty);
    });

    test('Multi-isolate parallel assembly handles multiple concurrent multi-entry archives with work stealing across workers', () async {
      final targetDir = Directory(p.join(tempDir.path, 'target_multi_arch'))
        ..createSync();
      final inMemoryChunks = <String, Uint8List>{};

      // Archive 1: jar1.jar (3 members)
      final j1m1 = Uint8List.fromList('Jar 1 Member 1 Data Content'.codeUnits);
      final j1m2 = Uint8List.fromList(
        List.generate(5000, (i) => (i * 3) % 256),
      );
      final j1m3 = Uint8List.fromList('Jar 1 Member 3 Manifest'.codeUnits);

      final h1_1 = xxh3_128(j1m1).toHex();
      final h1_2 = xxh3_128(j1m2).toHex();
      final h1_3 = xxh3_128(j1m3).toHex();
      inMemoryChunks[h1_1] = j1m1;
      inMemoryChunks[h1_2] = j1m2;
      inMemoryChunks[h1_3] = j1m3;

      final j1m1Art = ManifestArtifact(
        path: encodeArchivePath('jar1.jar', 'a/file1.txt'),
        routingType: 'cdc',
        finalSize: j1m1.length,
        finalHash: CryptoFfi.computeSha256(j1m1),
        chunks: [ManifestChunk(hash: h1_1, size: j1m1.length)],
      );
      final j1m2Art = ManifestArtifact(
        path: encodeArchivePath('jar1.jar', 'b/file2.bin'),
        routingType: 'cdc',
        finalSize: j1m2.length,
        finalHash: CryptoFfi.computeSha256(j1m2),
        chunks: [ManifestChunk(hash: h1_2, size: j1m2.length)],
      );
      final j1m3Art = ManifestArtifact(
        path: encodeArchivePath('jar1.jar', 'META-INF/MANIFEST.MF'),
        routingType: 'cdc',
        finalSize: j1m3.length,
        finalHash: CryptoFfi.computeSha256(j1m3),
        chunks: [ManifestChunk(hash: h1_3, size: j1m3.length)],
      );

      final zip1 = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(name: 'a/file1.txt', data: j1m1),
        ArchiveEntry(name: 'b/file2.bin', data: j1m2),
        ArchiveEntry(name: 'META-INF/MANIFEST.MF', data: j1m3),
      ], level: 9);

      final jar1Art = ManifestArtifact(
        path: 'jar1.jar',
        routingType: 'archive',
        finalSize: zip1.length,
        finalHash: CryptoFfi.computeSha256(zip1),
      );

      // Archive 2: jar2.jar (3 members)
      final j2m1 = Uint8List.fromList('Jar 2 Member 1'.codeUnits);
      final j2m2 = Uint8List.fromList(
        List.generate(8000, (i) => (i * 7) % 256),
      );
      final j2m3 = Uint8List.fromList('Jar 2 Member 3 Asset'.codeUnits);

      final h2_1 = xxh3_128(j2m1).toHex();
      final h2_2 = xxh3_128(j2m2).toHex();
      final h2_3 = xxh3_128(j2m3).toHex();
      inMemoryChunks[h2_1] = j2m1;
      inMemoryChunks[h2_2] = j2m2;
      inMemoryChunks[h2_3] = j2m3;

      final j2m1Art = ManifestArtifact(
        path: encodeArchivePath('jar2.jar', 'core/main.dart'),
        routingType: 'cdc',
        finalSize: j2m1.length,
        finalHash: CryptoFfi.computeSha256(j2m1),
        chunks: [ManifestChunk(hash: h2_1, size: j2m1.length)],
      );
      final j2m2Art = ManifestArtifact(
        path: encodeArchivePath('jar2.jar', 'data/table.bin'),
        routingType: 'cdc',
        finalSize: j2m2.length,
        finalHash: CryptoFfi.computeSha256(j2m2),
        chunks: [ManifestChunk(hash: h2_2, size: j2m2.length)],
      );
      final j2m3Art = ManifestArtifact(
        path: encodeArchivePath('jar2.jar', 'res/asset.txt'),
        routingType: 'cdc',
        finalSize: j2m3.length,
        finalHash: CryptoFfi.computeSha256(j2m3),
        chunks: [ManifestChunk(hash: h2_3, size: j2m3.length)],
      );

      final zip2 = ArchiveUtil.createDeterministicZip([
        ArchiveEntry(name: 'core/main.dart', data: j2m1),
        ArchiveEntry(name: 'data/table.bin', data: j2m2),
        ArchiveEntry(name: 'res/asset.txt', data: j2m3),
      ], level: 9);

      final jar2Art = ManifestArtifact(
        path: 'jar2.jar',
        routingType: 'archive',
        finalSize: zip2.length,
        finalHash: CryptoFfi.computeSha256(zip2),
      );

      // Standalone file
      final standaloneData = Uint8List.fromList(
        'Standalone file data'.codeUnits,
      );
      final standHash = xxh3_128(standaloneData).toHex();
      inMemoryChunks[standHash] = standaloneData;
      final standArt = ManifestArtifact(
        path: 'bin/tool.txt',
        routingType: 'cdc',
        finalSize: standaloneData.length,
        finalHash: CryptoFfi.computeSha256(standaloneData),
        chunks: [ManifestChunk(hash: standHash, size: standaloneData.length)],
      );

      final manifest = ReleaseManifest(
        releaseId: '3.44.8',
        totalUncompressedSize: 50000,
        artifacts: [
          jar1Art,
          j1m1Art,
          j1m2Art,
          j1m3Art,
          jar2Art,
          j2m1Art,
          j2m2Art,
          j2m3Art,
          standArt,
        ],
      );

      final pool = WorkerPool(concurrency: 4);
      final results = await pool.assembleFilesParallel(
        targetDir: targetDir,
        artifactsToUpdate: [jar1Art, jar2Art, standArt],
        targetManifest: manifest,
        inMemoryChunks: inMemoryChunks,
      );

      expect(results.length, equals(3));
      expect(results.every((r) => r.success), isTrue);

      expect(results[0].path, equals('jar1.jar'));
      expect(results[1].path, equals('jar2.jar'));
      expect(results[2].path, equals('bin/tool.txt'));

      expect(
        File(p.join(targetDir.path, 'jar1.jar')).readAsBytesSync(),
        equals(zip1),
      );
      expect(
        File(p.join(targetDir.path, 'jar2.jar')).readAsBytesSync(),
        equals(zip2),
      );
      expect(
        File(p.join(targetDir.path, 'bin/tool.txt')).readAsBytesSync(),
        equals(standaloneData),
      );
    });
  });
}
