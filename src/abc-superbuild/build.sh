#!/usr/bin/env bash
# abc-superbuild/build.sh — build the ABC stack with two layers of caching.
#
#   1. Package cache: dependency components (abc-shared, sub-a, sub-b, sub-c)
#      are built once per *content key* and stored as tarballs in the artifact
#      cache (a local folder or S3, see ci/cache.sh). Later builds, including
#      fresh clones and new CI jobs, download them instead of building them.
#      The key covers the component's source tree, the keys of its
#      dependencies, the toolchain and the build options, so a change to sub-b
#      automatically invalidates sub-c (which builds on sub-b) but not sub-a.
#
#   2. Compiler cache: every compile goes through ccache. abc-apps ("our"
#      code) is always built from source, but unchanged files are cache hits
#      even in a brand-new clone in a different folder.
#
# Run ./build.sh --help for options and environment variables.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ci/cache.sh
source "$ROOT/ci/cache.sh"

# ---------------------------------------------------------------------------
# Component graph. Order = build order. DEPS must list the *full* set of
# packages a component needs on CMAKE_PREFIX_PATH (keep it transitive).
# ---------------------------------------------------------------------------
COMPONENTS=(abc-shared sub-a sub-b sub-c abc-apps)
declare -A DEPS=(
  [abc-shared]=""
  [sub-a]="abc-shared"
  [sub-b]="abc-shared"
  [sub-c]="abc-shared sub-b"
  [abc-apps]="abc-shared sub-a sub-b sub-c"
)
# Paths inside a component that do NOT go into its cache key, because they are not
# compiled into or read from the installed package: runtime configs, docs, tests.
# A change there then neither rebuilds the package nor, through the key chain,
# everything that depends on it. RULE: never install an excluded path into the
# package (or let a consumer read it from there), or consumers would see stale data.
declare -A KEY_EXCLUDE=(
  [abc-shared]="config"      # configs are read from the checkout at run/deploy time
)
# Components cached as prebuilt packages. Everything else is built from source
# every time (still through ccache) because it is under active development.
PACKAGED=" ${ABC_PACKAGED:-abc-shared sub-a sub-b sub-c} "

usage() {
  cat <<'EOF'
Usage: ./build.sh [options] [component...]

Builds the named components (default: all) plus everything they depend on.
Components: abc-shared sub-a sub-b sub-c abc-apps

Options:
  --deps-only          only build/fetch the packaged dependencies
  --test               run ctest for components built from source (abc-apps)
  --build-type TYPE    CMake build type (default: Release, env BUILD_TYPE)
  -j N                 parallel jobs (default: number of CPUs)
  --no-cache           don't use the artifact cache (ccache is still used)
  --push               upload clean packages to the remote cache: those built now and those only in the
                       local tier. Meant for CI; developers use it to seed ("hot start") the shared cache.
  --no-push            never upload (this is already the default outside CI)
  --explain            print each component's cache key and what went into it, then exit
  --doctor             diagnose cache misses without building: tools, cache reachability, how
                       git sees each component, each package's key and whether it is in the cache
  --why                on a package cache miss, also show how the key differs from the
                       closest cached build of that package (env: ABC_WHY_MISS=1)
  --clean              delete _build/ and _install/ first (caches are kept)
  -h, --help           this help

Environment:
  ABC_CACHE_URL        remote artifact cache: a folder, file:///folder or s3://bucket/prefix, or "off"
                       (default: off; in GitLab CI: ./.abc-artifacts)
  ABC_LOCAL_CACHE      local tier (L1) for packages: auto (default), a folder, or off. auto = a folder
                       on a local NVMe disk if one is mounted (instance-store first), else
                       ~/.cache/abc-superbuild/artifacts. A package found there is used with no
                       network access; one downloaded from the remote is kept there. Off in CI.
  ABC_LOCAL_CACHE_MAX_GB  trim L1 to this size, least recently used first (default 20)
  ABC_LOCAL_CACHE_MIN_FREE_GB  an NVMe mount needs this much free space to be picked (default 30)
  ABC_S3_ENDPOINT      custom S3 endpoint URL (VPC endpoint, GovCloud, MinIO)
  ABC_S3_ARGS          extra aws CLI arguments, e.g. "--region us-gov-west-1"
  ABC_CACHE_PUSH       0 (default) never upload to the remote; 1 = upload newly built clean packages.
                       Set to 1 only in trusted CI (develop/nightly): the key does not cover build.sh
                       or the toolchain scripts, so a developer-built package must never be shared.
                       Packages are always stored in the local tier (L1), whatever this says.
  ABC_CCACHE_PUSH      who may write the ccache snapshot (default: same as ABC_CACHE_PUSH).
  ABC_DEFAULT_BRANCH   branch whose ccache snapshot is restored when yours has none (default: CI_DEFAULT_BRANCH,
                       else main; set it to develop in CI)
                       Snapshots are whole folders, last writer wins: let only CI write them.
  ABC_TOOLCHAIN_ID     one label replacing the OS/compiler lines of the key (fleets of
                       equivalent machines), e.g. ubuntu22-gcc11
  ABC_CACHE_EPOCH      bump to invalidate every cached package (default: 1)
  ABC_COMPILER_LAUNCHER ccache (default if installed), sccache or none
  CCACHE_DIR           ccache folder (default: ~/.cache/abc-superbuild/ccache; in GitLab CI: ./.ccache)
  ABC_CCACHE_REMOTE    1 = also restore/save the ccache folder through the artifact
                       cache (for CI runners without a GitLab cache)
  ABC_CUDA             auto (default), on or off
  ABC_CUDA_ARCHS       GPU architectures to build CUDA code for (default "75;80;86").
                       Use one value (e.g. 86) for fast dev/CI builds. Part of the cache key.
  ABC_CUDA_ARCHS_<C>   per-component override, e.g. ABC_CUDA_ARCHS_SUB_A=80
                       (for a subcontractor that ships a fixed architecture list)
  ABC_CUDA_ARCH_POLICY exact (default): a CUDA component and the CUDA components it depends on must
                       use identical architectures. subset: a consumer may target FEWER architectures
                       than its dependency was built for (e.g. dev builds sm_86 against CI's 75;80;86)
  ABC_CUDA_ARCHS_FALLBACK  with policy subset: if a CUDA package isn't cached for ABC_CUDA_ARCHS, use
                       the one built for this list (CI's full list) instead of building it
  ABC_ALLOW_ARCH_MISMATCH  1 = warn instead of failing when a CUDA component and a CUDA
                       dependency use different architectures (default 0: fail early)
  ABC_LINKER           auto (default: mold, then lld), mold, lld or default
  ABC_CMAKE_ARGS       extra CMake arguments for every component (part of the cache key)
  ABC_PACKAGED         components to cache as packages (default: "abc-shared sub-a sub-b sub-c")
EOF
}

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
BUILD_TYPE=${BUILD_TYPE:-Release}
ABC_CUDA=${ABC_CUDA:-auto}
ABC_CUDA_ARCHS=${ABC_CUDA_ARCHS:-75;80;86}
ABC_ALLOW_ARCH_MISMATCH=${ABC_ALLOW_ARCH_MISMATCH:-0}
ABC_CUDA_ARCH_POLICY=${ABC_CUDA_ARCH_POLICY:-exact}        # exact | subset
ABC_CUDA_ARCHS_FALLBACK=${ABC_CUDA_ARCHS_FALLBACK:-}       # e.g. CI's full list; used with policy "subset"
ABC_CACHE_HOME=${ABC_CACHE_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/abc-superbuild}
if [[ -n ${CI_PROJECT_DIR:-} ]]; then   # set by GitLab CI (and gitlab-ci-local)
  # In GitLab CI, keep both caches inside the checkout, where the job's
  # cache: section saves and restores them (.ccache/, .abc-artifacts/).
  # Setting ABC_CACHE_URL=s3://... moves the packages to S3 instead.
  export CCACHE_DIR=${CCACHE_DIR:-$ROOT/.ccache}
  ABC_CACHE_URL=${ABC_CACHE_URL:-$ROOT/.abc-artifacts}
  ABC_LOCAL_CACHE=${ABC_LOCAL_CACHE:-off}   # CI runners may opt in (e.g. an NVMe path on a long-lived runner)
fi
ABC_CACHE_URL=${ABC_CACHE_URL-off}
export ABC_CACHE_HOME
ABC_CACHE_PUSH=${ABC_CACHE_PUSH:-0}   # developers read; only trusted CI writes (docs/MULTI-USER.md)
ABC_CCACHE_PUSH=${ABC_CCACHE_PUSH:-$ABC_CACHE_PUSH}   # who may write ccache snapshots (see docs/MULTI-USER.md)
ABC_CACHE_EPOCH=${ABC_CACHE_EPOCH:-1}
ABC_CMAKE_ARGS=${ABC_CMAKE_ARGS:-}
ABC_CCACHE_REMOTE=${ABC_CCACHE_REMOTE:-0}
JOBS=${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}
# Build and install folders stay inside ROOT so ccache's base_dir makes every
# path relative, which is what lets a clone in another folder get cache hits.
BUILD_DIR="$ROOT/_build"
INSTALL_DIR="$ROOT/_install"

DEPS_ONLY=0 RUN_TESTS=0 CLEAN=0 EXPLAIN=0 DOCTOR=0
TARGETS=()
while (($#)); do
  case $1 in
    --deps-only) DEPS_ONLY=1 ;;
    --test) RUN_TESTS=1 ;;
    --build-type) BUILD_TYPE=$2; shift ;;
    -j) JOBS=$2; shift ;;
    -j*) JOBS=${1#-j} ;;
    --no-cache) ABC_CACHE_URL=off; ABC_LOCAL_CACHE=off ;;
    --push) ABC_CACHE_PUSH=1 ;;
    --no-push) ABC_CACHE_PUSH=0 ;;
    --explain) EXPLAIN=1 ;;
    --doctor) DOCTOR=1 ;;
    --why) ABC_WHY_MISS=1 ;;
    --clean) CLEAN=1 ;;
    -h | --help) usage; exit 0 ;;
    -*) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
    *)
      [[ -v "DEPS[$1]" ]] || { echo "unknown component: $1" >&2; exit 2; }
      TARGETS+=("$1") ;;
  esac
  shift
done

if [[ -t 1 ]]; then R=$'\e[31m' B=$'\e[1m' G=$'\e[32m' Y=$'\e[33m' C=$'\e[36m' N=$'\e[0m'; else R="" B="" G="" Y="" C="" N=""; fi
log() { printf '%s==>%s %s\n' "$B" "$N" "$*"; }
now() { date +%s.%N; }
elapsed() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }'; }

cache_init
export ABC_ROOT="$ROOT"   # used by AbcBuildDefaults.cmake for -ffile-prefix-map

# ---------------------------------------------------------------------------
# Compiler cache setup
# ---------------------------------------------------------------------------
if [[ -z ${ABC_COMPILER_LAUNCHER+x} ]]; then
  if command -v ccache >/dev/null 2>&1; then ABC_COMPILER_LAUNCHER=ccache; else ABC_COMPILER_LAUNCHER=none; fi
fi
export ABC_COMPILER_LAUNCHER
if [[ $ABC_COMPILER_LAUNCHER == ccache ]]; then
  export CCACHE_DIR=${CCACHE_DIR:-$ABC_CACHE_HOME/ccache}
  export CCACHE_BASEDIR=${CCACHE_BASEDIR:-$ROOT}
  export CCACHE_NOHASHDIR=${CCACHE_NOHASHDIR:-true}
  if [[ -z ${CCACHE_CONFIGPATH:-} && -f "$ROOT/abc-shared/config/ccache.conf" ]]; then
    export CCACHE_CONFIGPATH="$ROOT/abc-shared/config/ccache.conf"
  fi
  mkdir -p "$CCACHE_DIR"
fi

if command -v ninja >/dev/null 2>&1; then GEN_ARGS=(-G Ninja); else GEN_ARGS=(); fi

# ---------------------------------------------------------------------------
# Cache keys
# ---------------------------------------------------------------------------
# Identity of a component's source: the git tree hash when the checkout is
# clean (cheap and exact), otherwise a hash of every tracked + untracked file.
declare -A KEY MANIFEST DIRTY
# Identity of a component's source = the git *tree hash* of its content, however
# we get it, so the same code gives the same key on every machine:
#   * clean git checkout          -> HEAD's tree (cheap)
#   * local changes               -> tree of the working files, built in a throw-away repo
#                                    (such a package is not uploaded: DIRTY)
#   * no .git (transferred copy), or git refuses to read it (checkout owned by
#     another user: "dubious ownership")  -> the same tree computed from the files
# Before this, those cases produced *different key formats* for identical code, so
# they could never share a cache with each other or with CI.
declare -A SRCSTATE
tree_of_dir() { # <dir> [pathspec...] -> git tree hash of the directory's files (honours .gitignore, not user-global ignores)
  local d=$1 gd tree; shift
  gd=$(mktemp -d "${TMPDIR:-/tmp}/abc-tree.XXXXXX")
  GIT_DIR=$gd git init -q 2>/dev/null
  (cd "$d" && GIT_DIR=$gd GIT_WORK_TREE=$d git -c core.autocrlf=false -c core.safecrlf=false \
     -c core.fileMode=true -c core.excludesFile=/dev/null add -A -- . "$@" >/dev/null 2>&1) || true
  tree=$(GIT_DIR=$gd git write-tree 2>/dev/null)
  rm -rf "$gd"
  echo "$tree"
}

source_info() { # <comp>  sets _src_tree, _src_dirty and SRCSTATE[<comp>]
  local comp=$1 d="$ROOT/$1" head_tree status e excl=()
  for e in ${KEY_EXCLUDE[$comp]:-}; do excl+=(":(exclude)$e"); done
  _src_dirty=0
  if git -C "$d" rev-parse --is-inside-work-tree >/dev/null 2>&1 &&
     head_tree=$(git -C "$d" rev-parse 'HEAD:./' 2>/dev/null); then
    status=$(git -C "$d" status --porcelain --untracked-files=normal -- . ${excl[@]+"${excl[@]}"} 2>/dev/null) || status="?"
    if [[ -z $status ]]; then
      if ((${#excl[@]})); then _src_tree=$(tree_of_dir "$d" "${excl[@]}"); else _src_tree=$head_tree; fi
      SRCSTATE[$comp]="git, clean"; return
    fi
    _src_tree=$(tree_of_dir "$d" ${excl[@]+"${excl[@]}"})
    if ((${#excl[@]})) || [[ $_src_tree != "$head_tree" ]]; then _src_dirty=1; SRCSTATE[$comp]="git, LOCAL CHANGES (not uploaded)"
    else SRCSTATE[$comp]="git, clean (only file modes/ignore rules differ)"; fi
    return
  fi
  _src_tree=$(tree_of_dir "$d" ${excl[@]+"${excl[@]}"})
  if [[ -e $d/.git ]]; then
    SRCSTATE[$comp]="git UNREADABLE (checkout owned by another user? see 'git config --global --add safe.directory'); tree computed from files"
  else
    SRCSTATE[$comp]="no .git; tree computed from files"
  fi
}

find_nvcc() {
  if [[ -n ${CUDACXX:-} ]]; then echo "$CUDACXX"
  elif command -v nvcc >/dev/null 2>&1; then command -v nvcc
  elif [[ -x /usr/local/cuda/bin/nvcc ]]; then echo /usr/local/cuda/bin/nvcc
  fi
}

# ---------------------------------------------------------------------------
# CUDA architectures. Every component that contains CUDA sources is built for a
# set of GPU architectures. A follow-on component must use the same set as the
# CUDA components it depends on, otherwise device code can end up missing for
# the GPUs the final binary is expected to run on. This is checked before
# anything is built (preflight_cuda_archs) and again against what each
# installed dependency recorded about itself (verify_dep_build_info).
# ---------------------------------------------------------------------------
norm_archs() { tr ',; ' '\n\n\n\n' <<<"$1" | grep -v '^$' | sort -un | paste -sd';' -; }

declare -A ARCH_OVERRIDE   # component -> arch list of the cached package we resolved to (policy subset)
comp_archs() { # <comp> -> normalized arch list for that component
  [[ -n ${ARCH_OVERRIDE[$1]:-} ]] && { echo "${ARCH_OVERRIDE[$1]}"; return; }
  local var="ABC_CUDA_ARCHS_$(tr 'a-z-' 'A-Z_' <<<"$1")"
  norm_archs "${!var:-$ABC_CUDA_ARCHS}"
}

# archs_compatible <consumer-list> <dependency-list>
#   exact:  identical lists.   subset: every consumer architecture is in the dependency's list.
archs_compatible() {
  [[ $1 == "$2" ]] && return 0
  [[ $ABC_CUDA_ARCH_POLICY == subset ]] || return 1
  [[ -z $(comm -23 <(tr ';' '\n' <<<"$1" | sort) <(tr ';' '\n' <<<"$2" | sort)) ]]
}

has_cuda() { # <comp> -> success if the component has .cu/.cuh sources
  [[ -n $(find "$ROOT/$1" -path '*/.git' -prune -o -path '*/build' -prune -o \
    \( -name '*.cu' -o -name '*.cuh' \) -print -quit 2>/dev/null) ]]
}

cuda_active() { [[ ${ABC_CUDA,,} != off ]]; }

arch_mismatches=0
arch_msgs=()
arch_problem() { arch_msgs+=("$*"); arch_mismatches=$((arch_mismatches + 1)); }

preflight_cuda_archs() { # <components...>  fail before building anything
  cuda_active || return 0
  local c d
  arch_mismatches=0; arch_msgs=()
  for c in "$@"; do
    has_cuda "$c" || continue
    for d in ${DEPS[$c]}; do
      has_cuda "$d" || continue
      if ! archs_compatible "$(comp_archs "$c")" "$(comp_archs "$d")"; then
        arch_problem "CUDA architecture mismatch: $c would be built for sm_$(comp_archs "$c" | sed 's/;/, sm_/g')" \
          "but its dependency $d is built for sm_$(comp_archs "$d" | sed 's/;/, sm_/g') (policy: $ABC_CUDA_ARCH_POLICY)."
      fi
    done
  done
  finish_arch_check
}

verify_dep_build_info() { # <comp>  check what installed dependencies actually recorded
  cuda_active || return 0
  has_cuda "$1" || return 0
  local d f built
  arch_mismatches=0; arch_msgs=()
  for d in ${DEPS[$1]}; do
    f="$INSTALL_DIR/$d/.abc-build-info"
    [[ -f $f ]] || continue
    built=$(sed -n 's/^cuda_archs=//p' "$f")
    [[ -z $built || $built == none ]] && continue
    if ! archs_compatible "$(comp_archs "$1")" "$built"; then
      arch_problem "$d was built for sm_${built//;/, sm_} (recorded in $f)" \
        "but $1 is being built for sm_$(comp_archs "$1" | sed 's/;/, sm_/g')."
    fi
  done
  finish_arch_check
}

# A package must have been built against the dependency versions that are installed
# now (its manifest lists "dep X: <key>"). build.sh's own keys already guarantee this;
# the check protects against hand-copied or externally delivered packages built
# against different shared headers, which would link but break at run time (ODR/ABI).
verify_dep_consistency() { # <comp>
  local d dd want have f bad=0
  for d in ${DEPS[$1]}; do
    f="$INSTALL_DIR/$d/.abc-manifest"
    [[ -f $f ]] || continue
    for dd in ${DEPS[$d]}; do
      want=$(sed -n "s/^dep $dd: //p" "$f")
      have=$(cat "$INSTALL_DIR/$dd/.abc-key" 2>/dev/null || true)
      if [[ -n $want && -n $have && $want != "$have" ]]; then
        echo "${R}error:${N} $d was built against $dd $want but $dd $have is installed now (different headers/version)." >&2
        echo "  Rebuild $d against the installed $dd (delete _install/$d) or install matching versions. Nothing was built." >&2
        bad=1
      fi
    done
  done
  ((bad == 0)) || exit 4
}

finish_arch_check() {
  ((arch_mismatches)) || return 0
  local m
  if [[ $ABC_ALLOW_ARCH_MISMATCH == 1 ]]; then
    for m in "${arch_msgs[@]}"; do echo "${Y}warning:${N} $m (continuing: ABC_ALLOW_ARCH_MISMATCH=1)" >&2; done
    arch_msgs=()
    return 0
  fi
  for m in "${arch_msgs[@]}"; do echo "${R}error:${N} $m" >&2; done
  cat >&2 <<MSG
Fix: build the dependency and the follow-on components for the same architectures
(ABC_CUDA_ARCHS / ABC_CUDA_ARCHS_<COMPONENT>), use ABC_CUDA_ARCH_POLICY=subset if the consumer
may target fewer architectures than its dependency, or ABC_ALLOW_ARCH_MISMATCH=1 if the
difference is intentional. Nothing was built.
MSG
  exit 3
}

write_build_info() { # <comp> <prefix>  record how the package was built, inside the package
  local comp=$1 prefix=$2 archs=none
  if cuda_active && has_cuda "$comp" && [[ -n $(find_nvcc) ]]; then archs=$(comp_archs "$comp"); fi
  {
    echo "component=$comp"
    echo "cuda_archs=$archs"
    echo "build_type=$BUILD_TYPE"
    echo "compiler=$("${CXX:-c++}" --version 2>/dev/null | head -1)"
    echo "built_on=$(hostname 2>/dev/null || echo unknown)"
    echo "built_at=$(date -u +%FT%TZ)"
  } >"$prefix/.abc-build-info"
}

# Compiler as "<family> <version>", e.g. "gcc 13.3.0" or "clang 18.1.3". The full
# banner also carries distro patch levels and build dates, which differ between
# machines with equivalent compilers and would split the cache for no reason.
compiler_id() { # <command>
  local line family
  line=$("$1" --version 2>/dev/null | head -1) || true
  [[ -n $line ]] || { echo "none"; return; }
  if grep -qi clang <<<"$line"; then family=clang; else family=gcc; fi
  echo "$family $(grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' <<<"$line" | head -1)"
}

# What goes into every package key besides the source. Keep it to things that
# really change the output; every extra detail splits the cache between people.
# Set ABC_TOOLCHAIN_ID (e.g. "ubuntu22-gcc11-cuda12.4") to replace the OS and
# compiler lines with one label you control, for fleets of equivalent machines.
toolchain_fingerprint() {
  local nvcc osid
  nvcc=$(find_nvcc)
  if [[ -n ${ABC_TOOLCHAIN_ID:-} ]]; then
    echo "toolchain: $ABC_TOOLCHAIN_ID"
  else
    osid=$( (. /etc/os-release 2>/dev/null && echo "$ID $VERSION_ID") || uname -s)   # no point-release / pretty name
    echo "os: $osid"
    echo "arch: $(uname -m)"
    echo "cc: $(compiler_id "${CC:-cc}")"
    echo "cxx: $(compiler_id "${CXX:-c++}")"
  fi
  if [[ ${ABC_CUDA,,} != off && -n $nvcc ]]; then
    echo "nvcc: $("$nvcc" --version 2>/dev/null | tail -1)"
  else
    echo "nvcc: none"
  fi
  echo "build_type: $BUILD_TYPE"
  echo "cmake_args: $ABC_CMAKE_ARGS"
  echo "epoch: $ABC_CACHE_EPOCH"
}
TOOLCHAIN=$(toolchain_fingerprint)

compute_key() {
  local comp=$1 d m dirty=0
  [[ -n ${KEY[$comp]:-} ]] && return 0
  source_info "$comp"
  dirty=$_src_dirty
  m="component: $comp"$'\n'"source: git-tree $_src_tree"$'\n'
  [[ -n ${KEY_EXCLUDE[$comp]:-} ]] && m+="key_excludes: ${KEY_EXCLUDE[$comp]}"$'\n'
  for d in ${DEPS[$comp]}; do
    compute_key "$d"
    m+="dep $d: ${KEY[$d]}"$'\n'
    [[ ${DIRTY[$d]} == 1 ]] && dirty=1
  done
  if cuda_active && has_cuda "$comp"; then m+="cuda_archs: $(comp_archs "$comp")"$'\n'; fi
  m+=$TOOLCHAIN
  MANIFEST[$comp]=$m
  DIRTY[$comp]=$dirty
  KEY[$comp]=$(printf '%s\n' "$m" | sha256sum | cut -c1-24)
}

# ---------------------------------------------------------------------------
# Build steps
# ---------------------------------------------------------------------------
declare -A RESULT SECS

cmake_configure() { # <comp> <build-dir> [extra cmake args...]
  local comp=$1 bdir=$2 d prefixes=()
  shift 2
  for d in ${DEPS[$comp]}; do prefixes+=("$INSTALL_DIR/$d"); done
  local IFS=';'
  local prefix_path="${prefixes[*]}"
  unset IFS
  local extra=()
  if cuda_active && has_cuda "$comp"; then extra+=("-DCMAKE_CUDA_ARCHITECTURES=$(comp_archs "$comp")"); fi
  if [[ -n ${ABC_LINKER:-} ]]; then extra+=("-DABC_LINKER=$ABC_LINKER"); fi
  # shellcheck disable=SC2086  # ABC_CMAKE_ARGS is intentionally word-split
  cmake -S "$ROOT/$comp" -B "$bdir" "${GEN_ARGS[@]}" --no-warn-unused-cli \
    -DCMAKE_BUILD_TYPE="$BUILD_TYPE" \
    -DCMAKE_PREFIX_PATH="$prefix_path" \
    -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF \
    -DABC_CUDA="$ABC_CUDA" \
    -DABC_COMPILER_LAUNCHER="$ABC_COMPILER_LAUNCHER" \
    "${extra[@]}" "$@" $ABC_CMAKE_ARGS
}

# On a miss, show what differs from the most recently used cached build of the
# same package. Every package carries the manifest its key was computed from.
explain_miss() {
  local comp=$1 newest tmp
  newest=$(cache_newest "pkg/$comp") || { echo "    no earlier build of $comp in the artifact cache"; return 0; }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/abc-why.XXXXXX")
  if ABC_CACHE_NO_REFRESH=1 cache_fetch_dir "$newest" "$tmp" && [[ -f $tmp/.abc-manifest ]]; then
    echo "    closest cached build: ${newest##*/}; differences (now vs cache):"
    diff <(printf '%s\n' "${MANIFEST[$comp]}") "$tmp/.abc-manifest" | grep '^[<>]' |
      sed -e 's/^< /      now:   /' -e 's/^> /      cache: /' || true
  fi
  rm -rf "$tmp"
}

build_package() {
  local comp=$1 start key prefix
  start=$(now)
  compute_key "$comp"
  key=${KEY[$comp]}
  prefix="$INSTALL_DIR/$comp"

  if [[ -f "$prefix/.abc-key" && $(<"$prefix/.abc-key") == "$key" ]]; then
    RESULT[$comp]="up to date"; SECS[$comp]=$(elapsed "$start")
    log "$comp ${G}up to date${N} (key $key)"
    return
  fi

  rm -rf "$prefix"
  if cache_fetch_dir "pkg/$comp/$key" "$prefix"; then
    echo "$key" >"$prefix/.abc-key"
    RESULT[$comp]="cache hit"
    # --push also seeds the shared cache with clean packages that were only in the local tier.
    if [[ $ABC_CACHE_PUSH == 1 && ${DIRTY[$comp]} != 1 ]] && cache_publish "pkg/$comp/$key"; then RESULT[$comp]="cache hit (uploaded from local)"; fi
    SECS[$comp]=$(elapsed "$start")
    log "$comp ${G}cache hit${N} (key $key) in ${SECS[$comp]}s"
    return
  fi

  verify_dep_consistency "$comp"
  log "$comp ${Y}cache miss${N} (key $key), building"
  if [[ ${ABC_WHY_MISS:-0} == 1 ]]; then explain_miss "$comp"; fi
  verify_dep_build_info "$comp"
  local bdir="$BUILD_DIR/$comp"
  cmake_configure "$comp" "$bdir" -DCMAKE_INSTALL_PREFIX="$prefix"
  cmake --build "$bdir" -j "$JOBS"
  cmake --install "$bdir" >/dev/null
  printf '%s\n' "${MANIFEST[$comp]}" >"$prefix/.abc-manifest"
  write_build_info "$comp" "$prefix"

  # Always keep a copy in the local tier (so the next build on this machine is a hit);
  # upload only clean builds, and only when this run is allowed to write the remote.
  local result="built"
  if [[ ${DIRTY[$comp]} == 1 || $ABC_CACHE_PUSH != 1 ]] || ! cache_enabled; then
    local why="not uploaded"; [[ ${DIRTY[$comp]} == 1 ]] && why="local changes, not uploaded"
    if cache_has_l1 && cache_store_dir "$prefix" "pkg/$comp/$key" --local-only; then result="built (stored locally; $why)"
    elif [[ ${DIRTY[$comp]} == 1 ]]; then result="built (local changes, not uploaded)"; fi
  elif cache_store_dir "$prefix" "pkg/$comp/$key"; then result="built + uploaded"
  else result="built (upload failed)"; fi
  echo "$key" >"$prefix/.abc-key"
  RESULT[$comp]=$result; SECS[$comp]=$(elapsed "$start")
  log "$comp ${C}$result${N} in ${SECS[$comp]}s"
}

build_from_source() {
  local comp=$1 start bdir
  bdir="$BUILD_DIR/$comp"
  start=$(now)
  log "$comp building from source"
  verify_dep_consistency "$comp"
  verify_dep_build_info "$comp"
  cmake_configure "$comp" "$bdir" -DCMAKE_INSTALL_PREFIX="$INSTALL_DIR/$comp"
  cmake --build "$bdir" -j "$JOBS"
  local result="built"
  if ((RUN_TESTS)) && [[ -f "$bdir/CTestTestfile.cmake" ]]; then
    ctest --test-dir "$bdir" --output-on-failure -j "$JOBS" --output-junit ctest-junit.xml
    result="built + tested"
  fi
  RESULT[$comp]=$result; SECS[$comp]=$(elapsed "$start")
  log "$comp ${C}$result${N} in ${SECS[$comp]}s"
}

# ccache folder snapshot through the artifact cache (ABC_CCACHE_REMOTE=1).
# Snapshots are only restored when the compile-relevant toolchain matches, so a
# runner never downloads a ccache folder full of entries it cannot hit.
ccache_tool_id() {
  { grep -E '^(toolchain|os|arch|cc|cxx|nvcc|build_type):' <<<"$TOOLCHAIN"; echo "archs: $ABC_CUDA_ARCHS"; } | sha256sum | cut -c1-10
}
# Name of the ccache snapshot to read/write for this checkout: CI's ref slug, else
# the current branch. A detached HEAD has no name (git calls it "HEAD", which every
# detached checkout would share and overwrite), so it gets none: it restores the
# default branch's snapshot and writes nothing, unless ABC_CCACHE_SNAPSHOT names one.
ccache_branch() {
  if [[ -n ${ABC_CCACHE_SNAPSHOT:-} ]]; then echo "$ABC_CCACHE_SNAPSHOT"
  elif [[ -n ${CI_COMMIT_REF_SLUG:-} ]]; then echo "$CI_COMMIT_REF_SLUG"
  else git -C "$ROOT" symbolic-ref --short -q HEAD 2>/dev/null | tr '/' '-' || true; fi
}
ccache_restore() {
  [[ $ABC_CCACHE_REMOTE == 1 && $ABC_COMPILER_LAUNCHER == ccache ]] && cache_enabled || return 0
  local branch default=${ABC_DEFAULT_BRANCH:-${CI_DEFAULT_BRANCH:-main}}
  branch=$(ccache_branch)
  if { [[ -n $branch ]] && cache_fetch_dir "ccache/$(ccache_tool_id)/$branch" "$CCACHE_DIR"; } ||
     cache_fetch_dir "ccache/$(ccache_tool_id)/$default" "$CCACHE_DIR"; then
    log "ccache folder restored from artifact cache"
  fi
}
ccache_save() {
  [[ $ABC_CCACHE_REMOTE == 1 && $ABC_COMPILER_LAUNCHER == ccache && $ABC_CCACHE_PUSH == 1 ]] && cache_enabled || return 0
  local branch; branch=$(ccache_branch)
  if [[ -z $branch ]]; then log "detached HEAD: not saving a ccache snapshot (set ABC_CCACHE_SNAPSHOT=<name> to save one)"; return 0; fi
  ccache --cleanup >/dev/null 2>&1 || true
  cache_store_dir "$CCACHE_DIR" "ccache/$(ccache_tool_id)/$branch" && log "ccache folder saved to artifact cache"
}

ccache_summary() {
  [[ $ABC_COMPILER_LAUNCHER == ccache ]] || { echo "compiler cache: $ABC_COMPILER_LAUNCHER"; return; }
  local stats hits misses
  if stats=$(ccache --print-stats 2>/dev/null); then
    hits=$(awk -F'\t' '$1=="direct_cache_hit"||$1=="preprocessed_cache_hit"{s+=$2} END{print s+0}' <<<"$stats")
    misses=$(awk -F'\t' '$1=="cache_miss"{s+=$2} END{print s+0}' <<<"$stats")
    CCACHE_HITS=$hits CCACHE_MISSES=$misses
    awk -v h="$hits" -v m="$misses" 'BEGIN {
      t = h + m; printf "ccache: %d hits, %d misses (%.0f%% hit rate)\n", h, m, t ? 100 * h / t : 0 }'
  else
    ccache -s | head -5
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if ((${#TARGETS[@]} == 0)); then TARGETS=("${COMPONENTS[@]}"); fi
declare -A WANT
add_with_deps() { local d; for d in ${DEPS[$1]}; do WANT[$d]=1; done; WANT[$1]=1; }
for t in "${TARGETS[@]}"; do add_with_deps "$t"; done
SELECTED=()
for c in "${COMPONENTS[@]}"; do
  [[ -n ${WANT[$c]:-} ]] || continue
  if ((DEPS_ONLY)) && [[ $PACKAGED != *" $c "* ]]; then continue; fi
  SELECTED+=("$c")
done

# With ABC_CUDA_ARCH_POLICY=subset and ABC_CUDA_ARCHS_FALLBACK set: a CUDA package that is not
# cached for the requested architectures but IS cached for the fallback list (CI's full set)
# is used as is. Resolved in build order, so dependents' keys follow.
resolve_cuda_providers() {
  [[ $ABC_CUDA_ARCH_POLICY == subset && -n $ABC_CUDA_ARCHS_FALLBACK ]] && cuda_active && cache_any || return 0
  local c fb
  fb=$(norm_archs "$ABC_CUDA_ARCHS_FALLBACK")
  for c in "${SELECTED[@]}"; do
    [[ $PACKAGED == *" $c "* ]] && has_cuda "$c" || continue
    [[ $(comp_archs "$c") == "$fb" ]] && continue
    unset "KEY[$c]"; compute_key "$c"
    [[ -f "$INSTALL_DIR/$c/.abc-key" && $(<"$INSTALL_DIR/$c/.abc-key") == "${KEY[$c]}" ]] && continue
    cache_exists "pkg/$c/${KEY[$c]}" && continue
    ARCH_OVERRIDE[$c]=$fb; unset "KEY[$c]"; compute_key "$c"
    if cache_exists "pkg/$c/${KEY[$c]}" || [[ -f "$INSTALL_DIR/$c/.abc-key" && $(<"$INSTALL_DIR/$c/.abc-key") == "${KEY[$c]}" ]]; then
      echo "note: $c is not cached for sm_$(norm_archs "$ABC_CUDA_ARCHS" | sed 's/;/, sm_/g'); using the package built for sm_${fb//;/, sm_} (ABC_CUDA_ARCH_POLICY=subset)" >&2
    else
      unset "ARCH_OVERRIDE[$c]" "KEY[$c]"; compute_key "$c"
    fi
  done
}

doctor() {
  local c ok warn=0 st
  echo "${B}Tools${N}"
  for t in git cmake ninja ccache zstd aws mold ld.lld; do
    printf '  %-8s %s\n' "$t" "$(command -v "$t" >/dev/null 2>&1 && "$t" --version 2>&1 | head -1 | cut -c1-60 || echo "-")"
  done
  [[ -n $(find_nvcc) ]] && echo "  nvcc     $(find_nvcc)" || echo "  nvcc     - (CUDA code builds CPU-only; packages keyed 'nvcc: none')"
  if ! command -v zstd >/dev/null 2>&1; then
    echo "  ${Y}!${N} no zstd here: this machine cannot read packages written by machines that have it"; warn=1
  fi
  echo; echo "${B}Artifact cache${N}  $(cache_describe)   push=$ABC_CACHE_PUSH ccache-push=$ABC_CCACHE_PUSH"
  echo "  local tier (L1): $(cache_l1_info)"
  [[ $ABC_CACHE_PUSH == 1 && -z ${CI_PROJECT_DIR:-} ]] && echo "  ${Y}!${N} push=1 outside CI: packages built here will be shared with everyone (see docs/MULTI-USER.md)"
  if cache_enabled; then
    if cache_probe; then echo "  reachable; ${CACHE_PROBE_INFO}"; else echo "  ${R}NOT reachable${N}: ${CACHE_PROBE_INFO}"; warn=1; fi
  fi
  echo; echo "${B}Toolchain part of every key${N}"; sed 's/^/  /' <<<"$TOOLCHAIN"
  echo "  (compare this output between a machine that hits and one that misses: any differing line splits the cache)"
  echo; echo "${B}Packages${N}  (source state -> key -> in cache?)"
  for c in "${SELECTED[@]}"; do
    [[ $PACKAGED == *" $c "* ]] || continue
    compute_key "$c"
    if cache_any && cache_exists "pkg/$c/${KEY[$c]}"; then ok="${G}IN CACHE${N}"
    elif cache_any; then ok="${Y}not in cache${N}"; else ok="cache off"; fi
    printf '  %-11s %s\n              key %s  %s\n' "$c" "${SRCSTATE[$c]}" "${KEY[$c]}" "$ok"
    [[ ${SRCSTATE[$c]} == *UNREADABLE* || ${SRCSTATE[$c]} == *LOCAL* ]] && warn=1
  done
  echo; echo "${B}ccache${N}"
  if command -v ccache >/dev/null 2>&1; then
    for k in cache_dir base_dir hash_dir compiler_check sloppiness max_size; do
      printf '  %-15s %s\n' "$k" "$(ccache --show-config 2>/dev/null | sed -n "s/^(.*) $k = //p; s/^$k = //p" | head -1)"
    done
    if ! ccache --show-config 2>/dev/null | grep -q 'compiler_check = .*\(--version\|content\|string\)'; then
      echo "  ${Y}!${N} compiler_check is the default (mtime): the same compiler installed on another machine will not share cache hits"; warn=1
    fi
    ccache --show-stats 2>/dev/null | sed -n '1,8p' | sed 's/^/  /'
  fi
  echo; if ((warn)); then echo "${Y}Some findings above need attention.${N}"; else echo "${G}Nothing suspicious found.${N}"; fi
  echo "More: ci/cache-report.sh (what is in the cache and who built it), docs/MULTI-USER.md"
}

resolve_cuda_providers
if ((DOCTOR)); then doctor; exit 0; fi

if ((EXPLAIN)); then
  for c in "${SELECTED[@]}"; do
    [[ $PACKAGED == *" $c "* ]] || continue
    compute_key "$c"
    printf '%s%s%s  key %s  object pkg/%s/%s\n%s\n\n' "$B" "$c" "$N" "${KEY[$c]}" "$c" "${KEY[$c]}" "${MANIFEST[$c]}"
  done
  exit 0
fi

if ((CLEAN)); then rm -rf "$BUILD_DIR" "$INSTALL_DIR"; fi
mkdir -p "$BUILD_DIR" "$INSTALL_DIR"

preflight_cuda_archs "${SELECTED[@]}"

log "artifact cache: $(cache_describe)   compiler cache: $ABC_COMPILER_LAUNCHER${CCACHE_DIR:+ ($CCACHE_DIR)}"
TOTAL_START=$(now)
ccache_restore
[[ $ABC_COMPILER_LAUNCHER == ccache ]] && ccache --zero-stats >/dev/null

for c in "${SELECTED[@]}"; do
  if [[ $PACKAGED == *" $c "* ]]; then build_package "$c"; else build_from_source "$c"; fi
done

ccache_save
cache_trim_l1
TOTAL=$(elapsed "$TOTAL_START")

# ---------------------------------------------------------------------------
# Report (also written to _build/build-report.txt and _build/metrics.txt)
# ---------------------------------------------------------------------------
CCACHE_HITS=0 CCACHE_MISSES=0
{
  printf '\n%-12s %-38s %8s\n' component result seconds
  printf '%-12s %-38s %8s\n' ------------ -------------------------------------- --------
  for c in "${SELECTED[@]}"; do printf '%-12s %-38s %8s\n' "$c" "${RESULT[$c]}" "${SECS[$c]}"; done
  printf '%-12s %-38s %8s\n' total "" "$TOTAL"
  ccache_summary
} | tee "$BUILD_DIR/build-report.txt"
ccache_summary >/dev/null   # sets CCACHE_HITS / CCACHE_MISSES in this shell

{
  for c in "${SELECTED[@]}"; do
    printf 'abc_build_seconds{component="%s"} %s\n' "$c" "${SECS[$c]}"
  done
  printf 'abc_build_total_seconds %s\n' "$TOTAL"
  printf 'abc_ccache_hits %s\nabc_ccache_misses %s\n' "$CCACHE_HITS" "$CCACHE_MISSES"
} >"$BUILD_DIR/metrics.txt"
