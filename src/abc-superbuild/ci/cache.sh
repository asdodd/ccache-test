# shellcheck shell=bash
# ci/cache.sh — artifact cache backend used by build.sh and bench.sh. Source it.
#
# The backend is chosen by ABC_CACHE_URL:
#   /some/dir  ./rel/dir  file:///some/dir   local folder (shared disk / NFS / EFS works too)
#   s3://bucket/prefix                       AWS S3 through the aws CLI
#   off | none                               no artifact cache
#
# S3 options:
#   ABC_S3_ENDPOINT   custom endpoint: VPC endpoint, GovCloud, MinIO, ... (adds --endpoint-url)
#   ABC_S3_ARGS       extra aws CLI args, e.g. "--region us-gov-west-1"
# Credentials come from the normal aws CLI chain (EC2 instance role, env vars, profile).
#
# Objects are tarballs: <name>.tar.zst (zstd) or <name>.tar.gz when zstd is missing.

cache_init() {
  local url=${ABC_CACHE_URL:-off}
  case $url in
    off | none)
      CACHE_BACKEND=off; CACHE_ROOT="" ;;
    s3://*)
      CACHE_BACKEND=s3; CACHE_ROOT=${url%/}
      if ! command -v aws >/dev/null 2>&1; then
        echo "cache: ABC_CACHE_URL is $url but the aws CLI is not installed" >&2
        return 1
      fi ;;
    file://*)
      CACHE_BACKEND=local; CACHE_ROOT=${url#file://}; CACHE_ROOT=${CACHE_ROOT%/} ;;
    *)
      CACHE_BACKEND=local; CACHE_ROOT=${url%/} ;;
  esac
  if command -v zstd >/dev/null 2>&1; then
    CACHE_EXTS=(tar.zst tar.gz)
  else
    CACHE_EXTS=(tar.gz)
  fi
}

cache_enabled() { [[ $CACHE_BACKEND != off ]]; }

cache_describe() {
  if cache_enabled; then echo "$CACHE_BACKEND $CACHE_ROOT"; else echo "off"; fi
}

_cache_aws() {
  # shellcheck disable=SC2086  # ABC_S3_ARGS is intentionally word-split
  aws ${ABC_S3_ENDPOINT:+--endpoint-url "$ABC_S3_ENDPOINT"} ${ABC_S3_ARGS:-} s3 "$@" --only-show-errors
}

_cache_pack() { # <dir> <ext>  -> tarball on stdout
  case $2 in
    tar.zst) tar -C "$1" -cf - . | zstd -q -T0 -3 ;;
    tar.gz)  tar -C "$1" -czf - . ;;
  esac
}

_cache_unpack() { # <ext> <dir>  <- tarball on stdin
  mkdir -p "$2"
  case $1 in
    tar.zst) zstd -dq | tar -C "$2" -xf - ;;
    tar.gz)  tar -C "$2" -xzf - ;;
  esac
}

# cache_store_dir <dir> <name>   pack <dir> and upload as <name>.<ext>
cache_store_dir() {
  cache_enabled || return 1
  local dir=$1 name=$2 ext=${CACHE_EXTS[0]} tmp rc=0
  tmp=$(mktemp "${TMPDIR:-/tmp}/abc-cache.XXXXXX")
  _cache_pack "$dir" "$ext" >"$tmp" || rc=$?
  if ((rc == 0)); then
    case $CACHE_BACKEND in
      local)
        local dest="$CACHE_ROOT/$name.$ext"
        mkdir -p "$(dirname "$dest")" &&
          cp "$tmp" "$dest.partial.$$" &&
          mv -f "$dest.partial.$$" "$dest" || rc=$?   # atomic rename: readers never see half a file
        ;;
      s3)
        _cache_aws cp "$tmp" "$CACHE_ROOT/$name.$ext" || rc=$? ;;
    esac
  fi
  rm -f "$tmp"
  return $rc
}

# cache_fetch_dir <name> <dir>   download <name>.<ext> and unpack into <dir>.
# Returns 1 on a cache miss. On a hit, refreshes the object's last-modified
# time (at most once a day) so that "prune by age" means "prune by last use",
# not "prune by creation" — a package used every day never expires.
cache_fetch_dir() {
  cache_enabled || return 1
  local name=$1 dir=$2 ext tmp err
  for ext in "${CACHE_EXTS[@]}"; do
    case $CACHE_BACKEND in
      local)
        [[ -f "$CACHE_ROOT/$name.$ext" ]] || continue
        if _cache_unpack "$ext" "$dir" <"$CACHE_ROOT/$name.$ext"; then
          cache_touch "$name.$ext"; return 0
        fi ;;
      s3)
        tmp=$(mktemp "${TMPDIR:-/tmp}/abc-cache.XXXXXX")
        if err=$(_cache_aws cp "$CACHE_ROOT/$name.$ext" "$tmp" 2>&1); then
          if _cache_unpack "$ext" "$dir" <"$tmp"; then
            rm -f "$tmp"; cache_touch "$name.$ext"; return 0
          fi
        elif [[ $err != *"404"* && $err != *"Not Found"* ]]; then
          echo "cache: warning: S3 download failed: $err" >&2   # auth/network problems are worth seeing
        fi
        rm -f "$tmp" ;;
    esac
  done
  return 1
}

# How long before a used object's timestamp is refreshed again (seconds).
# Default 1 day: refreshing on every hit would be wasteful, and prune windows
# are measured in weeks, so a day's resolution is plenty.
ABC_CACHE_REFRESH_AFTER=${ABC_CACHE_REFRESH_AFTER:-86400}
# Set ABC_CACHE_NO_REFRESH=1 to skip refresh-on-hit entirely (e.g. on a
# read-only mirror, or an S3 bucket where the role can't overwrite objects).

_cache_age() { # <relpath> -> seconds since last modified, or empty if unknown
  local rel=$1 now mtime lm
  now=$(date +%s)
  case $CACHE_BACKEND in
    local)
      mtime=$(stat -c %Y "$CACHE_ROOT/$rel" 2>/dev/null || stat -f %m "$CACHE_ROOT/$rel" 2>/dev/null) || return
      echo $((now - mtime)) ;;
    s3)
      lm=$(_cache_aws_api head-object "$rel" --query LastModified --output text 2>/dev/null) || return
      mtime=$(date -d "$lm" +%s 2>/dev/null) || return
      echo $((now - mtime)) ;;
  esac
}

# cache_touch <relpath>   bump the object's last-modified time to now, but only
# if it hasn't been refreshed within ABC_CACHE_REFRESH_AFTER seconds.
cache_touch() {
  [[ ${ABC_CACHE_NO_REFRESH:-0} == 1 ]] && return 0
  cache_enabled || return 0
  local rel=$1 age
  age=$(_cache_age "$rel")
  [[ -n $age && $age -lt $ABC_CACHE_REFRESH_AFTER ]] && return 0
  case $CACHE_BACKEND in
    local) touch "$CACHE_ROOT/$rel" 2>/dev/null || true ;;
    s3)
      # Copy the object onto itself to reset LastModified. Needs s3:PutObject
      # and s3:GetObject (already in the CI policy). Best-effort.
      _cache_aws cp "$CACHE_ROOT/$rel" "$CACHE_ROOT/$rel" \
        --metadata-directive REPLACE --metadata abc-refreshed="$(date -u +%FT%TZ)" >/dev/null 2>&1 || true ;;
  esac
}

# aws s3api helper that splits CACHE_ROOT (s3://bucket/prefix) into --bucket/--key.
_cache_aws_api() { # <api-subcommand> <relpath> [extra args...]
  local sub=$1 rel=$2; shift 2
  local path=${CACHE_ROOT#s3://} bucket key
  bucket=${path%%/*}
  key=${path#*/}; [[ $key == "$path" ]] && key="" || key="$key/"
  # shellcheck disable=SC2086
  aws ${ABC_S3_ENDPOINT:+--endpoint-url "$ABC_S3_ENDPOINT"} ${ABC_S3_ARGS:-} \
    s3api "$sub" --bucket "$bucket" --key "${key}${rel}" "$@"
}

# cache_newest <prefix>   print the name (no extension) of the most recently used
# object under <prefix>/, or return 1 if there is none. Used by build.sh --why.
cache_newest() {
  cache_enabled || return 1
  local prefix=$1 f path bucket key
  case $CACHE_BACKEND in
    local)
      f=$(ls -t "$CACHE_ROOT/$prefix"/*.tar.* 2>/dev/null | head -1)
      [[ -n $f ]] || return 1
      f=${f#"$CACHE_ROOT/"}; echo "${f%.tar.*}" ;;
    s3)
      path=${CACHE_ROOT#s3://}; bucket=${path%%/*}
      key=${path#*/}; [[ $key == "$path" ]] && key="" || key="$key/"
      # shellcheck disable=SC2086
      f=$(aws ${ABC_S3_ENDPOINT:+--endpoint-url "$ABC_S3_ENDPOINT"} ${ABC_S3_ARGS:-} s3api list-objects-v2 \
            --bucket "$bucket" --prefix "${key}${prefix}/" \
            --query 'sort_by(Contents,&LastModified)[-1].Key' --output text 2>/dev/null)
      [[ -n $f && $f != None ]] || return 1
      f=${f#"$key"}; echo "${f%.tar.*}" ;;
  esac
}
