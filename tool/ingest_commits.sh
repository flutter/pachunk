#!/usr/bin/env bash
# Copyright 2026 The Flutter Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PACHUNK_DIR="${REPO_ROOT}/pachunk"

# Discover dart binary
DART_BIN=""
if command -v dart >/dev/null 2>&1; then
  DART_BIN="$(command -v dart)"
else
  for cand in /opt/flutter/stable/bin/dart /opt/flutter/bin/dart /usr/local/bin/dart /usr/bin/dart; do
    if [ -x "$cand" ]; then
      DART_BIN="$cand"
      break
    fi
  done
fi

if [ -n "$DART_BIN" ]; then
  DART_DIR="$(dirname "$DART_BIN")"
  if [[ ":$PATH:" != *":$DART_DIR:"* ]]; then
    export PATH="${PATH}:${DART_DIR}"
  fi
fi

if [ -z "${LIBZUCCHINI_PATH:-}" ]; then
  if [ -n "${RUNFILES_DIR:-}" ] && [ -f "${RUNFILES_DIR}/_main/zucchini/libzucchini.so" ]; then
    export LIBZUCCHINI_PATH="${RUNFILES_DIR}/_main/zucchini/libzucchini.so"
  elif [ -f "${REPO_ROOT}/bazel-bin/zucchini/libzucchini.so" ]; then
    export LIBZUCCHINI_PATH="${REPO_ROOT}/bazel-bin/zucchini/libzucchini.so"
  fi
fi

if [ -z "${LIBZSTD_PATH:-}" ]; then
  if [ -n "${RUNFILES_DIR:-}" ] && [ -f "${RUNFILES_DIR}/_main/third_party/zstd/libzstd.so" ]; then
    export LIBZSTD_PATH="${RUNFILES_DIR}/_main/third_party/zstd/libzstd.so"
  elif [ -f "${REPO_ROOT}/bazel-bin/third_party/zstd/libzstd.so" ]; then
    export LIBZSTD_PATH="${REPO_ROOT}/bazel-bin/third_party/zstd/libzstd.so"
  fi
fi

SDK_DIR="/tmp/flutter_releases/master_head"
OUTPUT_DIR="/tmp/served_releases"
COUNT=4
COUNT_SPECIFIED=false
COMPRESSION="fast"
STRATEGY="sealed"
FORCE=false
CLEAN=false
UPDATE_MODE=false
ADD_DIRS=()
ADD_FILES=()
PREFIX=""
REMOVE_ARGS=()
COMPACT=false
TRACE=false
DRY_RUN=false
EXPLICIT_REFS=()
POSITIONAL_ARGS=()

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS] [ANCHOR_REF | COMMIT_HASHES...]

Batch ingests or incrementally updates Flutter SDK git commits into release manifests and packfiles.

Options:
      --commit <REF>     Git ref, branch, or commit SHA to ingest (can specify multiple)
  -v, --version <VER>    Release version tag or string (alias for --commit)
  -n, --count <N>        Number of commits to ingest ending at the anchor ref (default: 4 when no ref is provided)
  -s, --strategy <S>     Ingestion strategy: sealed, head (default: sealed)
  -c, --compression <C>  Compression profile: fast, balanced, ultra (default: fast)
      --sdk-dir <PATH>   Flutter checkout directory (default: /tmp/flutter_releases/master_head)
  -o, --output-dir <DIR> Base output directory for manifests and packs (default: /tmp/served_releases)
      --dir <DIR>        Alias for --output-dir
  -f, --force            Force proceeding despite modified or staged files in SDK repo
      --clean            Clean untracked files (git clean -fxxd) in SDK repo before ingestion
  -u, --update           Incrementally update existing manifests/packs in-place instead of full rebuild
  -a, --add-dir <DIR>    Directory to add during --update (can specify multiple)
      --add-file <FILE>  File to add during --update (can specify multiple)
      --prefix <PATH>    Prefix for added directory in manifest
  -r, --remove <PATH>    Paths/prefixes to remove during --update (can specify multiple)
      --compact          Compact packfile during --update by garbage-collecting unreferenced chunks
  -t, --trace            Record Perfetto execution trace (.json.gz)
  -d, --dry-run          Print commands without executing them
  -h, --help             Show this help message

Behavior:
  - When specific commit SHA(s), version tag(s), or branch(es) are provided (positionally or via --commit/-v/--version) without --count,
    the script processes only those requested commit(s)/version(s).
  - When a single commit SHA or ref (e.g. 3.47.0 or HEAD) is provided with --count=N,
    the script processes N commits in chronological order, with the last one being that anchor SHA.
  - When multiple commit SHAs/refs are passed, they are processed in the order provided.
  - When no commit SHA or ref is passed, it processes the last N commits ending at HEAD (default: 4 commits).

Examples:
  $(basename "$0") 3.44.8
  $(basename "$0") --version=3.44.8
  $(basename "$0") --commit=a6d9dcd729e16d9c85a223105a4772c7dcdc613e
  $(basename "$0") --count=1
  $(basename "$0") --count=4 a6d9dcd729e16d9c85a223105a4772c7dcdc613e
  $(basename "$0") -n 3 --compression=balanced HEAD
  $(basename "$0") 3.44.8 3.44.9 3.47.0 3.47.1
  $(basename "$0") --update --add-dir=/tmp/flutter_releases/master_head/packages/flutter_tools --prefix=packages/flutter_tools 3.47.0
EOF
  exit 0
}

# Parse command line options
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--compression)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      COMPRESSION="$2"
      shift 2
      ;;
    --compression=*)
      COMPRESSION="${1#*=}"
      shift 1
      ;;
    -c=*)
      COMPRESSION="${1#*=}"
      shift 1
      ;;
    -s|--strategy)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      STRATEGY="$2"
      shift 2
      ;;
    --strategy=*)
      STRATEGY="${1#*=}"
      shift 1
      ;;
    -s=*)
      STRATEGY="${1#*=}"
      shift 1
      ;;
    -f|--force)
      FORCE=true
      shift 1
      ;;
    --clean)
      CLEAN=true
      shift 1
      ;;
    --commit)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      EXPLICIT_REFS+=("$2")
      shift 2
      ;;
    --commit=*)
      EXPLICIT_REFS+=("${1#*=}")
      shift 1
      ;;
    -v|--version)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      EXPLICIT_REFS+=("$2")
      shift 2
      ;;
    --version=*)
      EXPLICIT_REFS+=("${1#*=}")
      shift 1
      ;;
    -v=*)
      EXPLICIT_REFS+=("${1#*=}")
      shift 1
      ;;
    -n|--count)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      COUNT="$2"
      COUNT_SPECIFIED=true
      shift 2
      ;;
    --count=*)
      COUNT="${1#*=}"
      COUNT_SPECIFIED=true
      shift 1
      ;;
    -n=*)
      COUNT="${1#*=}"
      COUNT_SPECIFIED=true
      shift 1
      ;;
    -S|--sdk-dir)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      SDK_DIR="$2"
      shift 2
      ;;
    --sdk-dir=*)
      SDK_DIR="${1#*=}"
      shift 1
      ;;
    -S=*)
      SDK_DIR="${1#*=}"
      shift 1
      ;;
    -o|--output-dir|--dir)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --output-dir=*|--dir=*)
      OUTPUT_DIR="${1#*=}"
      shift 1
      ;;
    -o=*)
      OUTPUT_DIR="${1#*=}"
      shift 1
      ;;
    -u|--update)
      UPDATE_MODE=true
      shift 1
      ;;
    -a|--add-dir)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      ADD_DIRS+=("--add-dir=$2")
      shift 2
      ;;
    --add-dir=*)
      ADD_DIRS+=("$1")
      shift 1
      ;;
    -a=*)
      ADD_DIRS+=("--add-dir=${1#*=}")
      shift 1
      ;;
    --add-file)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      ADD_FILES+=("--add-file=$2")
      shift 2
      ;;
    --add-file=*)
      ADD_FILES+=("$1")
      shift 1
      ;;
    --prefix)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      PREFIX="$2"
      shift 2
      ;;
    --prefix=*)
      PREFIX="${1#*=}"
      shift 1
      ;;
    -r|--remove)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires an argument" >&2
        exit 1
      fi
      REMOVE_ARGS+=("--remove=$2")
      shift 2
      ;;
    --remove=*)
      REMOVE_ARGS+=("$1")
      shift 1
      ;;
    -r=*)
      REMOVE_ARGS+=("--remove=${1#*=}")
      shift 1
      ;;
    --compact)
      COMPACT=true
      shift 1
      ;;
    -t|--trace)
      TRACE=true
      shift 1
      ;;
    -d|--dry-run)
      DRY_RUN=true
      shift 1
      ;;
    -h|--help)
      usage
      ;;
    --)
      shift 1
      POSITIONAL_ARGS+=("$@")
      break
      ;;
    -*)
      echo "Error: Unknown option $1" >&2
      exit 1
      ;;
    *)
      POSITIONAL_ARGS+=("$1")
      shift 1
      ;;
  esac
done

if [[ ${#POSITIONAL_ARGS[@]} -gt 0 ]]; then
  EXPLICIT_REFS+=("${POSITIONAL_ARGS[@]}")
fi

if [[ "$COUNT_SPECIFIED" == true ]]; then
  if [[ ! "$COUNT" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: --count must be a positive integer, got '$COUNT'." >&2
    exit 1
  fi
  if [[ ${#EXPLICIT_REFS[@]} -gt 1 ]]; then
    echo "Error: --count cannot be combined with multiple commit/version arguments." >&2
    exit 1
  fi
fi

if [ ! -d "$SDK_DIR" ]; then
  echo "Error: SDK directory '$SDK_DIR' does not exist." >&2
  exit 1
fi

if ! git -C "$SDK_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Error: $SDK_DIR is not a git repository." >&2
  exit 1
fi

check_git_cleanliness() {
  local status_output
  status_output="$(git -C "$SDK_DIR" status --porcelain 2>/dev/null || true)"

  local has_tracked_changes=false
  local has_untracked_files=false

  if [ -n "$status_output" ]; then
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      if [[ "$line" =~ ^\?\? ]]; then
        has_untracked_files=true
      else
        has_tracked_changes=true
      fi
    done <<< "$status_output"
  fi

  if [ "$has_tracked_changes" = true ]; then
    if [ "$FORCE" = true ]; then
      echo "⚠️  Warning: Staged/modified changes detected in $SDK_DIR, but proceeding due to --force." >&2
    else
      echo "Error: Staged or modified changes detected in $SDK_DIR." >&2
      echo "Please commit, stash, or pass --force to proceed." >&2
      exit 1
    fi
  fi

  if [ "$CLEAN" = true ]; then
    echo "🧹 Cleaning untracked and ignored files in $SDK_DIR (--clean specified)..."
    if [[ "$DRY_RUN" == true ]]; then
      echo "[DRY-RUN] git -C \"$SDK_DIR\" clean -fxxd"
    else
      git -C "$SDK_DIR" clean -fxxd
    fi
  elif [ "$has_untracked_files" = true ]; then
    echo "⚠️  Warning: Untracked files detected in $SDK_DIR." >&2
    echo "   To avoid dirty artifacts in builds, consider running:" >&2
    echo "     git -C \"$SDK_DIR\" clean -fxxd" >&2
    echo "   or use an isolated worktree:" >&2
    echo "     git worktree add /tmp/flutter-release-build <tag>" >&2
  fi
}

check_git_cleanliness

if [[ "$DRY_RUN" != true && -z "$DART_BIN" ]]; then
  echo "Error: dart executable not found in PATH." >&2
  exit 1
fi

# Function to resolve git ref, tag (with/without v prefix), branch, or SHA to full commit SHA
resolve_ref() {
  local ref="$1"
  local sha=""
  if [ -z "$ref" ]; then
    return 1
  fi
  # 1. Try direct resolution as commit (handles SHAs, tags, branches, expressions like HEAD~1)
  if sha=$(git -C "$SDK_DIR" rev-parse --verify --quiet "${ref}^{commit}" 2>/dev/null); then
    echo "$sha"
    return 0
  fi
  # 2. If ref begins with "v" followed by a digit (e.g. v3.44.8), try stripping "v"
  if [[ "$ref" =~ ^v[0-9] ]]; then
    local no_v="${ref#v}"
    if sha=$(git -C "$SDK_DIR" rev-parse --verify --quiet "${no_v}^{commit}" 2>/dev/null); then
      echo "$sha"
      return 0
    fi
    for prefix in "refs/tags/" "refs/heads/" "refs/remotes/origin/" "origin/"; do
      if sha=$(git -C "$SDK_DIR" rev-parse --verify --quiet "${prefix}${no_v}^{commit}" 2>/dev/null); then
        echo "$sha"
        return 0
      fi
    done
  fi
  # 3. If ref does not begin with "v", try prepending "v" (e.g. 3.44.8 -> v3.44.8)
  if [[ ! "$ref" =~ ^v ]]; then
    local with_v="v${ref}"
    if sha=$(git -C "$SDK_DIR" rev-parse --verify --quiet "${with_v}^{commit}" 2>/dev/null); then
      echo "$sha"
      return 0
    fi
    for prefix in "refs/tags/" "refs/heads/" "refs/remotes/origin/" "origin/"; do
      if sha=$(git -C "$SDK_DIR" rev-parse --verify --quiet "${prefix}${with_v}^{commit}" 2>/dev/null); then
        echo "$sha"
        return 0
      fi
    done
  fi
  # 4. Try refs/tags/<ref>, refs/heads/<ref>, refs/remotes/origin/<ref>, or origin/<ref>
  for prefix in "refs/tags/" "refs/heads/" "refs/remotes/origin/" "origin/"; do
    if sha=$(git -C "$SDK_DIR" rev-parse --verify --quiet "${prefix}${ref}^{commit}" 2>/dev/null); then
      echo "$sha"
      return 0
    fi
  done
  return 1
}

# Pattern B Engine Change Detection:
# Checks whether a commit modified DEPS, files under engine/, or release-candidate-branch.version
did_engine_change() {
  local dir="$1"
  local commit="$2"
  local changed_files
  changed_files="$(git -C "$dir" diff-tree --no-commit-id --name-only -r --root "$commit" 2>/dev/null || true)"
  local pattern='^(DEPS|engine/.*|bin/internal/release-candidate-branch\.version)$'
  while IFS= read -r file; do
    [ -z "$file" ] && continue
    if [[ "$file" =~ $pattern ]]; then
      return 0
    fi
  done <<< "$changed_files"
  return 1
}

# Extracts engine content SHA from SDK directory or commit
extract_engine_content_sha() {
  local dir="$1"
  local commit="${2:-}"
  local sha=""
  # 1. Try bin/internal/engine.version (canonical checked-in git pin)
  if [ -f "$dir/bin/internal/engine.version" ]; then
    sha="$(cat "$dir/bin/internal/engine.version" 2>/dev/null || true)"
    sha="$(echo "$sha" | tr -d '[:space:]')"
    if [ -n "$sha" ]; then
      echo "$sha"
      return 0
    fi
  fi
  # 2. Try git show commit:bin/internal/engine.version
  if [ -n "$commit" ]; then
    sha="$(git -C "$dir" show "$commit:bin/internal/engine.version" 2>/dev/null || true)"
    sha="$(echo "$sha" | tr -d '[:space:]')"
    if [ -n "$sha" ]; then
      echo "$sha"
      return 0
    fi
  fi
  # 3. Try content_aware_hash script
  if [ -x "$dir/bin/internal/content_aware_hash.sh" ]; then
    sha="$("$dir/bin/internal/content_aware_hash.sh" 2>/dev/null || true)"
  elif [ -f "$dir/bin/internal/content_aware_hash.sh" ]; then
    sha="$(bash "$dir/bin/internal/content_aware_hash.sh" 2>/dev/null || true)"
  fi
  sha="$(echo "$sha" | tr -d '[:space:]')"
  if [ -n "$sha" ]; then
    echo "$sha"
    return 0
  fi
  # 4. Try engine_stamp.json
  if [ -f "$dir/bin/cache/engine_stamp.json" ]; then
    sha="$(grep -o '"content_hash"[[:space:]]*:[[:space:]]*"[^"]*"' "$dir/bin/cache/engine_stamp.json" 2>/dev/null | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    if [ -z "$sha" ]; then
      sha="$(grep -o '"git_revision"[[:space:]]*:[[:space:]]*"[^"]*"' "$dir/bin/cache/engine_stamp.json" 2>/dev/null | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    fi
    sha="$(echo "$sha" | tr -d '[:space:]')"
    if [ -n "$sha" ]; then
      echo "$sha"
      return 0
    fi
  fi
  # 5. Try engine.stamp
  if [ -f "$dir/bin/cache/engine.stamp" ]; then
    sha="$(cat "$dir/bin/cache/engine.stamp" 2>/dev/null || true)"
    sha="$(echo "$sha" | tr -d '[:space:]')"
    if [ -n "$sha" ]; then
      echo "$sha"
      return 0
    fi
  fi
  # 6. Try bin/cache/engine.version
  if [ -f "$dir/bin/cache/engine.version" ]; then
    sha="$(cat "$dir/bin/cache/engine.version" 2>/dev/null || true)"
    sha="$(echo "$sha" | tr -d '[:space:]')"
    if [ -n "$sha" ]; then
      echo "$sha"
      return 0
    fi
  fi
  return 1
}

hashes=()

if [[ ${#EXPLICIT_REFS[@]} -eq 0 ]]; then
  # No explicit refs: process COUNT commits ending at HEAD (default: 4)
  hashes=()
  while IFS= read -r line; do
    [ -n "$line" ] && hashes+=("$line")
  done < <(git -C "$SDK_DIR" rev-list --reverse -n "$COUNT" HEAD)
elif [[ ${#EXPLICIT_REFS[@]} -eq 1 ]]; then
  ref="${EXPLICIT_REFS[0]}"
  if ! resolved_sha="$(resolve_ref "$ref")"; then
    echo "Error: Could not resolve git ref '$ref' in $SDK_DIR." >&2
    exit 1
  fi
  if [[ "$COUNT_SPECIFIED" == true ]]; then
    # Single anchor ref with explicit --count=N
    hashes=()
    while IFS= read -r line; do
      [ -n "$line" ] && hashes+=("$line")
    done < <(git -C "$SDK_DIR" rev-list --reverse -n "$COUNT" "$resolved_sha")
  else
    # Single explicit ref without --count: process only this commit
    hashes=("$resolved_sha")
  fi
else
  # Multiple explicit refs provided: process all of them in order
  for ref in ${EXPLICIT_REFS[@]+"${EXPLICIT_REFS[@]}"}; do
    if ! resolved_sha="$(resolve_ref "$ref")"; then
      echo "Error: Could not resolve git ref '$ref' in $SDK_DIR." >&2
      exit 1
    fi
    hashes+=("$resolved_sha")
  done
fi

if [[ ${#hashes[@]} -eq 0 ]]; then
  echo "No commits found to process."
  exit 0
fi

# Ensure output directories exist if actually writing
if [[ "$DRY_RUN" != true ]]; then
  mkdir -p "$OUTPUT_DIR/manifests" "$OUTPUT_DIR/packs"
fi

echo "Found ${#hashes[@]} commit(s) to process (mode: $([ "$UPDATE_MODE" == true ] && echo "INCREMENTAL UPDATE" || echo "FULL INGEST")): "
for h in "${hashes[@]}"; do
  echo "  - $h"
done

DART_CMD="${DART_BIN:-dart}"
FLUTTER_PACK_DART="$REPO_ROOT/pachunk/bin/pachunk_pack.dart"
PACKAGE_CONFIG="$REPO_ROOT/pachunk/.dart_tool/package_config.json"

for v in "${hashes[@]}"; do
  echo ""
  if [[ "$UPDATE_MODE" == true ]]; then
    echo "🔄 [$(date +'%T')] Updating commit: $v"

    # 1. Checkout matching git commit
    if [[ "$DRY_RUN" == true ]]; then
      echo "   [DRY-RUN] Checking out git ref: $v"
      echo "   [DRY-RUN] git -C \"$SDK_DIR\" checkout -q \"$v\""
    else
      echo "   Checking out git ref: $v"
      git -C "$SDK_DIR" checkout -q "$v"
    fi

    cmd=(
      "$DART_CMD"
    )
    if [ -f "$PACKAGE_CONFIG" ]; then
      cmd+=("--packages=$PACKAGE_CONFIG")
    fi
    cmd+=(
      "$FLUTTER_PACK_DART"
      update "$v"
      --dir="$OUTPUT_DIR"
      --compression="$COMPRESSION"
      --strategy="$STRATEGY"
    )

    if [[ ${#ADD_DIRS[@]} -gt 0 ]]; then
      cmd+=("${ADD_DIRS[@]}")
    fi
    if [[ ${#ADD_FILES[@]} -gt 0 ]]; then
      cmd+=("${ADD_FILES[@]}")
    fi
    if [[ -n "$PREFIX" ]]; then
      cmd+=("--prefix=$PREFIX")
    fi
    if [[ ${#REMOVE_ARGS[@]} -gt 0 ]]; then
      cmd+=("${REMOVE_ARGS[@]}")
    fi
    if [[ "$COMPACT" == true ]]; then
      cmd+=(--compact)
    fi
    if [[ "$TRACE" == true ]]; then
      cmd+=(--trace)
    fi
  else
    echo "🚀 [$(date +'%T')] Ingesting commit: $v"
    cmd=(
      "$DART_CMD"
    )
    if [ -f "$PACKAGE_CONFIG" ]; then
      cmd+=("--packages=$PACKAGE_CONFIG")
    fi
    cmd+=(
      "$FLUTTER_PACK_DART"
      ingest "$SDK_DIR"
      -v "$v"
      --checkout="$v"
      --all-platforms
      --all-targets
      --trim
      --compression="$COMPRESSION"
      --strategy="$STRATEGY"
      -o "$OUTPUT_DIR/manifests/manifest_$v.fb.zst"
      -p "$OUTPUT_DIR/packs/$v.pack"
    )
    if [[ "$TRACE" == true ]]; then
      cmd+=(--trace)
    fi
  fi

  if [[ "$DRY_RUN" == true ]]; then
    echo "[DRY-RUN] ${cmd[*]}"
  else
    "${cmd[@]}"
  fi

  # Resolve tags or explicit version names pointing to this commit and create manifest/pack symlinks
  tag_name="$(git -C "$SDK_DIR" describe --tags --exact-match "$v" 2>/dev/null || true)"
  aliases=()
  if [ -n "$tag_name" ]; then
    aliases+=("$tag_name")
    if [[ "$tag_name" =~ ^v[0-9] ]]; then
      aliases+=("${tag_name#v}")
    elif [[ "$tag_name" =~ ^[0-9] ]]; then
      aliases+=("v${tag_name}")
    fi
  fi
  for r in ${EXPLICIT_REFS[@]+"${EXPLICIT_REFS[@]}"}; do
    if [ -n "$r" ] && [ "$r" != "$v" ]; then
      if r_sha="$(resolve_ref "$r" 2>/dev/null)"; then
        if [ "$r_sha" == "$v" ]; then
          aliases+=("$r")
          if [[ "$r" =~ ^v[0-9] ]]; then
            aliases+=("${r#v}")
          elif [[ "$r" =~ ^[0-9] ]]; then
            aliases+=("v${r}")
          fi
        fi
      fi
    fi
  done

  # Dual-Keying / Content SHA Aliasing:
  # When engine is ingested / changed (or in sealed mode), extract engine content SHA and alias
  engine_content_sha="$(extract_engine_content_sha "$SDK_DIR" "$v" || true)"
  if [ -n "$engine_content_sha" ] && [ "$engine_content_sha" != "$v" ]; then
    aliases+=("$engine_content_sha")
  fi

  unique_aliases=()
  for a in ${aliases[@]+"${aliases[@]}"}; do
    if [ -n "$a" ] && [ "$a" != "$v" ]; then
      already=false
      for u in ${unique_aliases[@]+"${unique_aliases[@]}"}; do
        if [ "$u" == "$a" ]; then
          already=true
          break
        fi
      done
      if [ "$already" == false ]; then
        unique_aliases+=("$a")
      fi
    fi
  done

  for a in ${unique_aliases[@]+"${unique_aliases[@]}"}; do
    if [[ "$DRY_RUN" == true ]]; then
      echo "   [DRY-RUN] Linking alias $a -> $v"
    else
      (
        cd "$OUTPUT_DIR/manifests" 2>/dev/null && {
          if [ -f "manifest_$v.fb.zst" ]; then
            ln -sf "manifest_$v.fb.zst" "manifest_$a.fb.zst"
          fi
          if [ -f "manifest_$v.fb" ]; then
            ln -sf "manifest_$v.fb" "manifest_$a.fb"
          fi
          if [ -f "manifest_$v.json" ]; then
            ln -sf "manifest_$v.json" "manifest_$a.json"
          fi
          if [ -f "manifest_$v.db" ]; then
            ln -sf "manifest_$v.db" "manifest_$a.db"
          fi
          if [ -f "manifest_${v}.fb_trace.json.gz" ]; then
            ln -sf "manifest_${v}.fb_trace.json.gz" "manifest_${a}.fb_trace.json.gz"
          fi
          if [ -f "manifest_${v}_trace.json.gz" ]; then
            ln -sf "manifest_${v}_trace.json.gz" "manifest_${a}_trace.json.gz"
          fi
          if [ -f "${v}_trace.json.gz" ]; then
            ln -sf "${v}_trace.json.gz" "${a}_trace.json.gz"
          fi
        }
      ) || true
      (
        cd "$OUTPUT_DIR/packs" 2>/dev/null && {
          if [ -f "$v.pack" ]; then
            ln -sf "$v.pack" "$a.pack"
          fi
        }
      ) || true
    fi
  done
done

echo ""
echo "✅ Successfully processed ${#hashes[@]} commit(s)."

