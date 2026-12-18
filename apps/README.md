# Apps built on the base images

Each directory here is one application this repository builds on top of a
published base image and publishes as an app image:

```
apps/
  Dockerfile        one for every app: ARG APP, copies apps/${APP}/, runs build.sh
  matrix.py         a cluster's images: block -> the workflow's build matrix
  smoke.sh          one tiny run of an app through its contract, inside an image
  lib/flags.sh      what every build.sh shares: an app's flags for the image's compiler
  <app>/
    build.sh        builds the app and installs app.d/ at /container/app.d/<app>/
    flags           its optimization flags, one line per COMPILER_FAMILY
    app.d/          the app contract: app.yaml, and prepare/launch/extract hooks
```

**Compile flags come from two places, by what they are about.** The target
(`-march=znver3`, `-tp=zen3`) is a fact about a machine: the cluster's
`images.march`, passed to `build.sh` as `APP_MARCH_FLAGS`. The optimization
flags are a fact about an app and a compiler: `apps/<app>/flags`, one line per
`COMPILER_FAMILY` (the base's contract: `gcc`, `oneapi`, `nvhpc`) with a
`default:` line for the rest, read by `apps/lib/flags.sh`. Setting
`APP_OPT_FLAGS` replaces the file's choice for one build, to try a flag
without editing it. Every app's installed `app.yaml` ends with
`built_with_march` and `built_with_flags`, so an image says how it was built;
an OpenMP app adds the flag it probed, `built_with_openmp` (under icx,
`-qopenmp` and `-fopenmp` compile the same directives differently), and an app
whose binaries differ by `-D` defines records them, `built_with_defines`.
Every results directory keeps a copy, and `hpcrun/collect` prints them as a
BUILD column.
Check what a flag actually did in the binary (`objdump -d`), not only that the
compiler accepted it: for STREAM, `-qopt-streaming-stores=always` and
`-Mnontemporal` were accepted and changed nothing. An app may append what its
build found to `built_findings` (STREAM: whether the compiler took OpenMP's
`nontemporal` clause, and the non-temporal stores each tuned kernel got).

**The base images** are
[NCAR/hpc-dev-container-factory](https://github.com/NCAR/hpc-dev-container-factory)'s,
`ghcr.io/ncar/hpcdev-x86_64:<os>-<compiler>-<mpi>-<YY.MM>`. They are portable,
and an app relies on nothing in them beyond what that repository's
[CONTRACT.md](https://github.com/NCAR/hpc-dev-container-factory/blob/main/CONTRACT.md)
promises: `/container/config_env.sh`, `/container/extras/build_common.cfg`
(`INSTALL_ROOT`, `STAGE_DIR`), `MARCH_FLAGS`, the compilers and the MPI
wrappers, and the libraries by their variables (`OPENBLAS_ROOT`, `FFTW_ROOT`,
`HEFFTE_ROOT`, ...).

**Why the recipe is here and not in the base image.** `apps/Dockerfile` copies
`apps/<app>/` from its own build context, so a fix to an app's build or its
extractor reaches the next app image without a base rebuild.

**What gets built** is not written here. Each cluster's
`sites/<site>/<cluster>.yaml` states in its `images:` block the OS, compilers,
MPI families and apps it runs, and the microarchitecture its app images are
built for, with each compiler's spelling of it:

```yaml
images:
  os: leap
  compilers: [oneapi, gcc14, nvhpc]
  mpi: [mpich, openmpi]
  apps: [hpcg]
  target: znver3
  march: {default: -march=znver3, nvhpc: -tp=zen3}
```

`apps/matrix.py derecho --table` shows what that means; the workflow
[app-image-builder-ghcr.yaml](../.github/workflows/app-image-builder-ghcr.yaml)
builds exactly that list, and `make derecho-hpcg` in `sif/` pulls exactly that
list. The target is in every app image's tag and `.sif` name --
`leap-oneapi-mpich-hpcg-znver3` -- because one tag must mean one build.

A cluster of several node types can give each its own images: an entry of
`subclusters:` may carry `images:` with any of `target` and `march`, `gpu`,
`compilers` and `apps`, each replacing the cluster's for that node type.
Casper's state a target, so `apps/matrix.py casper` lists every app image
twice, `-znver4` for its Genoa nodes and `-cascadelake` for its Cascade Lake
ones, and one dispatch builds both. Derecho's `a100` states a GPU, so its app
images are built on the `-cuda` bases and named for both targets --
`leap-nvhpc-mpich-cuda-<app>-znver3-sm80` -- with the GPU's flags passed beside
the CPU's: `APP_GPU_ARCH_FLAGS` (`-arch=sm_80`) next to `APP_MARCH_FLAGS`, for
a `build.sh` that compiles device code to apply. Only what some node type uses
is built.

**The smoke test on a runner without the target's ISA.** A GitHub-hosted
runner is often a Zen 3, with no AVX-512. When the app binary needs AVX-512 and
the runner lacks it, `smoke.sh` resolves the contract and runs its prepare and
launch hooks, then prints `run skipped: host lacks the target's ISA` and exits
0 rather than dying with SIGILL; the workflow turns that line into a warning.
The image's first real run is then its first cluster job, whose architecture
check is the same test on the right CPU. A GPU app (`requires.gpu`) on a runner
with no GPU is skipped the same way, `run skipped: host has no GPU`, and so is
one whose binary is the site's install (`requires.host_software`), `run
skipped: host software ... is not here`.

**What an app image says about itself.** The workflow labels each image
`hpcdev.app`, `hpcdev.app.version`, `hpcdev.app.yaml.sha256`, `hpcdev.os`,
`hpcdev.compiler`, `hpcdev.mpi`, `hpcdev.target` and `hpcdev.march`, and
on a GPU base `hpcdev.gpu`, `hpcdev.gpu_target` and `hpcdev.gpu_arch`. `apptainer
build` carries them into the `.sif`, and hpcrun's launcher reads the compiler
and MPI family from them before it falls back to the file name. The version
and `hpcdev.app.yaml.sha256` come from the *installed* `app.yaml`, which the
workflow reads from a first, local build: its version filled in, its
`built_with_*` lines appended, and the same file every results directory
keeps, so the hash changes when the flags do. A job keeps all of an image's
labels as `labels.txt` in its results directory.

**The base it was built on.** The workflow resolves the base's dated tag to a
digest and builds from the digest, so a tag the factory pushes again cannot
move under a build. It labels the image `hpcdev.base.name` (the tag) and
`hpcdev.base.digest`. These are not the OCI `org.opencontainers.image.base.*`
labels, which the image carries too: `sif/Deffile` sets those to the app image
the `.sif` was made from, and so overwrites them. Each result row records both
digests, `image.digest` (the app image) and `image.base_digest` (the factory's).

**Trying a change without CI.** `build.sh` runs inside any base `.sif`:

```bash
apptainer exec --cleanenv --writable-tmpfs --bind "$(mktemp -d):/tmp" \
    --bind "$PWD:/src:ro" sif/leap-gcc14-openmpi.sif \
    bash -lc 'cp -r /src/apps/hpcg /tmp/hpcg && HPCG_RUN=1 /tmp/hpcg/build.sh'
```

The private `/tmp` is not optional: apptainer binds the host's `/tmp` by
default, the build stages its sources there (`STAGE_DIR`), and `apps/Dockerfile`
empties it after the build.

and `smoke.sh` inside any image that carries the app:

```bash
apptainer exec --cleanenv --bind "$PWD:/src" sif/leap-gcc14-openmpi-hpcg-znver3.sif \
    bash -lc '/src/apps/smoke.sh hpcg'
```

`--cleanenv` matters on a cluster login node: the host's compiler and MPI
modules otherwise reach the container's wrappers.
