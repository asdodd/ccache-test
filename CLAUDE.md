# abc caching practice repo

A worked example of fast, cached multi-repo C++/CUDA builds (CMake, git submodules, ccache, S3-style artifact cache, GitLab CI). It is also the **reference to copy from** when applying the same approach to another code base.

If you were asked to apply this to another code base, start with `docs/APPLYING-TO-ANOTHER-CODEBASE.md`. Then `docs/CACHING.md` (keys, expiry), `docs/MULTI-USER.md` (teams sharing a cache; diagnosing poor hit rates), `docs/ROLES-AND-LOCAL-TIER.md` (CI-only writes, nightly populate, NVMe local tier), `docs/BRANCHES-HEADERS-CUDA.md` (branches, shared headers, GPU architectures) and `docs/SPEED.md`.

## Layout
- `src/abc-superbuild/`: `build.sh` (the whole mechanism), `ci/cache.sh` (local/S3 backend), `ci/prune-cache.sh`, `bench.sh`, `.gitlab-ci.yml`
- `src/abc-shared/`: shared headers, configs, `cmake/AbcBuildDefaults.cmake`
- `src/abc-apps`, `src/sub-a|b|c`: fake components that exercise the build (C++ and CUDA)
- `setup-practice.sh`: turns `src/` into real git repos with submodules under `remotes/` and `work/` (generated, git-ignored)
- `abc-transfer.py`: comment-only `.py` encode/decode for moving the tree into an air-gapped network

## Working here
```bash
./setup-practice.sh && cd work/abc-superbuild
./build.sh --test      # cold build + tests
./bench.sh             # cold vs warm numbers
python3 ../../abc-transfer.py selftest
```
Edit files under `src/`, not under `work/` (it is regenerated). Test with `ABC_CACHE_HOME` pointing at a scratch folder so your real caches are untouched.

## Rules for changes
- Keep `build.sh` and CI using the same code path; CI YAML only wires caches and artifacts.
- `DEPS` in `build.sh` must stay transitive.
- Anything that changes how a package is built must also be reflected in its cache key (`compute_key` / `toolchain_fingerprint`).
- No CUDA compiler is available in the cloud sandbox: CUDA code paths are untested there; say so rather than claiming they work.
