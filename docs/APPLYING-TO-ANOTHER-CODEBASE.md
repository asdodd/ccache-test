# Applying this setup to another code base

This repo is a worked example. It is small and fake (five tiny libraries and an app), but every mechanism in it is the one you would use on a real C++/CMake/CUDA code base. This document is written for an agent (or person) who has been asked to reproduce the setup on another code base. Read it top to bottom once, then use the checklists.

**Goal:** a new clone, a new agent workspace or a new CI job should not rebuild everything. Dependencies that haven't changed come from a cache in seconds. Our own code recompiles only the files that changed.

**Measured on the example** (4 CPUs, no GPU): cold build 62 s; fresh clone with warm caches 0.7 s; one file edited in our code 0.8 s; one subcontractor repo updated 1.4 s (only it and what depends on it rebuild).

## 1. The ideas, in one page

| # | Idea | Where it lives here |
|---|------|---------------------|
| 1 | **Superbuild**: one parent repo with every component as a git submodule, pinned to exact commits. The parent decides build order and what is cached. | `abc-superbuild/`, `.gitmodules` (created by `setup-practice.sh`) |
| 2 | **Two kinds of components.** *Dependencies* (subcontractor code, shared libs) change rarely, so they are built once into **relocatable install packages** and cached. *Our code* changes constantly, so it is always built from source. | `PACKAGED` and `DEPS` in `build.sh` |
| 3 | **Content-addressed package keys.** A package is stored under a hash of its source, its dependencies' keys, and the toolchain/options. Same inputs, same key, a hit anywhere (any clone, any machine). Different inputs never match by accident. | `compute_key` in `build.sh`, `--explain`, `--why` |
| 4 | **ccache for every compile**, configured so a clone in a different folder still hits (relative paths, no working-dir hash, no timestamps). | `abc-shared/cmake/AbcBuildDefaults.cmake`, `abc-shared/config/ccache.conf`, ccache env in `build.sh` |
| 5 | **A pluggable cache backend**: a local folder for testing, S3 for real, switched by one variable (`ABC_CACHE_URL`). | `ci/cache.sh` |
| 6 | **Expiry by last use**, not creation: a cache hit refreshes the object's timestamp (at most once a day), and a prune job deletes what hasn't been used for N days. | `cache_touch` in `ci/cache.sh`, `ci/prune-cache.sh`, `prune-cache` job |
| 7 | **CUDA architecture consistency**: the architectures each package was built for are recorded, and a follow-on package built for different ones fails before anything is compiled. | `preflight_cuda_archs`, `verify_dep_build_info` in `build.sh`; `abc_register_cuda_dep` in `AbcBuildDefaults.cmake` |
| 8 | **CI that uses exactly the same script** as developers do. The pipeline only wires caches and artifacts around `./build.sh`. | `.gitlab-ci.yml` |
| 9 | **Measure, don't guess**: `bench.sh` replays the situations that matter (cold, fresh clone, no-op, edit, dependency update) in fresh folders with reset timestamps. | `bench.sh` |
| 10 | **Faster linking and CUDA compiles** (mold/lld, `nvcc --threads 0`, one GPU arch for dev/CI). | see `SPEED.md` |
| 11 | **Moving the whole thing into an air-gapped network** as comment-only `.py` text files, byte-exact on the way back. | `abc-transfer.py` |

Further reading in this folder: `CACHING.md` (keys, which cache to start from, what makes a key wrong, expiry), `MULTI-USER.md` (several people and machines sharing one cache; **read this before rolling out to a team**), `ROLES-AND-LOCAL-TIER.md` (CI-only writes, nightly populate job, NVMe local tier) and `BRANCHES-HEADERS-CUDA.md` (branches, detached HEADs, shared headers, GPU architecture policy) and `SPEED.md` (what else makes builds faster, and what is implemented).

## 2. Files to copy, and what to change in each

Copy these into the new superbuild, then adapt:

| File | Copy as is? | What to adapt |
|---|---|---|
| `abc-superbuild/build.sh` | mostly | `COMPONENTS`, `DEPS` (keep **transitive**), `PACKAGED`. Everything else is generic. |
| `abc-superbuild/ci/cache.sh` | yes | Nothing, unless the store isn't a folder or S3. |
| `abc-superbuild/ci/prune-cache.sh`, `ci/cache-report.sh` | yes | Nothing. |
| `abc-superbuild/bench.sh` | mostly | The two edit lines (a file in your code, a file in a dependency) and the component names it greps. |
| `abc-superbuild/.gitlab-ci.yml` | adapt | Image, runner tag, cache keys, `ABC_CACHE_URL`. |
| `abc-superbuild/ci/Dockerfile`, `runner-config.example.toml`, `iam-policy.example.json` | adapt | Base image, bucket name, endpoint. |
| `abc-shared/cmake/AbcBuildDefaults.cmake` | mostly | Keep the ccache, path-prefix, CUDA, linker and `abc_install_package` parts. **Delete `abc_add_synthetic_load`** (practice only). |
| `abc-shared/config/ccache.conf` | yes | Size. |
| `abc-transfer.py`, `setup-practice.sh` | optional | Only if you need the air-gap transfer or want a local rehearsal. |

Don't copy: the `sub-*`, `abc-apps` sources (fake code), and the `abc_add_synthetic_load(...)` calls in each `CMakeLists.txt`.

## 3. Procedure

Do these in order. Each step ends with something you can check.

### Step 0: Discovery (don't skip)
Write down, from the real code base:
1. **Components and the dependency graph.** Which repos exist, who depends on whom (direct and transitive). Draw it.
2. **Which components change often** (ours) and **which rarely** (subcontractors, shared libs). Rarely-changing ones become packages. If everything changes constantly, packaging buys little; rely on ccache.
3. **Build system per component.** Everything is CMake in this example. A component built with something else (Make, Bazel, autotools) needs a wrapper that produces an install folder; the rest still applies.
4. **Toolchain**: compilers, CMake version, CUDA toolkit, OS image. These go into the cache key.
5. **Where agents and CI run**, which store is available (S3/EFS/NFS), whether runners are persistent or fresh, and which GitLab executor (shell or docker).
6. **Absolute paths baked into builds** (`-DCONFIG_DIR="/home/..."`, `__FILE__` used for logic, generated files containing paths). Each one defeats cross-clone caching; find them now (`grep -rn "CMAKE_SOURCE_DIR\|CMAKE_BINARY_DIR\|CMAKE_CURRENT" --include=CMakeLists.txt --include=*.cmake`).

### Step 1: Make every packaged component install a relocatable CMake package
A package is unpacked in a folder that is different from where it was built, possibly on another machine. So each packaged component must:
- `install()` its headers, libraries and a CMake package config (`install(EXPORT ...)` plus `<Name>Config.cmake`). In this repo that is one call: `abc_install_package(NAME ... TARGETS ... DEPENDENCIES ...)`.
- Use `$<BUILD_INTERFACE:...>` / `$<INSTALL_INTERFACE:...>` for include directories.
- Never write an absolute build or install path into anything that is installed.
- Be consumable with `find_package(Name)` plus `CMAKE_PREFIX_PATH` alone.

**Check:** install the component to a temp folder, move the folder, build a tiny consumer against it with `-DCMAKE_PREFIX_PATH=<moved folder>`. If you can't change a subcontractor's CMake, wrap it: build it from a small `CMakeLists.txt` of your own that `add_subdirectory()`s theirs and does the install/export.

### Step 2: Create the superbuild repo
- New repo, each component a submodule with a **relative URL** (`../sub-a.git`), so the same `.gitmodules` works on GitHub, GitLab and in an air-gapped copy. All projects must live in the same GitLab group.
- Pin each submodule to a commit. Updating a subcontractor is then an ordinary commit in the superbuild, which is exactly what changes the cache key.
- Add `build.sh` and `ci/cache.sh` (and the rest of `ci/`).

**Check:** `git clone --recurse-submodules` gives a complete tree.

### Step 3: Shared CMake defaults
Put `AbcBuildDefaults.cmake` (renamed) into the shared repo and make `find_package(<shared>)` load it automatically (the generated Config file includes it). It provides:
- the compiler cache launcher for C, C++ and CUDA, switchable with `-D<PREFIX>_COMPILER_LAUNCHER=ccache|sccache|none`
- `-ffile-prefix-map=<root>/=` so the checkout location isn't embedded in objects
- optional CUDA (`auto|on|off`) with a CPU fallback, and the architecture checks
- mold/lld selection, `nvcc --threads 0`
- `abc_install_package()`

Rename the `ABC_`/`abc_` prefix to the new project's.

### Step 4: `build.sh`
Edit only the data at the top:
```bash
COMPONENTS=(...)                 # build order
declare -A DEPS=( [comp]="all transitive deps" ... )
PACKAGED=" ... "                 # components cached as packages; the rest build from source
```
**`DEPS` must be transitive.** It is used for the build order, for `CMAKE_PREFIX_PATH`, and for the cache keys. A missing dependency means a stale package gets reused when that dependency changes (the worst failure mode here: a hit that should have been a miss).

**Check:** `./build.sh --explain` prints a key and manifest per package. Change one subcontractor file: only that package's key and its dependents' keys should change.

Also set `KEY_EXCLUDE` for components whose repos carry files that are not part of the built package (runtime configs, docs, tests). Anything excluded must not be installed into the package; otherwise a change there rebuilds every dependent for nothing, or (if you exclude something that *is* installed) consumers get stale data. See `BRANCHES-HEADERS-CUDA.md`.

### Step 5: ccache
`build.sh` exports `CCACHE_BASEDIR=<checkout>`, `CCACHE_NOHASHDIR=true` and `CCACHE_CONFIGPATH=<shared>/config/ccache.conf`. Keep the build and install folders **inside** the checkout so base-dir rewriting makes paths relative.

**Check:** `./bench.sh` scenario 2 ("fresh clone, warm") should report a ccache hit rate near 100%. If it doesn't, a compile command still contains an absolute path or a timestamp (`__DATE__`/`__TIME__` are tolerated by the `sloppiness` setting; paths are not). Use `CCACHE_DEBUG=1` to see why.

### Step 6: The artifact cache backend
Develop and test with a local folder (`ABC_CACHE_URL=/some/dir`). Packages are always kept in a local tier too (`ABC_LOCAL_CACHE`, NVMe if present), and **only CI uploads**: `ABC_CACHE_PUSH` defaults to 0 and a nightly job on the develop branch fills the cache (`docs/ROLES-AND-LOCAL-TIER.md`). Switching to S3 is one variable:
```bash
ABC_CACHE_URL=s3://bucket/prefix      # AWS CLI, credentials from instance role/env/profile
ABC_S3_ENDPOINT=https://...           # VPC endpoint / GovCloud / MinIO if needed
ABC_S3_ARGS="--region us-gov-west-1"
```
Needs the `aws` CLI and `zstd` in the build image (`zstd` is optional; it falls back to gzip). IAM: everyone `s3:GetObject` and `s3:ListBucket`; only the CI role also `s3:PutObject`, `s3:DeleteObject` (`ci/iam-policy.example.json`).

**Check:** run twice with an empty bucket. The second run (with `_install` and `_build` deleted) should say `cache hit` for every package.
S3 note: a missing *bucket* looks like a missing *object* (both 404), so a typo in the bucket name shows up as "always a cache miss and nothing uploads". Permission and network errors are printed as warnings.

### Step 7: Expiry
- ccache limits itself (`max_size`).
- Packages: every cache hit refreshes the object's timestamp (once a day at most). `ci/prune-cache.sh --days 30` deletes packages not used for 30 days. Schedule it in GitLab (CI/CD > Schedules, variable `PRUNE_CACHE=1`).
- Do not rely only on an S3 lifecycle rule: it expires by creation date, so a package used every day is deleted on day 30 and rebuilt. If you must use one, make it longer (90 days) as a backstop.
- To throw everything away after a bad build: bump `ABC_CACHE_EPOCH`.

### Step 8: CUDA architectures (only if the code base has `.cu` files)
- Every CUDA component is built for `ABC_CUDA_ARCHS` (default `75;80;86`), or for its own `ABC_CUDA_ARCHS_<COMPONENT>` (for example `ABC_CUDA_ARCHS_SUB_A=80` for a subcontractor that ships one fixed list).
- The architectures are part of the cache key of every component that contains `.cu`/`.cuh` files, and are recorded inside the installed package (`.abc-build-info`, and `abc_register_cuda_dep` in its Config file).
- **Before building anything**, `build.sh` compares each CUDA component with each CUDA component it depends on and fails (exit 3) if the sets differ. Before building a component it also checks what each installed dependency recorded. `abc_enable_cuda()`/`find_package` repeat the check at CMake configure time, so a standalone build of a single repo fails early too.
- `ABC_ALLOW_ARCH_MISMATCH=1` turns the failure into a warning when the difference is deliberate.
- For fast development builds use a single architecture (`ABC_CUDA_ARCHS=86`): this alone often cuts CUDA compile time by 2-3x. To let such builds reuse CI's packages built for the full list, set `ABC_CUDA_ARCH_POLICY=subset` and `ABC_CUDA_ARCHS_FALLBACK="<CI list>"` (a consumer may target fewer, never more, architectures than its dependencies).

### Step 9: CI
Mirror `.gitlab-ci.yml`: a `deps` job (`./build.sh --deps-only`), a `build` job (`./build.sh --test`), a manual `benchmark` job, a scheduled `prune-cache` job. Rules to keep:
- `GIT_SUBMODULE_STRATEGY: recursive`, and allow the superbuild's job token in each submodule project (Settings > CI/CD > Job token permissions).
- Keep `GIT_CLONE_PATH` fixed if you use the shell executor (needs `custom_build_dir`).
- ccache and the local package folder go inside the checkout (`build.sh` does this automatically when `CI_PROJECT_DIR` is set), and are saved by the job's `cache:` section with `when: always`.
- For several runners, point the runner's `[runners.cache]` at S3 with `Shared = true`, and set `ABC_CACHE_URL=s3://...` so packages bypass GitLab's cache entirely.
- The pipeline should call `build.sh`, nothing smarter. Anything clever in YAML can't be tested locally.

**Check without GitLab:** `gitlab-ci-local --force-shell-executor --shell-isolation` runs the pipeline on a laptop. Commit a change and run it again to see the warm pipeline.

### Step 10: Benchmark and accept
Run `./bench.sh`. Accept when:
- scenario 2 (fresh clone, warm) is a small fraction of scenario 1 (cold) and shows `cache hit` for every package;
- scenario 3 (no-op) is a second or two;
- scenario 5 (a dependency changed) rebuilds only that package and its dependents;
- `./build.sh --test` passes cold and warm.

### Step 11: Air-gapped transfer
See `../README.md` ("Moving it into the airgapped GitLab"). `abc-transfer.py` converts a tree to comment-only `.py` files and back, verifying SHA-256 for each file. It handles text only; send binaries (like prebuilt images) by your approved route.

## 4. Why it is built this way

- **Packages are keyed by content, not by branch or time.** Any clone with the same inputs gets a hit and nothing else can; there is no "wrong version" to detect. Compare caches keyed by branch name, which serve stale results.
- **Our code is not packaged.** It changes on every commit, so a package would be a miss every time. ccache is the right tool there: it caches per file.
- **Build folders are not reused across clones.** CMake build trees embed absolute paths; sharing them is fragile. The *caches* are shared, never the build tree.
- **Timestamps are not trusted.** A fresh clone gives every file a new timestamp, so Make/Ninja rebuild everything; ccache and the key hashes are content-based, which is why they survive it.
- **Failing early beats failing late** (arch mismatch, missing aws CLI, wrong bucket warnings). A 40-minute build that ends in a link error is the expensive failure.
- **One script for humans and CI**, so the pipeline can be rehearsed locally.

## 5. Pitfalls checklist

| Symptom | Likely cause | Where to look |
|---|---|---|
| Fresh clone has 0% ccache hits | absolute path in a compile flag; `CCACHE_BASEDIR` not the checkout; build dir outside checkout | `CCACHE_DEBUG=1`, `ccache -s` |
| Package keeps rebuilding | something unstable is in the key (compiler path, a timestamp, `ABC_CMAKE_ARGS` differing between jobs) | `./build.sh --why` shows the differing lines |
| Package is reused when it shouldn't be | an input is *not* in the key: a missing entry in `DEPS`, an env var that changes the build, a system library version | add it to `toolchain_fingerprint` or `DEPS`; bump `ABC_CACHE_EPOCH` once to purge |
| Build passes locally, fails with a cached package | package not relocatable (absolute path inside), or built with different options than the consumer assumes | step 1 check |
| "cache miss" every run on S3, nothing uploaded | wrong bucket name (404 = miss), or no PutObject permission (warning is printed) | run `aws s3 ls` with the same credentials |
| Cache grows forever | no prune job scheduled | step 7 |
| Linking is slow after everything else got fast | ccache doesn't cache linking | `ABC_LINKER=mold`, see `SPEED.md` |
| Submodule clone fails in CI | job token not allowed in the submodule projects; relative URLs but projects in different groups | step 9 |
| GPU architecture error before the build starts | working as designed | step 8 |
| Good hit rate for you, poor across the team | keys differ between machines (toolchain details, git can't read a checkout), ccache `compiler_check`, different cache prefix, missing zstd | `./build.sh --doctor`, `ci/cache-report.sh --manifests`, `MULTI-USER.md` |

## 6. What was not verified

Be honest about this in the new project too, and test these first on the real machines:
- **CUDA compiles.** The example was built on a machine without `nvcc`, so the `.cu` files, `nvcc --threads 0` and the architecture checks against *real* CUDA packages were only exercised with simulated inputs (the checks themselves are tested; the compile is not).
- **Real AWS S3.** All S3 behaviour was tested against a local S3 emulator with the real `aws` CLI (upload, restore, refresh, prune, missing bucket).
- **The docker executor and the Dockerfile.** The CI was rehearsed with `gitlab-ci-local` using the shell executor.
- **Real GitLab:** the pipeline file passes schema validation but has not run on a GitLab server.

## 7. Practice-only parts to remove

- `abc_add_synthetic_load()` and its calls (fake slow-to-compile files, so the speed-up is visible).
- The fake sources of `abc-apps`, `sub-a`, `sub-b`, `sub-c`.
- `setup-practice.sh` (creates local bare repos to stand in for GitLab).
