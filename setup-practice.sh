#!/usr/bin/env bash
# setup-practice.sh — turn src/ into real git repos with submodules.
#
# Creates:
#   remotes/<repo>.git        bare repos, standing in for your GitLab group
#   work/abc-superbuild/      a clone of the superbuild with all submodules
#   export/abc-practice-bundles.tar.gz
#                             git bundles of every repo, for carrying into
#                             the airgapped network (see README.md)
#
# The submodule URLs are relative (../sub-a.git), so the same .gitmodules works
# here and on your GitLab, as long as all six projects sit in the same group.
# Re-running deletes and recreates remotes/, work/ and export/.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/src"
REMOTES="$HERE/remotes"
WORK="$HERE/work"
EXPORT="$HERE/export"
SUBMODULES=(abc-shared sub-a sub-b sub-c abc-apps)

# Local file:// submodule clones are blocked by default since git 2.38.
GIT=(git -c protocol.file.allow=always -c init.defaultBranch=main -c push.negotiate=false
     -c user.name="${GIT_AUTHOR_NAME:-ABC Practice}" -c user.email="${GIT_AUTHOR_EMAIL:-abc-practice@example.invalid}")

rm -rf "$REMOTES" "$WORK" "$EXPORT"
mkdir -p "$REMOTES" "$WORK" "$EXPORT"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

publish() { # <name> <dir-with-files>
  local name=$1 dir=$2
  "${GIT[@]}" -C "$dir" init -q
  "${GIT[@]}" -C "$dir" add -A
  "${GIT[@]}" -C "$dir" commit -q -m "Initial $name"
  "${GIT[@]}" init -q --bare "$REMOTES/$name.git"
  "${GIT[@]}" -C "$dir" push -q "$REMOTES/$name.git" HEAD:main
  echo "created remotes/$name.git"
}

# 1. Component repos
for name in "${SUBMODULES[@]}"; do
  cp -a "$SRC/$name" "$STAGE/$name"
  publish "$name" "$STAGE/$name"
done

# 2. Superbuild with relative submodule URLs
cp -a "$SRC/abc-superbuild" "$STAGE/abc-superbuild"
sb="$STAGE/abc-superbuild"
"${GIT[@]}" -C "$sb" init -q
"${GIT[@]}" -C "$sb" remote add origin "$REMOTES/abc-superbuild.git"   # relative URLs resolve against this
for name in "${SUBMODULES[@]}"; do
  "${GIT[@]}" -C "$sb" submodule add -q -b main "../$name.git" "$name"
done
"${GIT[@]}" -C "$sb" add -A
"${GIT[@]}" -C "$sb" commit -q -m "Initial abc-superbuild with submodules"
"${GIT[@]}" init -q --bare "$REMOTES/abc-superbuild.git"
"${GIT[@]}" -C "$sb" push -q origin HEAD:main
echo "created remotes/abc-superbuild.git"

# 3. Working clone, exactly like a developer or CI job would get it
"${GIT[@]}" clone -q --recurse-submodules "$REMOTES/abc-superbuild.git" "$WORK/abc-superbuild"
git -C "$WORK/abc-superbuild" config protocol.file.allow always   # so later "submodule update" works locally
echo "cloned work/abc-superbuild"

# 4. Bundles for the airgap transfer
mkdir -p "$STAGE/bundles"
for name in "${SUBMODULES[@]}" abc-superbuild; do
  git -C "$REMOTES/$name.git" bundle create -q "$STAGE/bundles/$name.bundle" --all
done
cp "$HERE/README.md" "$STAGE/bundles/README.md" 2>/dev/null || true
tar -C "$STAGE" -czf "$EXPORT/abc-practice-bundles.tar.gz" bundles
echo "wrote export/abc-practice-bundles.tar.gz"

cat <<EOF

Done. Try it:
  cd $WORK/abc-superbuild
  ./build.sh --test       # first run builds everything and fills the caches
  ./bench.sh              # cold vs. warm comparison
EOF
