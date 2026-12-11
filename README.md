# ABC superbuild caching practice

A practice setup for speeding up a multi-repo C++/CUDA build with CMake: subcontractor repos as
git submodules, prebuilt packages cached locally or in S3, ccache for every compile, and a GitLab
pipeline that uses the same caches.

On the test machine, a cold build takes about 62s, and a fresh clone with warm caches takes 0.7s.

**Documentation** (`docs/`):
- [APPLYING-TO-ANOTHER-CODEBASE.md](docs/APPLYING-TO-ANOTHER-CODEBASE.md): the ideas in this repo as step-by-step instructions for reproducing them on a different code base (written for an agent)
- [CACHING.md](docs/CACHING.md): how cache keys work, which cache a new branch starts from, why a package missed, expiry
- [SPEED.md](docs/SPEED.md): what else makes the build faster, and what's implemented

## What's in here

```
src/                      the six repos, as plain folders
  abc-superbuild/         build.sh, bench.sh, .gitlab-ci.yml, ci/  (see its README.md)
  abc-shared/             shared headers, configs, CMake defaults (ccache, CUDA, packaging)
  abc-apps/               "our" code: C++ and CUDA, tests
  sub-a/                  subcontractor: C++ and CUDA
  sub-b/                  subcontractor: C++
  sub-c/                  subcontractor: C++, depends on sub-b
setup-practice.sh         turns src/ into real git repos with submodules
abc-transfer.py           comment-only .py encode/decode, for the air-gap transfer
docs/                     the guides listed above
CLAUDE.md                 orientation for an agent working in this repo
```

## Try it locally

Needs: git, CMake 3.21 or newer, a C++17 compiler, ninja (optional), ccache, zstd (optional),
and nvcc (optional; without it the CUDA code falls back to CPU).

```bash
./setup-practice.sh
cd work/abc-superbuild
./build.sh --test
./bench.sh
```

`setup-practice.sh` creates:

- `remotes/*.git`: bare repos standing in for your GitLab group
- `work/abc-superbuild`: a clone with submodules
- `export/abc-practice-bundles.tar.gz`: git bundles of every repo (binary: for networks that allow binary transfers; otherwise use `abc-transfer.py` as described below)

## Moving it into the airgapped GitLab

`abc-transfer.py` carries the tree across as plain text. `encode` turns every file `X` into `X.py` in which
**every line is a comment** (`# ` + the original line), and records a SHA-256 per file plus a manifest.
`decode` restores the exact bytes and the executable bits, and refuses to write anything if a hash,
line count or the manifest doesn't match. Text files only: binaries are reported, never silently dropped.
Encoded files are readable as they are, so a reviewer sees the real content.

**On the connected side**

```bash
python3 abc-transfer.py selftest                                  # sanity check of the tool itself
python3 abc-transfer.py encode . ../abc-encoded \
        --exclude remotes --exclude work --exclude export         # .git, _build, caches are skipped by default
python3 abc-transfer.py check ../abc-encoded                      # all hashes OK, every file comment-only
```

Transfer `../abc-encoded/` (and `abc-transfer.py`, which is a .py already). If you'd rather send the tool encoded too,
decode it on the other side with plain shell, no Python needed:

```bash
sed -n '/^# ---/,$p' abc-transfer.py.py | tail -n +2 | sed 's/^# \{0,1\}//' > abc-transfer.py
```

**On the high side**

```bash
python3 abc-transfer.py check  abc-encoded            # catches anything altered in transit
python3 abc-transfer.py decode abc-encoded abc-practice
cd abc-practice && ./setup-practice.sh                 # builds the six repos + submodules under remotes/
```

Then create six empty projects **in the same GitLab group** (`abc-superbuild`, `abc-shared`, `abc-apps`, `sub-a`, `sub-b`,
`sub-c`; they must share a group because `.gitmodules` uses relative URLs like `../sub-a.git`) and push each:

```bash
for r in abc-shared abc-apps sub-a sub-b sub-c abc-superbuild; do
  git -C remotes/$r.git push --mirror "https://<gitlab>/<group>/$r.git"
done
```

Remaining one-time setup:
1. In each submodule project: **Settings > CI/CD > Job token permissions**, allow `abc-superbuild`.
2. Build `ci/Dockerfile` on the connected side, push the image to your internal registry, set `ABC_CI_IMAGE` in `.gitlab-ci.yml`.
3. Set the CI/CD variable `ABC_CACHE_URL=s3://<bucket>/abc-superbuild` once the runners have an instance role with the
   permissions in `ci/iam-policy.example.json`, and schedule the `prune-cache` job (variable `PRUNE_CACHE=1`).

If changes made on the high side need to come back out, `encode` works there too.

## Simulating the GitLab pipeline locally

[gitlab-ci-local](https://github.com/firecow/gitlab-ci-local) runs `.gitlab-ci.yml` without a GitLab
server, including the `cache:` sections, artifacts and `needs:`. It's an npm package, so it can be
mirrored into the airgapped network. It also needs `rsync`.

```bash
npm install -g gitlab-ci-local
cd work/abc-superbuild
gitlab-ci-local --force-shell-executor --shell-isolation             # deps + build
gitlab-ci-local --force-shell-executor --shell-isolation benchmark   # the manual job
```

`--shell-isolation` gives each job its own clean folder, like a real runner. Caches are kept in
`.gitlab-ci-local/cache/` between runs, so commit a change and run it again to see the warm pipeline.
Results on the test machine: cold pipeline 1.1 min; after an abc-apps commit 4.1 s (1 file
recompiled); after a sub-b update 3.9 s (sub-b and sub-c rebuilt, sub-a and abc-shared from cache).
