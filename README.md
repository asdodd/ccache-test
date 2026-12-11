# ABC superbuild caching practice

A practice setup for speeding up a multi-repo C++/CUDA build with CMake: subcontractor repos as
git submodules, prebuilt packages cached locally or in S3, ccache for every compile, and a GitLab
pipeline that uses the same caches.

On the test machine, a cold build takes about 62s, and a fresh clone with warm caches takes 0.7s.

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
- `export/abc-practice-bundles.tar.gz`: git bundles for the airgap transfer

## Moving it into the airgapped GitLab

1. Run `./setup-practice.sh` and carry `export/abc-practice-bundles.tar.gz` across.
2. In GitLab, create six empty projects **in the same group**: `abc-superbuild`, `abc-shared`,
   `abc-apps`, `sub-a`, `sub-b`, `sub-c`. They must be in the same group because `.gitmodules`
   uses relative URLs (`../sub-a.git`).
3. Push each bundle:
   ```bash
   tar -xzf abc-practice-bundles.tar.gz
   for r in abc-shared abc-apps sub-a sub-b sub-c abc-superbuild; do
     git clone --bare "bundles/$r.bundle" "$r.git"
     git -C "$r.git" push --mirror "https://<gitlab>/<group>/$r.git"
   done
   ```
4. In each submodule project, go to **Settings → CI/CD → Job token permissions** and allow
   `abc-superbuild`, so its pipeline can clone the submodules.
5. Build `ci/Dockerfile` on the connected side and push the image to your internal registry, then set
   `ABC_CI_IMAGE` in `.gitlab-ci.yml`.
6. Set `ABC_CACHE_URL=s3://<bucket>/abc-superbuild` as a CI/CD variable once the runners have an
   instance role with the permissions in `ci/iam-policy.example.json`.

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
