#!/usr/bin/env bash
# bench.sh — show what the caches buy you.
#
# Runs the full build in several scenarios, each in a *separate copy* of this
# checkout (different folder, every file timestamp reset), which is what a
# fresh clone or a new CI job looks like:
#
#   1. cold                 empty caches: the "build everything" baseline
#   2. fresh clone, warm    new folder, caches from run 1
#   3. no-op rebuild        same folder as run 2, nothing changed
#   4. edit in abc-apps     one source file changed in our code
#   5. sub-b changed        new folder; sub-b + sub-c rebuild, sub-a is still a hit
#
# Uses its own temporary caches, so it never touches your real ones.
# Set ABC_BENCH_CACHE_URL (e.g. s3://bucket/abc-bench/$CI_PIPELINE_ID) to
# include the S3 transfer time in the numbers.
# Extra arguments are passed to build.sh (e.g. ./bench.sh --test).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/abc-bench.XXXXXX")
if [[ ${ABC_BENCH_KEEP:-0} != 1 ]]; then trap 'rm -rf "$WORK"' EXIT; fi

export ABC_CACHE_URL=${ABC_BENCH_CACHE_URL:-$WORK/artifacts}
export CCACHE_DIR="$WORK/ccache"
export ABC_CACHE_PUSH=1
export ABC_LOCAL_CACHE=${ABC_BENCH_LOCAL_CACHE:-off}   # never touch the real local cache
unset CCACHE_BASEDIR   # each copy sets its own

now() { date +%s.%N; }

fresh_copy() { # <dest>: copy of the checkout without build output, all mtimes reset
  mkdir -p "$1"
  tar -C "$ROOT" --exclude=./_build --exclude=./_install --exclude=./.ccache \
    --exclude=./.abc-artifacts -cf - . | tar -C "$1" -xf -
  find "$1" -exec touch {} +
}

declare -a NAMES TIMES
run() { # <name> <dir> [build.sh args...]
  local name=$1 dir=$2 start t log
  shift 2
  log="$WORK/$(echo "$name" | tr -c 'a-z0-9' '_').log"
  printf '%-24s ' "$name"
  start=$(now)
  if ! "$dir/build.sh" "$@" >"$log" 2>&1; then
    echo "FAILED, last lines of $log:"; tail -30 "$log"; exit 1
  fi
  t=$(awk -v a="$start" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }')
  NAMES+=("$name"); TIMES+=("$t")
  printf '%6ss   %s\n' "$t" "$(grep -E '^ccache:' "$log" | head -1)"
  grep -E '^(abc-shared|sub-[abc]|abc-apps) ' "$log" | sed 's/^/      /'
}

echo "bench workspace: $WORK"
echo "artifact cache:  $ABC_CACHE_URL"
echo

fresh_copy "$WORK/clone-1"
run "1 cold" "$WORK/clone-1" "$@"

fresh_copy "$WORK/clone-2"
run "2 fresh clone, warm" "$WORK/clone-2" "$@"

run "3 no-op rebuild" "$WORK/clone-2" "$@"

# real code changes (a comment-only edit would still be a ccache hit)
echo "int abc_bench_edit_$(date +%s)() { return 42; }" >>"$WORK/clone-2/abc-apps/src/pipeline.cpp"
run "4 edit in abc-apps" "$WORK/clone-2" "$@"

fresh_copy "$WORK/clone-3"
echo "int abc_bench_edit_$(date +%s)() { return 42; }" >>"$WORK/clone-3/sub-b/src/stats.cpp"
run "5 sub-b changed" "$WORK/clone-3" "$@"

{
  echo
  printf '%-24s %8s %8s\n' scenario seconds speedup
  printf '%-24s %8s %8s\n' ------------------------ -------- --------
  for i in "${!NAMES[@]}"; do
    awk -v n="${NAMES[$i]}" -v t="${TIMES[$i]}" -v c="${TIMES[0]}" \
      'BEGIN { printf "%-24s %8.1f %7.1fx\n", n, t, (t > 0 ? c / t : 0) }'
  done
} | tee "$WORK/bench-report.txt"

mkdir -p "$ROOT/_build"
cp "$WORK/bench-report.txt" "$ROOT/_build/bench-report.txt"
{
  for i in "${!NAMES[@]}"; do
    printf 'abc_bench_seconds{scenario="%s"} %s\n' "${NAMES[$i]}" "${TIMES[$i]}"
  done
} >"$ROOT/_build/bench-metrics.txt"
