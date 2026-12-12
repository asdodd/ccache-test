# Making the build faster: ideas, status, and how to use them

After the two cache layers (packages + ccache) are working, these are the remaining levers, ordered by typical payoff for a C++/CUDA code base. **Status** says what this repo already does.

| # | Idea | Status | How |
|---|------|--------|-----|
| 1 | **Fewer CUDA architectures in dev/CI.** Each architecture compiles every `.cu` file again; three architectures cost about 3x. | Implemented (setting) | `ABC_CUDA_ARCHS=86` for dev/CI, the full list for releases. Part of the cache key and checked for consistency across packages. |
| 2 | **`nvcc --threads 0`**: compile one file's architectures in parallel (nvcc 11.3+). | Implemented, **untested** (no nvcc on the build machine) | automatic in `abc_enable_cuda()` |
| 3 | **A faster linker** (mold, else lld). ccache doesn't cache linking, so once compiles are cached the link is what's left. | Implemented, tested with mold | automatic; `ABC_LINKER=mold\|lld\|default` to force. Install `mold` in the build image. |
| 4 | **Skip the package step when nothing changed**: `up to date` check on `_install/<pkg>/.abc-key`. | Implemented | automatic |
| 5 | **Small packages**: zstd-compressed tarballs of the install folder only (no build trees). | Implemented | automatic when `zstd` is installed (gzip otherwise) |
| 6 | **Build only what is needed**: `./build.sh abc-apps` builds one component and its dependencies; `cmake --build _build/abc-apps --target <name>` for one target. | Implemented | |
| 7 | **ccache depend mode**: skips running the preprocessor on cache hits. | Opt-in, not default | `CCACHE_DEPEND=1`. On the example it made no measurable difference (warm fresh clone 0.9 s without, 1.0 s with; the code base is tiny). Try it on the real code base and keep it only if it wins; less tested with nvcc. |
| 8 | **ccache remote storage** (Redis/HTTP/S3-backed) instead of saving the whole ccache folder per job. With a multi-GB cache, the per-job download and upload of the folder can cost more than it saves. | Not implemented | ccache 4.4+: `remote_storage = redis://host` in `ccache.conf`. Or `sccache` with an S3 store (`ABC_COMPILER_LAUNCHER=sccache`). |
| 9 | **Find the expensive headers**: build with Clang `-ftime-trace` and run ClangBuildAnalyzer. Then forward-declare, split heavy headers, or use precompiled headers (the ccache config already allows PCH). | Not implemented | do this on the real code base; the example code is too small to tell |
| 10 | **Less debug info in CI**: `-g1` or `-gsplit-dwarf` instead of `-g`. | Not implemented | smaller objects, caches and links; keep full debug info for the builds you debug |
| 11 | **Don't build when nothing relevant changed**: `rules: changes:` on docs-only commits. | Not implemented | careful with submodules: a pointer change is a change in the superbuild |
| 12 | **Hardware**: compute-optimised EC2 instances, NVMe local disk for the ccache folder and the package tier (`ABC_LOCAL_CACHE=auto` finds it; see `ROLES-AND-LOCAL-TIER.md`), a Docker volume for the cache (`volumes = ["/var/cache/abc:/cache"]`, then `CCACHE_DIR=/cache/ccache`, `ABC_CACHE_URL=/cache/artifacts`). | Documented only | |
| 13 | **Distributed compiles** (`sccache-dist`, `icecream`) | Not implemented | only worth it if cold builds still hurt after everything above |
| 14 | **Unity/jumbo builds** | Not implemented | trades cache granularity for fewer compiler startups: usually *worse* with ccache |

## Where the time goes (the example, 4 CPUs)

Cold build 62 s, almost all of it compiling (the example adds artificial template-heavy files so the effect is visible). Warm fresh clone: 0.7 s, which is CMake configure plus ccache lookups and a tiny link. Once the caches work, **configure time, ccache lookup/transfer time and link time are what is left**, which is why items 3 and 8 matter on large code bases. (A per-step timing breakdown was not measured; use `ninja -d stats` and `cmake --profiling-output` on the real code base.)

## Measuring

```bash
./bench.sh                      # cold / fresh clone / no-op / edit / dependency changed
./build.sh --why                # why a package missed
ccache -s                       # hit rate; zero it with ccache -z before a run
CCACHE_DEBUG=1 ./build.sh ...   # per-compile reasons for misses
ninja -C _build/abc-apps -d stats
```
