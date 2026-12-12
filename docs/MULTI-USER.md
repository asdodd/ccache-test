# Many people, many machines, one cache

Symptom this page is for: *"it works great for me, but across the team (or between CI and developers) the cache miss rate is bad."*

**Short answer:** the S3 layout is almost never the problem. A package's identity is its **key**; the path in S3 is just `<prefix>/pkg/<component>/<key>.tar.zst`. Two people share a cache entry only if their **keys are identical**, and keys are identical only if every input that goes into them is identical. So poor sharing is nearly always one of: (1) keys that differ between people for the same code, (2) people not pointing at the same prefix, (3) ccache not being shared at all, or (4) something that makes a machine unable to read what others wrote. Section 3 lists them in the order I'd check.

## 1. How it behaves with several people

| Thing | Behaviour with many users |
|---|---|
| **Packages** (`pkg/<component>/<key>`) | Content-addressed. Only trusted CI writes (see `ROLES-AND-LOCAL-TIER.md`); developers read and keep a local copy. Two writers of the same key would overwrite harmlessly. Readers see a whole old or whole new object (S3 PUT is atomic), so **no locking is needed**. |
| **ccache folder** (the compiled files) | **Per user and per machine by default** (`~/.cache/abc-superbuild/ccache`). Nothing is shared unless you set it up (section 4). A new person starts cold. |
| **ccache snapshots in the artifact cache** (`ABC_CCACHE_REMOTE=1`) | A snapshot is the **whole folder as one object**. Two people saving the same snapshot name: *last writer wins and the other's entries are lost*. Let only CI write them (`ABC_CCACHE_PUSH=0` for everyone else). |
| **Expiry** | `ci/prune-cache.sh` deletes by last use. Safe with many users: use refreshes the timestamp (at most daily). |
| **Local changes** | A component with uncommitted changes gets its own key and is **never uploaded** (keeps experiments out of the shared cache). So a developer iterating on `sub-b` rebuilds `sub-b` and what depends on it; that's expected. |

### The S3 layout, and why changing it won't help

```
s3://<bucket>/<prefix>/pkg/<component>/<key>.tar.zst        one object per distinct build of a component
s3://<bucket>/<prefix>/ccache/<tool-id>/<branch>.tar.zst    optional ccache snapshots (ABC_CCACHE_REMOTE=1)
```

Rules that keep it working:
- **One prefix for everybody** (all developers, all CI). Never put a user name, branch, pipeline id or date in `ABC_CACHE_URL`; that makes every person a separate cache. (`bench.sh` does this on purpose, with a throw-away prefix.)
- Toolchain differences belong in the **key**, not in the path. They are already there.
- Grant everyone `GetObject` + `ListBucket`; grant `PutObject`/`DeleteObject` only to the CI role (`ci/iam-policy.example.json`). Developers do not upload by default, so they print `built (stored locally; not uploaded)`.

## 2. Find out what is wrong in 10 minutes

On a machine that misses a lot, and again on one that hits (CI, usually):

```bash
./build.sh --doctor            # tools, can it reach the cache, how git sees each component,
                               # each package's key and whether that key IS IN THE CACHE
ci/cache-report.sh --manifests # what is in the cache, and which build setups produced it
./build.sh --why               # during a build: for each miss, how its key differs from the closest cached build
```

The two most useful facts:
1. **For the same commit, `./build.sh --explain` must print the same keys on every machine.** If they differ, diff the two outputs: the differing line is the cause.
2. **`cache-report.sh --manifests` ends with a list of "source versions built under more than one setup".** Each line there is a cache being split. The setup lines above it show how the setups differ (OS, compiler, build type, options, CUDA toolkit).

## 3. Causes, most likely first

| # | Cause | How to recognise it | Fix |
|---|---|---|---|
| 1 | **Keys differ between people for the same code** because of toolchain details: different OS point release, compiler patch level, CMake version, `BUILD_TYPE`, extra `ABC_CMAKE_ARGS`, a different nvcc, someone with `ABC_CUDA=off`. | `--explain` differs; report shows several setups for one source version | Standardise the build image / dev container. This version already ignores OS point release, compiler banner text, CMake version and generator. If machines are *equivalent* but differ in detail, set the same `ABC_TOOLCHAIN_ID` (e.g. `ubuntu22-gcc11-cuda12.4`) everywhere: it replaces the OS and compiler lines. |
| 2 | **The source identity differs**: `git` can't read a checkout (owned by another user: "dubious ownership"), or the tree has no `.git` (copied/transferred). Older versions then used a *different key format* ("files …" vs "git-tree …"), so those users could never match CI. | `--doctor` says `git UNREADABLE` or `no .git`; older `--explain` shows `source: files …` | Fixed in this version: the key is always the git tree hash of the content, however obtained. Also run `git config --global --add safe.directory '*'` (or per path) for shared checkouts. |
| 3 | **People use different cache locations.** One has `ABC_CACHE_URL` set, another uses the local default folder; CI uses a different prefix. | `./build.sh --doctor` line "Artifact cache" differs | Set `ABC_CACHE_URL` centrally: a CI/CD group variable for CI, `/etc/profile.d/abc.sh` (or the dev container) for developers. |
| 4 | **ccache compares the compiler by file modification time** (its default). The same compiler installed on two machines or in two image builds never shares hits. | `ccache -s` shows a near-zero hit rate on a fresh machine even with a shared folder/snapshot | Fixed: `abc-shared/config/ccache.conf` sets `compiler_check = %compiler% --version`. Check with `ccache --show-config \| grep compiler_check`. |
| 5 | **ccache is not shared at all** (it's per user), or snapshots overwrite each other. | each new person/runner starts cold; hit rate recovers only after their first build | Section 4 |
| 6 | **A machine can't unpack what others wrote**: CI writes `.tar.zst`, a machine without `zstd` only looks for `.tar.gz`. | everything misses on that machine only. Older versions: silently. | Install `zstd` in every image. This version prints `exists as .tar.zst but zstd is not installed`; `--doctor` flags it. |
| 7 | **Components are "dirty"**: untracked files (editor folders, generated files, a stray `build/`) inside a submodule's folder. | `--doctor` shows `LOCAL CHANGES` for components nobody edited | Add the junk to the **submodule's** `.gitignore`. |
| 8 | **Nobody is writing**: the nightly `populate` job is not scheduled or is failing (developers are read-only by design), or CI lacks `s3:PutObject`, or the bucket name is wrong (404 looks like a miss). | no new objects under `pkg/`; the schedule shows no recent run | Permissions; `aws s3 ls s3://<bucket>/<prefix>/pkg/` with the same credentials |
| 9 | **Expiry removes things still in use**: an S3 lifecycle rule (by *creation* date) or too-short prune window. | packages reappear as misses at regular intervals | Prune by last use (`ci/prune-cache.sh`); keep any lifecycle rule much longer (90 days) as a backstop |
| 10 | **GitLab specifics** (CI only): runner caches not shared between runners; and, if the project setting *"Use separate caches for protected branches"* is on, a feature branch **cannot restore the default branch's ccache cache** (they are stored under different suffixes). | CI ccache hit rate is low on new branches but fine on main | Runner `[runners.cache]` with `Type="s3"`, `Shared=true`; check that project setting (Settings > CI/CD > General pipelines) and, if needed, use `ABC_CCACHE_REMOTE=1` with CI-only writers so snapshots don't depend on GitLab's cache scoping. (The package cache is unaffected: it goes straight to S3 when `ABC_CACHE_URL` is set.) |
| 11 | **Different `epoch`**: someone bumped `ABC_CACHE_EPOCH` locally or in CI only. | `--why` shows `epoch:` differing | Set it in one place |

## 4. Sharing ccache between people

ccache has to be shared deliberately. Options, simplest first:

1. **CI builds a snapshot, everyone restores it** (what `ABC_CCACHE_REMOTE=1` does). Developers: `ABC_CCACHE_PUSH=0`. Only default-branch CI writes. Cheap to run; each person starts from a recent main. Costs one download per build; fine up to a few GB.
2. **A shared ccache folder on a fast shared filesystem** (EFS/NFS): `CCACHE_DIR=/shared/ccache`, `CCACHE_UMASK=002`, group-writable. ccache supports concurrent processes. Network filesystem latency can eat the gain on small compiles, so measure.
3. **ccache remote storage** (`remote_storage = http://…` or `redis://…`, ccache 4.4+): each compile fetches only the entry it needs. Best for large teams and large caches; needs a small server on the network.
4. **sccache with an S3 bucket** (`ABC_COMPILER_LAUNCHER=sccache`): no server; every compile reads/writes S3 directly. Keep the clone path the same across machines for best results.

Whatever you choose: compile commands must contain **no absolute paths** (build folders inside the checkout, `CCACHE_BASEDIR` = the checkout; `build.sh` does both), and `compiler_check` must not be `mtime`.

## 5. If you can't update the scripts yet

An older copy of this repo still has `--explain` and `--why`. With only those:

```bash
./build.sh --explain | grep -E '^[a-z-]+ +key'        # keys: compare between a hitting and a missing machine
./build.sh --explain | grep -E '^(source|os|cc|cxx|cmake|generator|build_type|nvcc|abc_cuda|cmake_args|epoch):' | sort -u
aws s3 ls --recursive s3://<bucket>/<prefix>/pkg/ | awk '{n=split($4,p,"/"); c[p[n-1]]++} END{for(k in c) print c[k], k}'
ccache --show-config | grep -E 'compiler_check|base_dir|hash_dir|cache_dir'
echo "ABC_CACHE_URL=$ABC_CACHE_URL"
```

and add this line to the ccache config in use (`ccache --show-config | head` shows which file):

```
compiler_check = %compiler% --version
```

Many distinct keys per component in the `aws s3 ls` count, for a codebase whose sources didn't change that often, is the cache being split by cause 1 or 2.
