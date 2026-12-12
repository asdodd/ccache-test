# Branches, detached HEADs, shared headers and CUDA architectures

## 1. Should only the main branch be cached?

**Packages: no. ccache: yes (only main *writes*).**

| | Who should write | Why |
|---|---|---|
| **Dependency packages** (`pkg/<component>/<key>`) | any clean build, branch or detached | The key is the content's git tree hash plus toolchain and options. **Branch names and detached HEADs don't enter it**: the same commit gives the same key on `main`, on `feature/x` and detached (checked). A branch that bumps a subcontractor submodule needs a package main doesn't have; if only main wrote packages, *every person on that branch* would rebuild it. With content addressing the first builder uploads it and everyone else, on any branch, gets a hit. Builds with local changes are never uploaded, so experiments don't pollute the cache. Keep it tidy with `ci/prune-cache.sh` (by last use); if you want fewer writers, limit it to CI (`ABC_CACHE_PUSH=0` on developer machines). |
| **ccache** (compiled files) | **default-branch CI only**; everyone else reads | ccache entries are valid for any branch (each is verified by its own hash), so one warm snapshot from main serves everybody. Letting every branch write its own copy multiplies storage (a full folder per branch) and, because snapshots are whole-folder objects, people overwrite each other. The CI file does this for you (`CCACHE_CACHE_POLICY`, `ABC_CCACHE_PUSH`: only the default branch's pipelines write). |

### Detached HEAD
- **Submodules are always detached** (pinned to a commit), and **CI checks out detached** HEADs: both work, because nothing in the package key depends on a branch name.
- For the ccache snapshot, git reports a detached HEAD as the name `HEAD`. Before this fix, *every* detached checkout wrote the same snapshot name and overwrote the others. Now a detached HEAD **restores** the default branch's snapshot and **writes nothing**, unless you name one: `ABC_CCACHE_SNAPSHOT=nightly`.
- Branch names containing `/` are stored with `-` (`feature/x` becomes `feature-x`).

### Where "main only" is *not* enough
- **Long-lived release branches** that differ a lot from main: give them their own snapshot (`ABC_CCACHE_SNAPSHOT=release-2.1` in that branch's pipeline) or let them write like main.
- **GitLab's native cache keeps whole folders**: if you keep *packages* in it (no `ABC_CACHE_URL`), two pipelines running at once can overwrite each other's additions. Use S3 (`ABC_CACHE_URL=s3://...`, one object per package) for anything beyond trying it out.

## 2. Shared headers (and other files that every component depends on)

Everything depends on `abc-shared`, so **its key is inside every other key**. Consequences, and what to do about each:

| Change in `abc-shared` | Should invalidate dependents? | What happens |
|---|---|---|
| a public **header** | **Yes.** A package compiled against the old header can disagree with the new one (inline functions, struct layouts, templates): subtle ODR/ABI bugs. | all dependents get new keys and rebuild. With a warm ccache this is cheap: only the translation units that include the changed header miss. |
| a **config file**, docs, tests: anything not compiled into or installed in the package | **No.** | Before: it changed `abc-shared`'s key and with it every key. Now: `KEY_EXCLUDE` in `build.sh` leaves those paths out of the key (`[abc-shared]="config"`), so nothing rebuilds. |

Rules for `KEY_EXCLUDE`:
1. List only paths that are **not compiled and not installed into the package**. In the example, `abc-shared`'s `install(DIRECTORY config/ ...)` was removed; consumers read configs from the checkout at run/deploy time. If an excluded file were still installed into the package, consumers would get a stale copy.
2. The manifest records `key_excludes:` so `--why` can show it.
3. Consistency check: before building a component, `build.sh` verifies that each installed package was built against the dependency versions that are installed now (`dep X: <key>` in its manifest), and stops with exit 4 otherwise. `build.sh`'s own keys already guarantee it; this catches hand-copied or externally delivered packages built against a different version of the shared headers.

If a header-only repo changes constantly, that's the one dependency worth a second look: consider whether the headers that change often could move out of the base layer. The ccache does most of the work for the rest.

## 3. Different CUDA architectures

**What is enforced** (since the earlier change):
- every CUDA component is built for `ABC_CUDA_ARCHS` (default `75;80;86`), or `ABC_CUDA_ARCHS_<COMPONENT>`;
- the list is in the package key, so a package built for other architectures is a different object;
- a follow-on component that targets different architectures than a CUDA dependency fails **before anything is built**.

**The common pain:** developers want to build for their one GPU (`ABC_CUDA_ARCHS=86`, much faster), CI builds the full list for releases. With the strict rule, the developer's key is different from CI's, so CI's packages are never reused, and a developer-built package can't be mixed into a release.

**`ABC_CUDA_ARCH_POLICY=subset`** (default is `exact`) relaxes the rule in the safe direction only: a consumer may target **fewer or equal** architectures than its dependency was built for, never more.

```bash
# developer: build for sm_86, but reuse CI's packages (built for 75;80;86) when they exist
export ABC_CUDA_ARCHS=86 ABC_CUDA_ARCH_POLICY=subset ABC_CUDA_ARCHS_FALLBACK="75;80;86"
./build.sh --test
# note: sub-a is not cached for sm_86; using the package built for sm_75, sm_80, sm_86
```

- Resolution happens first, in build order, so dependents' keys follow the package actually used.
- If nothing is cached for the fallback list either, the package is built for exactly the requested architectures.
- The same rule is applied at CMake configure time (so building one repo alone is checked too) and against what each installed package recorded.
- `--doctor` shows the resolved key and whether it is in the cache.

| Situation | exact | subset |
|---|---|---|
| consumer `86`, dependency `86` | ok | ok |
| consumer `86`, dependency `75;80;86` | error | ok |
| consumer `75;86`, dependency `86` | error | error (consumer wants 75, dependency has no code for it) |
| consumer `86`, dependency `80` | error | error |

(An sm_80 binary can in fact run on an sm_86 GPU; the check is deliberately conservative. Loosen it only knowingly: `ABC_ALLOW_ARCH_MISMATCH=1` turns any mismatch into a warning.)

**Not covered:** relocatable device code (`-rdc=true`) links device code across libraries and has its own architecture rules at the device-link step. If your code uses it, test a dev/CI mix on a real GPU build first. Nothing here was run with a real `nvcc`.

## 4. Quick diagnosis

```bash
./build.sh --doctor          # per package: key, whether it's in the cache, git state, ccache settings
./build.sh --why             # on a miss: how the key differs from the closest cached build (cuda_archs:, key_excludes:, dep ...:)
ci/cache-report.sh --manifests
```
