#!/usr/bin/env bash
# ci/prune-cache.sh — delete cached dependency packages that haven't been used
# in a while. "Used" means fetched: build.sh refreshes an object's timestamp on
# every cache hit (at most once a day), so age here is time-since-last-use, not
# time-since-creation. A package built once and used daily never expires; one
# from an abandoned branch ages out.
#
#   ci/prune-cache.sh [--days N] [--dry-run]
#
# ABC_CACHE_URL selects the backend, exactly as in build.sh:
#   a folder / file://folder   local prune
#   s3://bucket/prefix         S3 prune (needs s3:ListBucket + s3:DeleteObject)
#
# Only the pkg/ tree is pruned. The ccache/ tree (the snapshot of the whole
# ccache folder) is left alone: ccache manages its own size with max_size, and
# GitLab's own cache expiry covers the ccache folder in CI.
#
# For S3 you can also just set a bucket lifecycle rule (see the example below),
# but that prunes by *creation* date and so re-downloads or rebuilds a still-used
# package every N days. This script prunes by last use and avoids that.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=cache.sh
source "$HERE/cache.sh"

DAYS=30
DRY_RUN=0
while (($#)); do
  case $1 in
    --days) DAYS=$2; shift ;;
    --dry-run) DRY_RUN=1 ;;
    -h | --help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

# Same default as build.sh: ~/.cache/abc-superbuild/artifacts. In GitLab CI with
# no ABC_CACHE_URL the packages live inside GitLab's own cache, which GitLab
# expires itself, so there is nothing for this script to prune.
if [[ -z ${ABC_CACHE_URL+x} ]]; then
  if [[ -n ${CI_PROJECT_DIR:-} ]]; then
    echo "prune: ABC_CACHE_URL is not set, so packages are in GitLab's job cache (expired by GitLab). Nothing to do."
    echo "prune: set ABC_CACHE_URL=s3://bucket/prefix (or a shared folder) to use this job."
    exit 0
  fi
  ABC_CACHE_HOME=${ABC_CACHE_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/abc-superbuild}
  ABC_CACHE_URL=$ABC_CACHE_HOME/artifacts
fi
cache_init
cache_enabled || { echo "prune: artifact cache is off (ABC_CACHE_URL=$ABC_CACHE_URL)"; exit 0; }

CUTOFF=$(( $(date +%s) - DAYS * 86400 ))
echo "prune: backend $(cache_describe), removing pkg/ objects unused for > $DAYS days"
[[ $DRY_RUN == 1 ]] && echo "prune: DRY RUN, nothing will be deleted"

removed=0 kept=0
act() { # <human path> <delete command...>
  local what=$1; shift
  if [[ $DRY_RUN == 1 ]]; then
    echo "would remove $what"
  else
    "$@" && echo "removed $what"
  fi
  removed=$((removed + 1))
}

case $CACHE_BACKEND in
  local)
    while IFS= read -r -d '' f; do
      mtime=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)
      if (( mtime < CUTOFF )); then act "${f#"$CACHE_ROOT"/}" rm -f "$f"; else kept=$((kept + 1)); fi
    done < <(find "$CACHE_ROOT/pkg" -type f -print0 2>/dev/null)
    ;;
  s3)
    path=${CACHE_ROOT#s3://}; bucket=${path%%/*}
    prefix=${path#*/}; [[ $prefix == "$path" ]] && prefix="pkg/" || prefix="$prefix/pkg/"
    # List every object with its LastModified, then delete the old ones.
    while read -r lm key; do
      [[ -z $key ]] && continue
      mtime=$(date -d "$lm" +%s 2>/dev/null || echo 0)
      if (( mtime < CUTOFF )); then
        # shellcheck disable=SC2086
        act "s3://$bucket/$key" aws ${ABC_S3_ENDPOINT:+--endpoint-url "$ABC_S3_ENDPOINT"} ${ABC_S3_ARGS:-} \
          s3api delete-object --bucket "$bucket" --key "$key"
      else
        kept=$((kept + 1))
      fi
    done < <(
      # shellcheck disable=SC2086
      aws ${ABC_S3_ENDPOINT:+--endpoint-url "$ABC_S3_ENDPOINT"} ${ABC_S3_ARGS:-} \
        s3api list-objects-v2 --bucket "$bucket" --prefix "$prefix" \
        --query 'Contents[].[LastModified,Key]' --output text 2>/dev/null)
    ;;
esac

echo "prune: $removed removed, $kept kept"
