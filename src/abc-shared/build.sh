#!/usr/bin/env bash
# Build abc-shared.
#  * Inside abc-superbuild (normal case): hands off to the superbuild's
#    build.sh, which fetches/builds the cached dependency packages first.
#    Arguments are passed through, e.g. ./build.sh --test
#  * Standalone clone: plain CMake build with ccache; dependencies must be
#    findable through CMAKE_PREFIX_PATH.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
super="$(dirname "$here")"
if [[ -x "$super/build.sh" && -f "$super/.gitmodules" ]]; then
  exec "$super/build.sh" "$@" abc-shared
fi

launcher=${ABC_COMPILER_LAUNCHER:-$(command -v ccache >/dev/null && echo ccache || echo none)}
cmake -S "$here" -B "$here/build" $(command -v ninja >/dev/null && echo -G Ninja) \
  -DCMAKE_BUILD_TYPE="${BUILD_TYPE:-Release}" \
  -DABC_COMPILER_LAUNCHER="$launcher" \
  ${CMAKE_PREFIX_PATH:+-DCMAKE_PREFIX_PATH="$CMAKE_PREFIX_PATH"}
cmake --build "$here/build" -j "${JOBS:-$(nproc)}"
