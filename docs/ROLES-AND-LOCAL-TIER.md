# Who writes the cache, and the local (NVMe) tier

Two rules, both aimed at fast fresh builds with few surprises:

1. **Only trusted CI writes the shared cache** (a nightly job on the develop branch). Developers and agents only read.
2. **Every machine keeps its own local copy (L1)**, on NVMe if there is one. A package in L1 is used with no network access at all.

## Why developers should not upload

A package's key is a hash of the *sources and toolchain settings*. It does **not** cover `build.sh`, `AbcBuildDefaults.cmake` or the other scripts that decide *how* the package is built. So anything uploaded under a key is trusted by everyone who computes the same key. If a developer (or a merge request) edits a build script, or builds on an unusual machine, the package they upload is served to the whole team under a key that looks normal. A cache poisoned this way is very hard to notice. Restricting writes to one reviewed pipeline closes that; as a bonus there is one build environment to reason about, and the hit rate no longer depends on who built first.

How it is enforced here:

| Layer | Setting |
|---|---|
| `build.sh` | `ABC_CACHE_PUSH` defaults to **0**. `--push` or `ABC_CACHE_PUSH=1` enables uploads. Dirty (locally modified) builds are never uploaded even then. |
| `.gitlab-ci.yml` | `ABC_CACHE_PUSH`, `ABC_CCACHE_PUSH`, `CCACHE_CACHE_POLICY` are read-only by default; a `workflow:rules` entry turns writes on **only** for `NIGHTLY=1` on `$ABC_DEFAULT_BRANCH` from a schedule or a manual "Run pipeline". Merge requests, feature branches and ordinary pushes (even to develop) never write. |
| S3 / IAM | Give developers `GetObject` + `ListBucket` only; `PutObject`/`DeleteObject` for the CI role. Then it holds even if someone sets `ABC_CACHE_PUSH=1`. |

`--doctor` warns when push is on outside CI.

## Seeding the cache by hand ("hot start", no CI)

When the nightly job doesn't exist yet or you want the cache filled now, a developer with write access to the bucket can seed it from a clean checkout of develop:

```bash
ABC_CACHE_URL=s3://bucket/prefix ./build.sh --deps-only --push
```

`--push` uploads every clean package: ones built in this run **and** ones already in the local tier but missing remotely (printed as `cache hit (uploaded from local)`). Packages with local changes are never uploaded. Because of the poisoning risk above, do this from a pristine checkout of reviewed code on a normal build machine, and give the IAM write role to as few people as you can. Use `ABC_CCACHE_PUSH=1 ABC_CCACHE_REMOTE=1` as well if you also want a ccache snapshot written.

## The nightly populate job

`populate` in `.gitlab-ci.yml` runs on a schedule (CI/CD > Schedules, branch develop, variable `NIGHTLY=1`), as a matrix over build type and GPU-architecture profile (`ci/arch-profiles.conf`, resolved by `ci/arch-profile.sh`). Each leg runs `./build.sh --deps-only` (builds and uploads every package) then `./build.sh --test` (builds the app, refreshes the ccache snapshot).

- **List every combination people use** in `ci/arch-profiles.conf` (for example `full=75;80;86` and `sm86=86`). A developer asking for architectures that were not populated builds that package themselves (into their own L1). With `ABC_CUDA_ARCH_POLICY=subset` plus `ABC_CUDA_ARCHS_FALLBACK=<full list>` they can reuse the full-list packages instead.
- Packages for a commit that is *not* on develop (a branch that changes a submodule pointer) are not in the cache until it merges and the next nightly runs. The developer builds those once; L1 keeps them.
- `ABC_DEFAULT_BRANCH` also names the ccache snapshot that other branches and detached checkouts restore.
- Keep the `prune-cache` schedule (`PRUNE_CACHE=1`). A writer's remote hits refresh the object's age, so what the nightly job still uses stays; read-only users do not refresh anything.

## The local tier (L1)

```
 build needs pkg/sub-a/<key>
   |
   +-- in L1?  yes -> unpack from local disk (no network), mark as used          <- almost always
   |           no  -> download from the remote -> copy into L1 -> unpack
   +-- in neither -> build it, store it in L1 (and upload only if allowed to write)
```

| Setting | Meaning |
|---|---|
| `ABC_LOCAL_CACHE=auto` (default) | An NVMe mount if there is a suitable one (see below), else `~/.cache/abc-superbuild/artifacts`. |
| `ABC_LOCAL_CACHE=/fast/disk/abc` | Exactly that folder. |
| `ABC_LOCAL_CACHE=off` | No local tier. This is the default in GitLab CI (the job's checkout is thrown away anyway); a long-lived runner with NVMe can set it. |
| `ABC_LOCAL_CACHE_MAX_GB` (20) | At the end of a build, delete least recently used packages until L1 is under this size. Hits mark a package as used. |
| `ABC_LOCAL_CACHE_MIN_FREE_GB` (30) | An NVMe mount needs this much free space to be picked. |

How `auto` picks a disk: from `/proc/mounts`, mounts whose device is `/dev/nvme*`; system mounts (`/`, `/boot`, `/usr`, `/etc`, `/var`, `/home`, `/opt`, ...) are skipped, as are mounts that are not writable or are short of space. AWS **instance-store** disks (reported as "Instance Storage" in `/sys/block/<dev>/device/model`) are preferred, then the one with the most free space. The folder is `<mount>/abc-superbuild-cache/<user>`, one per user, so users cannot plant packages for each other. If the only NVMe disk is the root disk, `~/.cache` is already on it, so the fallback is the same disk anyway.

Notes:
- Instance-store disks are **empty after a stop/start** of the instance; the first build there downloads again and refills L1. That is the expected cost of "download once per machine".
- L1 holds packages only. ccache snapshots (`ABC_CCACHE_REMOTE=1`) stay remote-only: they are large and change daily.
- Packages are still unpacked into `_install/` inside the checkout (not used in place from L1), so paths stay relative and ccache keeps hitting.
- A damaged local copy is detected when unpacking, removed with a warning, and fetched again.
- Local-change (dirty) builds are stored in L1 under their content key (so an agent iterating on a submodule reuses its own builds) but never uploaded.
- `--no-cache` turns off both tiers.

## What was and was not tested

Tested in the sandbox (no GPU, no NVMe, no real AWS or GitLab): L1 miss, store, hit; L1 hit with the remote unreachable (folder remote and an S3 emulator through the real `aws` CLI); fresh-machine download copied into L1; read-only default (nothing uploaded); the CI-style writer uploading; LRU trim; NVMe selection against fake mount tables; the corrupted-copy path is only code-reviewed. The CI rules were run in `gitlab-ci-local`. **Unverified:** real NVMe/instance-store detection, and whether `workflow:rules` can read global `variables:` such as `$ABC_DEFAULT_BRANCH` on your GitLab version (if not, put the branch name in the rule or set it as a project CI/CD variable).
