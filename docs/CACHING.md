# Cache keys, choosing a starting point, and expiry

## 1. Two caches with different rules

| | Dependency packages | ccache (compiled files) |
|---|---|---|
| What is stored | an install folder of one component (`pkg/<component>/<key>.tar.zst`) | one object file per compile, inside the ccache folder |
| Lookup | **exact key only** | per compile, by a hash of the preprocessed source + flags + compiler |
| Can an "almost matching" entry be reused? | **No.** A package is valid only for exactly its inputs. | **Yes, entry by entry.** Whatever matches is a hit; the rest is compiled. |
| Where | artifact cache (`ABC_CACHE_URL`: folder or S3) | local ccache folder; in CI, saved/restored as a snapshot |

## 2. What goes into a package key

`./build.sh --explain` prints the exact text that is hashed (the *manifest*). The manifest is also stored inside every package as `.abc-manifest`.

1. `component:` its name
2. `source:` always `git-tree <hash>`: the git tree hash of the component's content. Clean checkout: HEAD's tree. Local changes, no `.git`, or a checkout git refuses to read (owned by another user): the same kind of tree hash computed from the files, so **identical content gives an identical key however it got onto the machine**. A component with local changes is never uploaded.
3. `key_excludes:` (only where set) paths left out of the source hash, e.g. `abc-shared`'s `config`: files that are not compiled into or installed in the package. `dep <name>:` the **key** of each dependency. Keys chain: change sub-b and sub-c's key changes too, but sub-a's does not.
4. `cuda_archs:` (only components containing `.cu`/`.cuh`) the GPU architectures.
5. Toolchain, kept to what changes the output: OS id and version (no point release), CPU architecture, C and C++ compiler as `<family> <version>` (e.g. `gcc 13.3.0`), `nvcc` version, build type, extra CMake args, and `ABC_CACHE_EPOCH`. Or, if `ABC_TOOLCHAIN_ID` is set, that label instead of the OS/arch/compiler lines. Anything extra in the key splits the cache between people; see `MULTI-USER.md`.

The key is the first 24 hex characters of the SHA-256 of that text.

Several people sharing one cache: see `MULTI-USER.md` (why keys differ between machines, how to find out, and how to share ccache).

## 3. "Which hash should a new branch start from?"

**For packages: none; there is nothing to choose.** The key is computed from the checkout, so a branch automatically asks for exactly the packages that match *its* submodule commits and toolchain. If a branch changes nothing in the dependencies, its keys equal the default branch's keys, and it hits the same objects. If it changes one subcontractor, only that package and its dependents miss. Starting from "the nearest" package would mean using code that doesn't match the inputs, which is exactly what content addressing prevents.

**For ccache: start from the newest snapshot with the same toolchain.** ccache validates every entry itself, so a snapshot from any branch is *safe*; the only question is how many of its entries will hit. That depends on how many source files are unchanged, not on git ancestry, and the default branch is almost always the best guess because it is refreshed by every merge. With `ABC_CCACHE_REMOTE=1` (snapshots kept in the artifact cache), `build.sh` restores, in this order:
1. `ccache/<tool-id>/<this branch>` (the branch's own latest snapshot)
2. `ccache/<tool-id>/<default branch>`

`<tool-id>` is a short hash of the compile-relevant toolchain (OS, compilers, nvcc, build type, CUDA architectures). Snapshots made with a different compiler or architecture list have a different id and are **never restored**, since they would only cost download time and contain no usable entries.

In GitLab's own `cache:` mechanism the same idea is expressed in `.gitlab-ci.yml`: the key is `ccache-<ABC_TOOLCHAIN_TAG>-<build type>-<branch>`, falling back to the default branch's key. **Bump `ABC_TOOLCHAIN_TAG` whenever you change the build image or `ABC_CUDA_ARCHS`**, so a snapshot made with the old toolchain isn't downloaded for nothing (it would still be correct, just useless).

A detached HEAD has no branch name, so it restores the default branch's snapshot and writes none (`ABC_CCACHE_SNAPSHOT=<name>` to write one). See `BRANCHES-HEADERS-CUDA.md` for who should write what.

Practical consequences:
- Run default-branch pipelines on every merge (they refresh the snapshot new branches start from).
- Changing a compiler version or `ABC_CUDA_ARCHS` is a deliberate cold start for ccache; the first pipeline after it is slow, the next is fast.

## 4. "Why did this miss?" (is the nearest cached build incompatible?)

Run with `--why` (or `ABC_WHY_MISS=1`, handy in CI):

```
==> sub-b cache miss (key 7d4d11cc9dda895ca15e351a), building
    closest cached build: 36facd4d5c365b9dbe38eb19; differences (now vs cache):
      now:   dep abc-shared: 3bfdf532579f84064d7a5f93
      cache: dep abc-shared: 0261cb8671e6c222670f3579
      now:   build_type: Debug
      cache: build_type: Release
```

It compares the manifest you need with the manifest of the most recently *used* cached build of that package. Read the output like this:

| Differing line | Meaning | Usually |
|---|---|---|
| `source: git-tree ...` | the component's code changed | expected: someone committed |
| `dep X: ...` | a dependency changed (its own source/toolchain changed) | expected, follow the chain to the root cause |
| `os:`, `arch:`, `cc:`, `cxx:`, `nvcc:`, `toolchain:` | toolchain differs | a runner with a different image/OS: unify the images, or accept separate caches |
| `build_type:`, `cuda_archs:`, `cmake_args:` | options differ | a job/config mismatch: usually a CI variable set in one place only |
| `epoch:` | someone bumped `ABC_CACHE_EPOCH` | intentional purge |
| *"no earlier build"* | first time this package is built (or it was pruned) | nothing to fix |

If a package rebuilds although nothing visible changed, the culprit is something *unstable inside the key* (a compiler path, a version string that includes a build date, an env var). `--why` shows it.

## 5. When a key is wrong (false hits)

A false hit is worse than a miss: you get a package built from different inputs than you think. The key can only protect against inputs it contains. Not in the key by default:
- **system libraries** installed in the image (add the image tag or a library version line to `toolchain_fingerprint`)
- **environment variables** that change the build (add them to `toolchain_fingerprint`, or pass them through `ABC_CMAKE_ARGS`, which is in the key)
- **downloaded content** at configure time (CMake `FetchContent`/`file(DOWNLOAD)` without a hash). Pin it or vendor it
- **generated files that embed dates or hostnames**: avoid them, or they make keys *valid* but outputs differ per build (harmless for correctness, but ccache entries will miss)

When in doubt, bump `ABC_CACHE_EPOCH` once: it changes every key and so retires every package at once.

## 6. Expiry

| Store | What expires it |
|---|---|
| ccache folder | ccache itself, least recently used first, when it exceeds `max_size` (`abc-shared/config/ccache.conf`: 20G locally; `CCACHE_MAXSIZE=5G` in CI) |
| Packages (local folder or S3) | `ci/prune-cache.sh --days N`: deletes `pkg/` objects not used for N days. Scheduled by the `prune-cache` job (`PRUNE_CACHE=1`, `PRUNE_DAYS`) |
| ccache snapshots in the artifact cache (`ABC_CCACHE_REMOTE=1`) | not pruned by `prune-cache.sh`; give that prefix an S3 lifecycle rule (30 days) |
| GitLab `cache:` entries | GitLab's own cache expiry / the runner cache bucket's lifecycle rule |

"Used" is real: when a package is fetched, `build.sh` refreshes its last-modified time, at most once per `ABC_CACHE_REFRESH_AFTER` seconds (default one day). For S3 this is a self-copy of the object, which needs `s3:PutObject` (already in the policy). `ABC_CACHE_NO_REFRESH=1` turns refreshing off for read-only mirrors.

Safe to run any time: `ci/prune-cache.sh --dry-run --days 30` lists what would be removed. A pruned package that is needed again is simply rebuilt and uploaded again.
