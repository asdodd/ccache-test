#!/usr/bin/env bash
# ci/cache-report.sh — what is in the artifact cache, and which build setups produced it.
#
#   ci/cache-report.sh [--manifests] [--limit N]
#
# Without options: per component, how many package objects exist, total size,
# and how old the newest and oldest are.
#
# With --manifests: also reads the manifest stored inside the newest N packages
# (default 40) and counts the distinct *build setups* (OS, compiler, nvcc, build
# type, options) behind them. If one source version appears under several setups,
# the cache is being split between machines: those lines are what to unify.
#
# ABC_CACHE_URL selects the backend exactly as in build.sh.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=cache.sh
source "$HERE/cache.sh"

MANIFESTS=0 LIMIT=40
while (($#)); do
  case $1 in
    --manifests) MANIFESTS=1 ;;
    --limit) LIMIT=$2; shift ;;
    -h | --help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
if [[ -z ${ABC_CACHE_URL+x} ]]; then
  ABC_CACHE_URL=${ABC_CACHE_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/abc-superbuild}/artifacts
fi
cache_init
cache_enabled || { echo "artifact cache is off"; exit 0; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/abc-report.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
cache_list pkg | sort -k3 >"$TMP/list" || true
echo "cache: $(cache_describe)"
if [[ ! -s $TMP/list ]]; then echo "no package objects found under pkg/ (wrong ABC_CACHE_URL? nothing uploaded yet? no list permission?)"; exit 0; fi

NOW=$(date +%s)
echo
printf '%-14s %8s %10s %12s %12s\n' component objects size newest oldest
awk -v now="$NOW" '
  function age(t,  d) { d = (now - t) / 86400; return d < 1 ? sprintf("%.0fh ago", d*24) : sprintf("%.0fd ago", d) }
  { split($3, p, "/"); c = p[2]; n[c]++; sz[c] += $2; if (!(c in newest) || $1 > newest[c]) newest[c] = $1; if (!(c in oldest) || $1 < oldest[c]) oldest[c] = $1 }
  END { for (c in n) printf "%-14s %8d %8.1fMB %12s %12s\n", c, n[c], sz[c]/1048576, age(newest[c]), age(oldest[c]) }' "$TMP/list" | sort

((MANIFESTS)) || { echo; echo "(add --manifests to see which build setups produced these packages)"; exit 0; }

echo
echo "Reading manifests of the newest $LIMIT packages ..."
sort -rn "$TMP/list" | head -n "$LIMIT" | while read -r _t _s rel; do
  m=$(cache_read_member "$rel" .abc-manifest) || continue
  b=$(cache_read_member "$rel" .abc-build-info 2>/dev/null | sed -n 's/^built_on=//p') || b=""
  comp=$(sed -n 's/^component: //p' <<<"$m")
  src=$(sed -n 's/^source: //p' <<<"$m")
  setup=$(grep -E '^(toolchain|os|arch|cc|cxx|nvcc|build_type|cmake_args|epoch):' <<<"$m" | tr '\n' '|' | sed 's/|$//; s/|/ | /g')
  printf '%s\t%s\t%s\t%s\n' "$comp" "$src" "${b:-?}" "$setup"
done >"$TMP/m"

echo
echo "Distinct build setups (count, example host that built it):"
awk -F'\t' '{ c[$4]++; h[$4] = $3 } END { for (s in c) printf "%4d  %-14s %s\n", c[s], h[s], s }' "$TMP/m" | sort -rn
echo
echo "Source versions built under MORE THAN ONE setup (the cache is being split):"
awk -F'\t' '{ k = $1 "\t" $2; if (!((k, $4) in seen)) { seen[k, $4] = 1; n[k]++ } } END { for (k in n) if (n[k] > 1) printf "  %s  (%d setups)\n", k, n[k] }' "$TMP/m" | sed 's/\t/  /' | sort
echo "(none listed above = every source version was built under a single setup)"
