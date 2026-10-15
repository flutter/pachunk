// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// Tri-Path Content-Addressable Storage (CAS), executable normalization,
/// packfile generation, and Zero-CAS delta upgrade engine.
library;

export 'cas_storage.dart';
export 'ci/ci_manifest_builder.dart';
export 'ci/flutter_precacher.dart';
export 'ci/manifest_differ.dart';
export 'ci/manifest_pipeline_core.dart';
export 'ci/manifest_updater.dart';
export 'client/client_cas_db.dart';
export 'client/component_state.dart';
export 'client/pack_downloader.dart';
export 'client/zero_cas_engine.dart';
export 'common/archive_util.dart';
export 'common/assemble_worker_pool.dart';
export 'common/binary_partition_util.dart';
export 'common/component_filter.dart';
export 'common/fast_path_cache.dart';
export 'common/flatbuffer_reader.dart';
export 'common/index_worker_pool.dart';
export 'common/ingest_worker_pool.dart';
export 'common/manifest_converter.dart';
export 'common/manifest_flatbuffer.dart';
export 'common/off_heap_arena.dart';
export 'common/packfile.dart';
export 'common/path_filter.dart';
export 'common/progress_view.dart';
export 'common/progress_view_model.dart';
export 'common/project_profile.dart';
export 'common/sample_release_generator.dart';
export 'common/schema.dart';
export 'common/telemetry.dart';
export 'common/tracing.dart';
export 'common/upstream_artifact_sizer.dart';
export 'common/worker_pool.dart';
export 'common/yaml_profile.dart';
export 'fastcdc.dart';
export 'manifest_model.dart';
export 'profiles/flutter/flutter_profile.dart';
export 'server/pack_server.dart';
export 'tri_path_dispatcher.dart';
export 'xxh3_128.dart';
export 'zucchini_process.dart';
