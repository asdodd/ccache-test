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
#
# Two tiers (packages only; ccache snapshots are remote-only):
#   L1  local folder on this machine, ideally NVMe   ABC_LOCAL_CACHE=auto|/path|off
#   remote  ABC_CACHE_URL above (S3 or shared folder)
# Reads go L1 -> remote; a remote hit is copied into L1, so every package is
# downloaded at most once per machine and later builds never touch the network.
# Writes always go to L1; they go to the remote only when the caller asks for it.

cache_init() {
  local url=${ABC_CACHE_URL:-off}
  L1_ROOT=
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
  cache_resolve_l1
}

# cache_enabled = the remote tier is configured. cache_any = remote or L1.
cache_enabled() { [[ $CACHE_BACKEND != off ]]; }
cache_has_l1() { [[ -n ${L1_ROOT:-} ]]; }
cache_any() { cache_enabled || cache_has_l1; }

cache_describe() {
  local r="off"
  cache_enabled && r="$CACHE_BACKEND $CACHE_ROOT"
  if cache_has_l1; then echo "$r (local tier: $L1_ROOT)"; else echo "$r"; fi
}

# ---- L1: local tier --------------------------------------------------------
# _l1_pick_nvme   stdin: "<mountpoint> <device>" lines (as in /proc/mounts, columns swapped).
# Prints the best NVMe mount point: not a system mount, writable, with at least
# ABC_LOCAL_CACHE_MIN_FREE_GB free (default 30). AWS instance-store disks win over
# EBS-backed NVMe (they are local and fast); then the most free space.
_l1_pick_nvme() {
  local min_kb=$(( ${ABC_LOCAL_CACHE_MIN_FREE_GB:-30} * 1024 * 1024 ))
  local mp dev free blk score best="" bestscore=-1
  while read -r mp dev; do
    [[ $dev == /dev/nvme* ]] || continue
    case $mp in
      / | /boot | /boot/* | /efi | /efi/* | /usr | /usr/* | /etc | /etc/* | /var | /var/* | /home | /home/* | /opt | /opt/* | /snap/* | /nix/store) continue ;;
    esac
    [[ -d $mp && -w $mp ]] || continue
    free=$(df -Pk "$mp" 2>/dev/null | awk 'NR==2{print $4}')
    [[ -n $free ]] && (( free >= min_kb )) || continue
    score=$free
    blk=$(basename "$dev"); blk=${blk%%p[0-9]*}   # nvme1n1p1 -> nvme1n1
    if grep -qi 'instance storage' "/sys/block/$blk/device/model" 2>/dev/null; then score=$(( score + 1000000000000 )); fi
    if (( score > bestscore )); then best=$mp; bestscore=$score; fi
  done
  [[ -n $best ]] && echo "$best"
}

# Sets L1_ROOT from ABC_LOCAL_CACHE: off | auto (default) | a folder.
# auto = a folder on a local NVMe disk if there is a suitable one, else ~/.cache/abc-superbuild/artifacts.
# NVMe folders are per user (<mount>/abc-superbuild-cache/<user>) so users can't plant packages for each other.
cache_resolve_l1() {
  local v=${ABC_LOCAL_CACHE:-auto} mp
  case $v in
    off | none) L1_ROOT="" ;;
    auto)
      mp=$(awk '{print $2, $1}' "${ABC_MOUNTS_FILE:-/proc/mounts}" 2>/dev/null | _l1_pick_nvme || true)
      if [[ -n $mp ]]; then L1_ROOT="$mp/abc-superbuild-cache/$(id -un 2>/dev/null || echo user)"
      else L1_ROOT="${ABC_CACHE_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/abc-superbuild}/artifacts"; fi ;;
    *) L1_ROOT=${v%/} ;;
  esac
  # The remote is already a folder on this machine: no point in a second copy of it.
  if [[ $CACHE_BACKEND == local && -n $L1_ROOT && $(readlink -f "$CACHE_ROOT" 2>/dev/null) == "$(readlink -f "$L1_ROOT" 2>/dev/null)" ]]; then
    L1_ROOT=""
  fi
}

# Only packages live in L1; ccache snapshots are big, change often and stay remote.
_l1_applies() { cache_has_l1 && [[ $1 == pkg/* ]]; }

# _l1_put <tarball> <name> <ext>   copy a tarball into L1 atomically (best-effort: a full disk just means no L1 copy)
_l1_put() {
  local dest="$L1_ROOT/$2.$3"
  mkdir -p "$(dirname "$dest")" 2>/dev/null &&
    cp "$1" "$dest.partial.$$" 2>/dev/null &&
    mv -f "$dest.partial.$$" "$dest" 2>/dev/null || { rm -f "$dest.partial.$$" 2>/dev/null; return 1; }
}

# cache_trim_l1   keep L1 under ABC_LOCAL_CACHE_MAX_GB (default 20) by deleting least recently used packages.
# Hits touch the file, so "oldest mtime" = "least recently used".
cache_trim_l1() {
  cache_has_l1 && [[ -d $L1_ROOT/pkg ]] || return 0
  local max=$(( ${ABC_LOCAL_CACHE_MAX_GB:-20} * 1024 * 1024 * 1024 )) total=0 size mt f
  total=$(find "$L1_ROOT/pkg" -type f -name '*.tar.*' -printf '%s\n' | awk '{s+=$1} END{print s+0}')
  (( total > max )) || return 0
  while read -r mt size f; do
    (( total > max )) || break
    rm -f "$f" && total=$(( total - size ))
  done < <(find "$L1_ROOT/pkg" -type f -name '*.tar.*' -printf '%T@ %s %p\n' | sort -n)
  return 0
}

cache_l1_info() { # one line for --doctor
  cache_has_l1 || { echo "off"; return; }
  local n sz free dev
  n=$(find "$L1_ROOT/pkg" -type f -name '*.tar.*' 2>/dev/null | wc -l)
  sz=$(du -sh "$L1_ROOT" 2>/dev/null | cut -f1)
  free=$(df -Ph "$(dirname "$L1_ROOT")" 2>/dev/null | awk 'NR==2{print $4}')
  [[ -d $L1_ROOT ]] && dev=$(df -P "$L1_ROOT" 2>/dev/null | awk 'NR==2{print $1}') || dev=$(df -P "$HOME" 2>/dev/null | awk 'NR==2{print $1}')
  echo "$L1_ROOT  ($n package(s), ${sz:-0}, ${free:-?} free, device ${dev:-?}$([[ $dev == /dev/nvme* ]] && echo ' = NVMe'))"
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

# cache_store_dir <dir> <name> [--local-only]
# Pack <dir> once, store it in L1 (packages), and upload it to the remote unless
# --local-only. Returns 0 if the tier(s) it was asked to write succeeded.
cache_store_dir() {
  local dir=$1 name=$2 mode=${3:-} ext=${CACHE_EXTS[0]} tmp rc=0 want_remote=1 did=0
  [[ $mode == --local-only ]] && want_remote=0
  ((want_remote)) && ! cache_enabled && want_remote=0
  local want_l1=0; _l1_applies "$name" && want_l1=1
  ((want_remote || want_l1)) || return 1
  tmp=$(mktemp "${TMPDIR:-/tmp}/abc-cache.XXXXXX")
  _cache_pack "$dir" "$ext" >"$tmp" || rc=$?
  if ((rc == 0 && want_l1)); then _l1_put "$tmp" "$name" "$ext" && did=1 || { ((want_remote)) || rc=1; }; fi
  if ((rc == 0 && want_remote)); then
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

# cache_fetch_dir <name> <dir>   unpack <name>.<ext> into <dir>: from L1 if it is there
# (no network at all), else from the remote, keeping a copy in L1 for next time.
# Returns 1 on a miss. A remote hit refreshes the object's last-modified time (at
# most once a day, writers only) so that "prune by age" means "prune by last use".
cache_fetch_dir() {
  local name=$1 dir=$2 ext tmp err f
  if _l1_applies "$name"; then
    for ext in "${CACHE_EXTS[@]}"; do
      f="$L1_ROOT/$name.$ext"
      [[ -f $f ]] || continue
      if _cache_unpack "$ext" "$dir" <"$f"; then touch "$f" 2>/dev/null || true; return 0; fi
      echo "cache: warning: local copy $f is damaged; removing it" >&2
      rm -rf "$dir"; rm -f "$f"
    done
  fi
  cache_enabled || return 1
  for ext in "${CACHE_EXTS[@]}"; do
    case $CACHE_BACKEND in
      local)
        [[ -f "$CACHE_ROOT/$name.$ext" ]] || continue
        if _cache_unpack "$ext" "$dir" <"$CACHE_ROOT/$name.$ext"; then
          _l1_adopt "$CACHE_ROOT/$name.$ext" "$name" "$ext"
          cache_touch "$name.$ext"; return 0
        fi ;;
      s3)
        tmp=$(mktemp "${TMPDIR:-/tmp}/abc-cache.XXXXXX")
        if err=$(_cache_aws cp "$CACHE_ROOT/$name.$ext" "$tmp" 2>&1); then
          if _cache_unpack "$ext" "$dir" <"$tmp"; then
            _l1_adopt "$tmp" "$name" "$ext"
            rm -f "$tmp"; cache_touch "$name.$ext"; return 0
          fi
        elif [[ $err != *"404"* && $err != *"Not Found"* ]]; then
          echo "cache: warning: S3 download failed: $err" >&2   # auth/network problems are worth seeing
        fi
        rm -f "$tmp" ;;
    esac
  done
  # A miss that is really "the object exists but this machine cannot unpack it"
  # looks identical to a normal miss and wastes hours. Say so.
  if [[ ${CACHE_EXTS[0]} != tar.zst ]] && _cache_has "$name.tar.zst"; then
    echo "cache: warning: $name exists as .tar.zst but zstd is not installed on this machine; install zstd" >&2
  fi
  return 1
}

# cache_publish <name>   upload a package that is already in L1 to the remote, if the remote lacks it.
# Used by --push to seed the shared cache from a developer machine. Returns 0 if it uploaded.
cache_publish() {
  cache_enabled && _l1_applies "$1" || return 1
  local ext f
  for ext in "${CACHE_EXTS[@]}"; do
    f="$L1_ROOT/$1.$ext"; [[ -f $f ]] || continue
    _cache_has "$1.$ext" && return 1
    case $CACHE_BACKEND in
      local) mkdir -p "$(dirname "$CACHE_ROOT/$1.$ext")" && cp "$f" "$CACHE_ROOT/$1.$ext.partial.$$" &&
             mv -f "$CACHE_ROOT/$1.$ext.partial.$$" "$CACHE_ROOT/$1.$ext" ;;
      s3) _cache_aws cp "$f" "$CACHE_ROOT/$1.$ext" ;;
    esac && return 0
  done
  return 1
}

# Keep a copy of a package we just downloaded. Skipped for diagnostic reads (ABC_CACHE_NO_REFRESH=1).
_l1_adopt() { # <tarball> <name> <ext>
  _l1_applies "$2" && [[ ${ABC_CACHE_NO_REFRESH:-0} != 1 ]] && _l1_put "$1" "$2" "$3" || true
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
  [[ ${ABC_CACHE_PUSH:-0} == 1 ]] || return 0   # read-only users can't (and shouldn't) write to the remote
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

# _cache_has <relpath-with-extension>   success if that exact object exists
_cache_has() {
  case $CACHE_BACKEND in
    local) [[ -f "$CACHE_ROOT/$1" ]] ;;
    s3) _cache_aws_api head-object "$1" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

# cache_exists <name>   success if <name>.<any known extension> is in the cache
cache_exists() {
  local e
  if _l1_applies "$1"; then
    for e in tar.zst tar.gz; do [[ -f "$L1_ROOT/$1.$e" ]] && return 0; done
  fi
  cache_enabled || return 1
  for e in tar.zst tar.gz; do _cache_has "$1.$e" && return 0; done
  return 1
}

# cache_probe   can we reach the cache? Sets CACHE_PROBE_INFO.
cache_probe() {
  case $CACHE_BACKEND in
    local)
      if [[ -d $CACHE_ROOT ]]; then
        CACHE_PROBE_INFO="folder exists, $(find "$CACHE_ROOT/pkg" -type f 2>/dev/null | wc -l) package object(s)"
        [[ -w $CACHE_ROOT ]] || { CACHE_PROBE_INFO+=" (NOT writable)"; }
        return 0
      fi
      CACHE_PROBE_INFO="folder does not exist yet (created on first upload)"; return 0 ;;
    s3)
      local out path bucket key
      path=${CACHE_ROOT#s3://}; bucket=${path%%/*}; key=${path#*/}; [[ $key == "$path" ]] && key="" || key="$key/"
      # shellcheck disable=SC2086
      if out=$(aws ${ABC_S3_ENDPOINT:+--endpoint-url "$ABC_S3_ENDPOINT"} ${ABC_S3_ARGS:-} s3api list-objects-v2 \
                 --bucket "$bucket" --prefix "${key}pkg/" --max-keys 1000 --query 'length(Contents || `[]`)' --output text 2>&1); then
        CACHE_PROBE_INFO="bucket '$bucket' readable; $out package object(s) under ${key}pkg/ (max 1000 counted)"; return 0
      fi
      CACHE_PROBE_INFO="$(head -c 300 <<<"$out")"; return 1 ;;
  esac
  CACHE_PROBE_INFO="no cache configured"; return 1
}

# cache_list <prefix>   print "<epoch> <bytes> <relpath>" for every object under <prefix>/
cache_list() {
  cache_enabled || return 1
  local prefix=$1 path bucket key
  case $CACHE_BACKEND in
    local)
      find "$CACHE_ROOT/$prefix" -type f -printf '%T@ %s '"$prefix"'/%P\n' 2>/dev/null | sed 's/^\([0-9]*\)\.[0-9]*/\1/' ;;
    s3)
      path=${CACHE_ROOT#s3://}; bucket=${path%%/*}
      key=${path#*/}; [[ $key == "$path" ]] && key="" || key="$key/"
      # shellcheck disable=SC2086
      aws ${ABC_S3_ENDPOINT:+--endpoint-url "$ABC_S3_ENDPOINT"} ${ABC_S3_ARGS:-} s3api list-objects-v2 \
        --bucket "$bucket" --prefix "${key}${prefix}/" \
        --query 'Contents[].[LastModified,Size,Key]' --output text 2>/dev/null |
        while read -r lm size k; do
          [[ -n $k && $k != None ]] || continue
          echo "$(date -d "$lm" +%s) $size ${k#"$key"}"
        done ;;
  esac
}

# cache_read_member <relpath-with-ext> <member>   print one file from inside a cached tarball
cache_read_member() {
  local rel=$1 member=$2 tmp rc=0
  case $CACHE_BACKEND in
    local) tmp=$CACHE_ROOT/$rel ;;
    s3) tmp=$(mktemp "${TMPDIR:-/tmp}/abc-cache.XXXXXX")
        _cache_aws cp "$CACHE_ROOT/$rel" "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; } ;;
  esac
  case $rel in
    *.tar.zst) zstd -dcq <"$tmp" | tar -xO -f - "./$member" 2>/dev/null || rc=1 ;;
    *.tar.gz)  tar -xzO -f "$tmp" "./$member" 2>/dev/null || rc=1 ;;
  esac
  [[ $CACHE_BACKEND == s3 ]] && rm -f "$tmp"
  return $rc
}
