#!/usr/bin/env bash
# ci/arch-profile.sh <tag>   print the ABC_CUDA_ARCHS value for <tag> from ci/arch-profiles.conf
# ci/arch-profile.sh --list  print every tag
set -euo pipefail
conf=$(dirname "${BASH_SOURCE[0]}")/arch-profiles.conf
if [[ ${1:-} == --list ]]; then grep -E '^[A-Za-z0-9_-]+=' "$conf" | cut -d= -f1; exit 0; fi
tag=${1:?usage: arch-profile.sh <tag>|--list}
val=$(grep -E "^${tag}=" "$conf" | head -1 | cut -d= -f2-) || true
[[ -n $val ]] || { echo "arch-profile: no profile '$tag' in $conf (have: $(grep -E '^[A-Za-z0-9_-]+=' "$conf" | cut -d= -f1 | tr '\n' ' '))" >&2; exit 1; }
echo "$val"
