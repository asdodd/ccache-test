# abc-superbuild

Builds the ABC stack (C++ and CUDA, CMake) from its submodules, with two cache layers so a new
clone, a new agent workspace or a new CI job doesn't rebuild everything.

| Submodule    | What it is                         | Depends on          | How it's built                |
|--------------|------------------------------------|---------------------|-------------------------------|
| `abc-shared` | shared headers, configs, CMake defaults | none           | cached package                |
| `sub-a`      | subcontractor lib, C++ and CUDA    | abc-shared          | cached package                |
| `sub-b`      | subcontractor lib, C++             | abc-shared          | cached package                |
| `sub-c`      | subcontractor lib, C++             | abc-shared, sub-b   | cached package                |
| `abc-apps`   | our apps, C++ and CUDA             | all of the above    | from source, through ccache   |

## Quick start

```bash
git clone --recurse-submodules <gitlab>/abc/abc-superbuild.git
cd abc-superbuild
./build.sh --test
```

The first build compiles everything and fills the caches. After that, any clone on the same machine
(or any machine pointed at the same S3 cache) gets the dependencies in seconds and only recompiles
what changed.

```bash
./build.sh --help       # all options
./build.sh --explain    # show each package's cache key and what went into it
./bench.sh              # measure cold vs. warm builds
```

Each submodule also has its own `build.sh`. Inside the superbuild, it hands off to the
superbuild's `build.sh`, so `cd sub-c && ./build.sh` builds abc-shared, sub-b and sub-c using
the caches.

## How the caching works

### Layer 1: prebuilt dependency packages

For each packaged component, `build.sh` computes a **key**, a hash of:

- the component's source: its git tree hash, or a hash of every file if it has local changes
- the keys of everything it depends on, so a change in sub-b also changes sub-c's key, but not sub-a's
- the toolchain: OS, compiler and nvcc versions, CMake version, build type, `ABC_CUDA`, `ABC_CMAKE_ARGS`
- `ABC_CACHE_EPOCH`, a manual "invalidate everything" switch

It then checks `_install/<component>` (already up to date?), then the artifact cache
(`pkg/<component>/<key>.tar.zst`), and only builds on a miss. Newly built packages are uploaded,
except ones built from uncommitted local changes, which stay local so they never pollute the
shared cache.

### Layer 2: ccache for every compile

All C, C++ and CUDA compiles go through ccache (set up in `abc-shared/cmake/AbcBuildDefaults.cmake`).
`build.sh` sets:

- `CCACHE_BASEDIR` = the checkout folder. Paths become relative, so `/work/clone-1` and `/work/clone-2` share hits.
- `CCACHE_NOHASHDIR=true`, and `-ffile-prefix-map`, so the checkout path doesn't end up in the objects.
- `CCACHE_CONFIGPATH` = `abc-shared/config/ccache.conf` (sloppiness settings for fresh clones and PCH).

Fresh clones give every file a new timestamp. CMake and Ninja then recompile everything, but each
compile is a ccache hit, which is fast.

## GPU architectures

CUDA components are built for `ABC_CUDA_ARCHS` (default `75;80;86`), or for `ABC_CUDA_ARCHS_<COMPONENT>`
(for example `ABC_CUDA_ARCHS_SUB_A=80`). The list is part of the package key and is recorded inside each installed
package. A CUDA component that depends on another CUDA component built for **different** architectures fails before
anything is built (exit code 3); standalone CMake builds fail at configure time. `ABC_ALLOW_ARCH_MISMATCH=1` makes it a
warning. For fast dev/CI builds use one architecture, e.g. `ABC_CUDA_ARCHS=86`; add `ABC_CUDA_ARCH_POLICY=subset
ABC_CUDA_ARCHS_FALLBACK="75;80;86"` to reuse packages CI built for the full list. See `../docs/BRANCHES-HEADERS-CUDA.md`.

## Cache expiry and diagnostics

- A cache hit refreshes the package's timestamp (once a day at most); `ci/prune-cache.sh --days 30 [--dry-run]` deletes
  packages that haven't been used for 30 days, locally or in S3. The `prune-cache` CI job runs it on a schedule.
- `./build.sh --doctor` checks tools, cache reachability, how git sees each component and whether each package's key is in
  the cache; `ci/cache-report.sh --manifests` shows what's in the cache and which build setups produced it. If the hit
  rate is poor across a team, start with `../docs/MULTI-USER.md`.
- `./build.sh --explain` shows what goes into each key; `./build.sh --why` shows, for each miss, how the key differs
  from the closest cached build.
- Details: `../docs/CACHING.md`. Speed-up ideas: `../docs/SPEED.md`.

## Switching the artifact cache between local and S3

| `ABC_CACHE_URL`                       | Where packages go                                    |
|---------------------------------------|------------------------------------------------------|
| *(unset)*                             | no remote; packages live only in the local tier (`ABC_LOCAL_CACHE`: NVMe if found, else `~/.cache/abc-superbuild/artifacts`) |
| `/mnt/shared/abc-cache`               | a local or shared folder (NFS and EFS work)          |
| `s3://yourco-ci-cache/abc-superbuild` | AWS S3 through the `aws` CLI (EC2 instance role, env vars or profile) |
| `off`                                 | no artifact cache                                    |

S3 extras: `ABC_S3_ENDPOINT` (VPC endpoint, GovCloud, MinIO), `ABC_S3_ARGS` (for example
`--region us-gov-west-1`). With `ABC_CCACHE_REMOTE=1`, `build.sh` also saves and restores the
ccache folder through the same backend. Use this for runners that don't have a GitLab cache.

S3 reports a missing bucket the same way as a missing object (404). If every run says
`cache miss` and nothing appears in the bucket, check the bucket name. Permission problems (403)
and network errors are printed as warnings.

## CI (GitLab)

`.gitlab-ci.yml` runs:

1. **deps**: `./build.sh --deps-only`. Downloads the packages, or builds whichever submodule commit is new.
2. **build**: `./build.sh --test`. Builds abc-apps with ccache, runs ctest, and publishes JUnit and metrics.
3. **benchmark** (manual, or `RUN_BENCHMARK=1`): `./bench.sh`, the cold vs. warm table.

To turn on S3, set the CI/CD variable `ABC_CACHE_URL=s3://<bucket>/abc-superbuild`. Example runner
config, IAM policy and build image are in `ci/`. Add an S3 lifecycle rule (for example, expire
after 30 days) so old packages are cleaned up.

## Practice-only bits

`abc_add_synthetic_load()` adds generated slow-to-compile files so the speedup is visible.
Turn it off with `ABC_CMAKE_ARGS=-DABC_SYNTHETIC_UNITS=0`, and remove it in real repos.

## Gotchas when applying this to real repos

- **Absolute paths in compile flags defeat ccache across clones.** Example: `-DCONFIG_DIR="/home/me/repo/config"`.
  Pass such paths at runtime or make them relative.
- **Subcontractor packages must be relocatable.** `abc_install_package()` does this. If a
  subcontractor's install hardcodes its install path, fix it or wrap it.
- **Keep `DEPS` in `build.sh` transitive and correct.** It decides both build order and cache keys.
- **Don't reuse a `_build/` folder across checkouts.** CMake build folders are tied to their source path.
  Reuse the *caches*, not the build folder.
