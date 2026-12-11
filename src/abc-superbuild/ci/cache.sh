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
# Returns 1 on a cache miss.
cache_fetch_dir() {
  cache_enabled || return 1
  local name=$1 dir=$2 ext tmp err
  for ext in "${CACHE_EXTS[@]}"; do
    case $CACHE_BACKEND in
      local)
        [[ -f "$CACHE_ROOT/$name.$ext" ]] || continue
        _cache_unpack "$ext" "$dir" <"$CACHE_ROOT/$name.$ext" && return 0 ;;
      s3)
        tmp=$(mktemp "${TMPDIR:-/tmp}/abc-cache.XXXXXX")
        if err=$(_cache_aws cp "$CACHE_ROOT/$name.$ext" "$tmp" 2>&1); then
          _cache_unpack "$ext" "$dir" <"$tmp" && { rm -f "$tmp"; return 0; }
        elif [[ $err != *"404"* && $err != *"Not Found"* ]]; then
          echo "cache: warning: S3 download failed: $err" >&2   # auth/network problems are worth seeing
        fi
        rm -f "$tmp" ;;
    esac
  done
  return 1
}
