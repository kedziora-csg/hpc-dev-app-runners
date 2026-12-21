# Plan: GPU node types, starting with Derecho's A100 nodes (phase 5c)

Status: **proposed 2026-10-30. Steps 1 and 2 done, step 3 mostly done
(2026-11-09). Step 4: `stream` on the CPU nodes done and measured
(2026-12-08), with aocc and gcc16 added (2026-12-10); `nvstream` on the
A100s done (2026-12-10); `nvhpl` too (2026-12-10), and across nodes
(2026-12-11 to 14); `hpl` on the CPU nodes (2026-12-14). Step 5 done (2026-12-17); every
Derecho app image rebuilt on the 26.12 bases and smoke-run clean
(2026-12-18). Step 3 done on the site's 26.10 test stack (2026-12-21,
"The 26.10 test stack, used now" and "Step 3 finished" under step 3): the
nvhpc pin, the NIC policy and aws-ofi-nccl, the last two as the `a100` node
type's `env:`, defaults no A100 job has yet run with. What is left is runs
across nodes with them.** Step 0 ran the same day
on `deg0051` (job 8018411), and its results are under step 0 below. The CUDA
path works from inside the image. Each rank's GPU must be chosen by NUMA
domain, not by local rank. GPU-aware Cray MPICH works through the ABI shim,
but `MPICH_GPU_SUPPORT_ENABLED` slows host-buffer messages 15-fold, so it is
turned on per app, not per node type. NVIDIA's STREAM and HPL run from the
site's install inside the nvhpc CUDA image, with NCCL from `nvhpc/26.1`:
1.38 TB/s Triad a GPU, and 53.7 TFLOP/s on four GPUs, untuned (D8, D9).

Phase 5b gave each node type its own app target, with Casper as the test case.
This phase gives a node type GPUs. Derecho becomes two node types: `cpu`, the
nodes it has today, and `a100`. The `a100` node type runs app images built on
the factory's `-cuda` base images, through the same runner, app contract and
results as the CPU nodes. Those images have never been built in
`NCAR/hpc-dev-container-factory`, so part of this phase is the factory's.

## 1. Goal and acceptance

The use cases:
- **STREAM on both node types**, for GPU against CPU memory bandwidth.
  McCalpin's `stream.c` on the CPUs; NVIDIA-STREAM, which is McCalpin-derived,
  on the GPUs.
- **HPL on both.** Netlib HPL on the CPUs; HPL-NVIDIA on the GPUs.

The GPU binaries are NVIDIA's own, from the NVIDIA HPC-Benchmarks archives
(§5). Their license forbids redistribution, so they are installed by the site
and never placed in an image (D8).

Acceptance:
- `derecho-stream` and `derecho-hpl` run on `--subcluster cpu`, and
  `derecho-nvstream` and `derecho-nvhpl` on `--subcluster a100`, all from app
  images published by the app workflow. The NVIDIA ones are contract-only
  images, with the binaries bound in from the site's install.
- OSU with device buffers runs on `a100` across the six `-cuda` base images,
  through Cray MPICH's GPU transport, as the earlier work's first GPU test did.
- On the GPU cells, `run.meta` records the node type, the GPU model and driver,
  and each rank's device. A rank whose GPU is not on its NUMA domain is warned
  about.
- No file under `hpcrun/` names an app (`CLAUDE.md`).

## 2. What is there, 2026-10-30

### The machine

`pbsnodes -a` lists 82 GPU nodes (`deg0001`-`deg0082`) beside 2,488 CPU nodes.

| | CPU nodes (`dec*`) | GPU nodes (`deg*`) |
|---|---|---|
| CPU | 2 x EPYC 7763 (Milan), 128 cores | 1 x EPYC 7763, 64 cores |
| `ncpus` | 128 | 64 |
| GPUs | -- | `ngpus=4`, A100-SXM4 40 GB (`gpu_type`: a100, a100_40gb, a100_4way, cc80, ...) |
| `mem` | 240,736 MB | 498,864 MB |
| `Qlist` | cpu | a100 |

`main` is a routing queue. A request with `ngpus` lands in the `gpu` execution
queue, and `develop` routes to `gpudev`. The host driver on the login node is
580.65.06, whose driver API is CUDA 13.0 (measured below); the GPU nodes'
driver is to be confirmed in step 0. The site's `cuda/12.9.0` module and the
factory's CUDA 12.9.1 agree.

### The factory

- **No `-cuda` image has been published by `NCAR/hpc-dev-container-factory`.**
  `ghcr.io/ncar/hpcdev-x86_64` holds the CPU set and `leap-gcc-openmpi` only.
  `cluster-images-ghcr.yaml` hard-codes `gpu: nogpu`, and
  `matrix-build-images-ghcr.yaml`, the only workflow with a `cuda` axis, has
  never been dispatched there.
- `CONTRACT.md` says only that `<gpu>` in a tag is `cuda`, and that HeFFTe is
  built with CUDA in a CUDA image. It promises nothing an app built for a GPU
  would use: not `CUDA_HOME`, not `nvcc`, not where the CUDA libraries are
  found, and not the device architectures built.
- **The CUDA stage has not changed since 2025-09** (`12121e3`, "CUDA from base
  images"). The images the fork built in August, `ghcr.io/kedziora-csg/hpcdev-x86_64:leap-*-cuda-26.08`
  (all six of the clusters' set), therefore carry today's CUDA set-up. They
  differ from today's images below the CUDA stage: no DYNAMIC_ARCH OpenBLAS, no
  FFTW SIMD codelets, and no `-tp=x86-64-v3` for nvhpc.

### One of those images, inspected on Derecho

Inspected 2026-10-30: `leap-gcc14-openmpi-cuda-26.08`, pulled as a 2.9 GB
`.sif`. The login node has the NVIDIA driver but no GPU.

- **The CUDA libraries resolve without `config_env.sh`.** The runfile installer
  writes `/etc/ld.so.conf.d/cuda-12-9.conf`, so `libcudart`, cuBLAS, cuFFT and
  `libnvblas` are in the linker cache. This matters, because hpcrun's launcher
  replaces `LD_LIBRARY_PATH` and never sources `config_env.sh`.
- **So are the stubs.** `cuda-stubs.conf` puts `libcuda.so.1` and
  `libnvidia-ml.so.1` into the cache as stubs, which lets the image link and
  start on a host with no GPU. If nothing ahead of the cache supplies the
  host's driver, a program starts and then reports `CUDA driver is a stub library`.
  This was measured with a small probe (`gpu_probe.cu`, step 0) in three
  launches:

  | Launch | `libcuda.so.1` loaded from | Driver API |
  |---|---|---|
  | `LD_LIBRARY_PATH` with no host directory | the image's stub | 0 (stub) |
  | hpcrun's Derecho launch: `/usr/lib64` bound as `/host_lib64` and on the path | `/host_lib64/libcuda.so.1` | 13000 |
  | `--nv` | `/.singularity.d/libs/libcuda.so.1` | 13000 |

  Apptainer appends `/.singularity.d/libs` to `LD_LIBRARY_PATH` even when the
  launcher sets the variable with `--env`. So the launcher already reaches the
  host driver through `/host_lib64`, and `--nv` adds the device set-up on top.
- **Device code is portable by default.** `NVCC_PREPEND_FLAGS` carries
  `-arch=all-major`, which builds SASS for sm_50 through sm_120, sm_80
  included. An app's own `-arch=sm_80` overrides it: nvcc warns
  `incompatible redefinition for option 'gpu-architecture'` and uses the last
  value. Tuning for the GPU can therefore live in the app layer, as the CPU
  target does.
- **HeFFTe** is built twice. `HEFFTE_ROOT` names `2.4.1-cuda` (sm 80 and 90),
  which installs to `lib64/`. `heffte.conf` names `lib/`, so that library is not
  in the cache. The CPU build has the same mismatch.
- **OSU** is built with `--enable-cuda`, and its binaries need `libcuda.so.1`.
- `scripts/hello_world.cu` checks no CUDA errors. On a node with no GPU it
  prints its input unchanged and exits 0, so it cannot fail a test.

### How the earlier work ran GPUs

Checked 2026-10-30 against `kedziora-csg/demo_github_actions`, where the
runner came from. Its GPU jobs are the legacy scripts this repository still
carries byte for byte in `sites/ncar/legacy/`: `OSU_derecho.pbs`,
`FE_derecho.pbs` (FastEddy), `OSU_casper.pbs` and `set_gpu_rank`.

- **`--nv` always**, with `/usr/lib64` bound as `/host/lib64` at the end of
  `LD_LIBRARY_PATH`. This is the launch measured below, under its old name.
- **GPU-aware Cray MPICH from the start.** For a `*cuda*` image, the generated
  launcher preloads `/opt/cray/pe/mpich/${CRAY_MPICH_VERSION}/gtl/lib/libmpi_gtl_cuda.so.0`.
  For the mpich family, `set_gpu_rank` sets `MPICH_GPU_SUPPORT_ENABLED=1` and
  `MPICH_OFI_NIC_POLICY=GPU`. FastEddy, the one real GPU app run that way,
  needs both.
- **`set_gpu_rank` chooses the device on the host side**, outside `apptainer
  exec`: `CUDA_VISIBLE_DEVICES = local rank % NGPUS`. The local rank comes from
  `PMI_LOCAL_RANK` (mpich) or `OMPI_COMM_WORLD_LOCAL_RANK`, and it pays no
  attention to NUMA. Without MPI it shows every GPU.
- **The request** is `-q main` with `select=N:ncpus=64:mpiprocs=4:ompthreads=4:ngpus=4`.
- **The first GPU test was OSU with device buffers** (`osu_latency D D`,
  `osu_bibw D D`), within and across nodes, and the collectives with
  `-d managed`. That tests the GTL path before any app does.
- **Names.** `sif/Makefile` built a `-cuda.sif` beside every CPU image, as
  `<os>-<compiler>-<mpi>-cuda.sif`. The images were almalinux9 and noble, not
  leap.
- `derecho-images-ghcr.yaml` left GPU images "a later axis (they need --nv,
  set_gpu_rank and an ngpus PBS select line)", which is what D4 and D5 below
  provide.
- **Upstream** (`benkirk/demo_github_actions`) has an unmerged `cuda13` branch,
  of 2026-06-27, that moves CUDA to 13.2.1. Derecho's 580.65 driver is CUDA
  13.0, so a 13.2 runtime would run only through CUDA's minor-version
  compatibility. That is a reason to stay on 12.9, which matches both the
  driver and the site's `cuda/12.9.0` module, until the driver moves.

The plan below keeps all of this except the NUMA-blind choice of device, and
takes GPU-aware MPICH in at the start, where the first draft deferred it.

### The runner

The runner has no GPU support:
- no `--nv` in the launcher;
- no `ngpus` in the select statement;
- no GPU in `node:`, in `topology.json` or in the geometry handed to hooks;
- no GPU column in the placement report (§11 item 3 of `BenchmarkRunnerPlan.md`);
- no `requires:` an app can use to say it needs a GPU.

A sub-cluster's `images:` replaces only `target` and `march`. Phase 5b decided
that the OS, compilers, MPI families and apps follow the host's modules, and so
stay cluster-wide.

## 3. Decisions proposed

**D1. The base images are the clusters' six, with `-cuda`:**
`leap-{oneapi,gcc14,nvhpc}-{mpich,openmpi}-cuda`, built and published by one
dispatch of `cluster-images-ghcr.yaml` with a new `gpu` input. That workflow,
not the full matrix, because it is how the CPU set is built and kept, and the
August run shows all six build. The CUDA version and runfile URL mirror
`matrix-build-images-ghcr.yaml`, as the compiler versions already do.

**D2. A sub-cluster's `images:` replaces its cluster's key by key.**
- **Today** it may carry `target` and `march`.
- **It may now also carry `gpu`, `apps` and `compilers`.** The OS and the MPI
  families stay cluster-wide.
- **This widens a 5b decision, for a different reason.** An app that needs a
  GPU has no business on a CPU node, and HPCG on a GPU node measures the wrong
  thing. The GPU node type also takes one compiler (D9).
- **The modules argument still holds for MPI.** It no longer decides the
  compilers: the host's modules are the same on both node types, but the GPU
  node type uses only one of them.

```yaml
# sites/ncar/derecho.yaml (sketch)
images:
  os: leap
  compilers: [oneapi, gcc14, nvhpc]
  mpi: [mpich, openmpi]
  apps: [hpcg, heffte, blas, stream, hpl]

# Software the site installs and a container borrows, by name (D8).  ${mpi}
# is the image's MPI family: the mpich archive links libmpi.so.12 (Cray's ABI
# shim), the openmpi one libmpi.so.40 (the host Open MPI).
host_software:
  nvidia_hpc_benchmarks:
    description: "NVIDIA HPC-Benchmarks 26.02.04, CUDA 12 build: HPL, HPL-MxP, HPCG, STREAM"
    version: "26.02.04"
    path: /glade/<site install>/nvidia_hpc_benchmarks_${mpi}-linux-x86_64-26.02.04-archive/cuda12
    mount: /opt/nvidia-hpc-benchmarks
  # NCCL and NVSHMEM for CUDA 12.9 from the site's nvhpc module (D9).  Quoted:
  # expanded once load_host_modules has loaded nvhpc/26.1, as an MPI root is.
  nvhpc_comm_libs:
    description: "NCCL 2.29.2 and NVSHMEM 3.5.19 for CUDA 12.9, from nvhpc/26.1"
    path: '${NCAR_ROOT_NVHPC}/Linux_x86_64/26.1/comm_libs/12.9'
    lib_dirs: [nccl/lib, nvshmem/lib]

modules:
  compiler_map:
    nvhpc: nvhpc/26.1   # pinned: the default, 25.9, has NCCL 2.27.7 (D9)

default_subcluster: cpu
subclusters:
  cpu:
    description: "2 x AMD EPYC 7763 (Milan), 128 cores, SMT on"
    images: {target: znver3, march: {default: -march=znver3, nvhpc: -tp=zen3}}
    node: {...}             # today's node: block, moved here unchanged
  a100:
    description: "1 x AMD EPYC 7763 (Milan), 64 cores, 4 x NVIDIA A100-SXM4-40GB"
    verified: false
    images:
      target: znver3
      march: {default: -march=znver3, nvhpc: -tp=zen3}
      gpu: {runtime: cuda, target: sm80, arch: -arch=sm_80}
      compilers: [nvhpc]      # D9
      apps: [nvstream, nvhpl]
    node:
      cores: 64
      smt: 2
      ncpus: 64
      sockets: 1
      smt_stride: 64          # measured, deg0051: node0 is CPUs 0-15,64-79
      cores_per_l3: 8
      cores_per_numa: 16      # measured: 4 NUMA domains (NPS4), ~126 GB each
      target_arch: x86-64-v3
      gpus: {count: 4, vendor: nvidia, model: a100_40gb}
      select: mem=480GB
      topology: probe
```

**D3. Names.** An app image on a `-cuda` base keeps the base's word and gains
the GPU target, for example `leap-nvhpc-openmpi-cuda-stream-znver3-sm80`. One
tag still means one build. The image is labelled `hpcdev.gpu=cuda` and
`hpcdev.gpu_target=sm80`, beside `hpcdev.target`. `sitegen --check`'s rule
that a target is spelled once across the site covers `sm80` too. Without a
`gpu.target`, an app is built for `all-major` and its name has no GPU word.
`checks._target_in_name` must skip the `cuda` word, but it is only the
fallback for unlabelled images, and none of these will be unlabelled.

A contract-only app image (D8) compiles nothing, so it carries no target of
either kind: `leap-gcc14-mpich-cuda-nvhpl`. Its empty `hpcdev.target` label is
portable, which the 5b check already accepts on any node type.

**D4. GPUs are a node fact.**
- `node.gpus: {count, vendor, model}` is stated once. The job file derives the
  scheduler's spelling from it: `:ngpus=4` for PBS Pro, `--gpus-per-node`
  for Slurm.
- The launcher adds `--nv` for `vendor: nvidia` (`--rocm` for amd, later).
  That is apptainer's spelling, so it is code in the launcher, not data.
  `/host_lib64` stays, since it already supplies the same driver.

**D5. One GPU a rank, by default, chosen by NUMA domain.** Step 0 showed that
`set_gpu_rank`'s choice, local rank modulo the GPU count, gives every rank on a
Derecho GPU node the GPU furthest from it. So:
- A wrapper on the host side of `apptainer exec`, as `set_gpu_rank` was, gives
  each rank the GPU on its own NUMA domain.
  - The GPU is taken from **the job's own `CUDA_VISIBLE_DEVICES`**. PBS sets
    that variable to the UUIDs of the GPUs it allocated, so a job on part of a
    node stays on its own GPUs. A bare index such as `0`, as `set_gpu_rank`
    used, would address a GPU the job was not given.
  - Each GPU is identified by UUID or PCI bus ID, never by CUDA index, because
    the two orders differ (step 0).
  - Its NUMA domain comes from `/sys/bus/pci/devices/<bus id>/numa_node`,
    probed once per job.
- The local index comes from `PMI_LOCAL_RANK` under PALS,
  `OMPI_COMM_WORLD_LOCAL_RANK` or `SLURM_LOCALID`.
- With more ranks than GPUs, the ranks on one NUMA domain share its GPU. When a
  rank's cores span several domains, it takes the GPU of its first core.
- An experiment can turn binding off with `gpu_bind: none`, and then every rank
  sees every GPU the job was given.

**D6. Apps say they need a GPU.** `requires: {gpu: cuda}` in `app.yaml`.
- `validate` and `submit` refuse a GPU app on a node type without GPUs, with
  the exit code used for a wrong image.
- `apps/smoke.sh` on a GitHub runner, which has no GPU, resolves the contract
  and runs its prepare and launch hooks. It then prints
  `run skipped: host has no GPU` and exits 0, as it already does for a missing
  ISA, and the workflow raises a warning.

**D7. GPU-aware Cray MPICH on the GPU node type from the start, as before.**
The earlier launchers enabled it for every CUDA image on Derecho, and FastEddy
needed it. The pieces divide between code and data, as the overlays already
do:
- **Code.** The `cray-mpich-abi` recipe gains a GPU arm for a node type with
  NVIDIA GPUs. It always preloads
  `${CRAY_MPICH_DIR%/ofi/*}/gtl/lib/libmpi_gtl_cuda.so.0`, which step 0
  measured to cost nothing on host buffers. Which library carries the
  transport is an argument, like `lib-abi-mpich`, so it lives in code.
- **`MPICH_GPU_SUPPORT_ENABLED=1` is on only for an app that passes device
  buffers to MPI.** Step 0 measured it raising host-buffer latency from 0.47
  to 6.94 us, so turning it on for every cell would slow every CPU-buffer app
  that happens to run on a GPU node. An app asks for it in `app.yaml`
  (`requires: {gpu: cuda, gpu_aware_mpi: true}`), and an experiment can force
  it either way as a variant. Without it a device buffer crashes the rank, so
  a cell that needs it and lacks it fails loudly rather than measuring the
  wrong thing.
- **Data.** `MPICH_OFI_NIC_POLICY: GPU` goes in the description of the node
  type: the four NICs are a fact about the GPU nodes.
- **On a CPU node type, neither.** `MPICH_GPU_SUPPORT_ENABLED=1` without the GTL
  library fails at `MPI_Init`, and the GTL library needs `libcuda`.
- **One preload list.** The runner already preloads a host library for a
  variant through `APPTAINERENV_LD_PRELOAD`, so the two preloads are joined,
  never one written over the other.
- **The first GPU acceptance test is OSU with device buffers**, as it was
  before: `derecho` (the base set) on `a100`. OSU's `launch` hook passes only
  `-m`, so it needs one more knob (`OSU_BUFFERS="D D"`). That knob is the
  factory's (step 1), copied into `hpcrun/tests/fixtures/app.d/osu/`.
- **Open MPI waits.** Whether the host Open MPI is CUDA-aware is not yet known.
  STREAM does not need it.

**D8. Vendor binaries are host software: the site installs them, the image
carries the contract.** NVIDIA's HPC-Benchmarks license (§5) grants internal
use only, and its §2.2 forbids distributing any part of the software, and
`ghcr.io/kedziora-csg/hpcdev-apps-x86_64` is public. So the NVIDIA binaries
enter no image, base or app, and no repository. Instead:
- **Install.** The site downloads the archive from NVIDIA's own URL, checks it
  against a pinned sha256, and unpacks it on GLADE. A script under
  `sites/ncar/` does that, and holds only the URL and the checksum, never the
  software.
- **Description.** The cluster names the install under `host_software:`, with
  its version, its path (templated on the image's MPI family) and the mount
  point inside the container. It is the same pattern as `host_libraries:`, and
  it is a property of the site, not of an app.
- **Contract.** The contract is ours. `apps/nvhpl/` and `apps/nvstream/` hold
  `app.yaml` and hooks that name `/opt/nvidia-hpc-benchmarks/...` as the
  binary, and a `build.sh` that installs only `app.d/`. The app workflow
  publishes them as contract-only images on the `-cuda` bases, so the contract
  still travels in the image (decision 2 of `BenchmarkRunnerPlan.md` §12).
- **The runner stays generic.** An app states `requires: {host_software:
  nvidia_hpc_benchmarks}`.
  - `validate` and `submit` refuse a cluster that lacks it, or whose path does
    not exist for the image's MPI family.
  - The launcher binds the path at the mount.
  - `run.meta` records the name, version, path and the sha256 of the binary.
    The image digest no longer identifies what ran, so this is what makes the
    result reproducible.
  - Nothing under `hpcrun/` names NVIDIA or an app.
- **The CUDA 12 build, not the CUDA 13 one.** It needs `libcublas.so.12`,
  `libcublasLt.so.12`, `libcudart.so.12` and `libcurand.so.10`, which the
  factory's CUDA 12.9 image supplies, and a CUDA 12 driver, which Derecho's
  580.65 is. The CUDA 13 build would need a runtime the factory does not ship.
- **The launch is ours, not `hpl.sh`.** `hpl.sh` reads the local rank from
  `OMPI_COMM_WORLD_LOCAL_RANK`, `SLURM_LOCALID` or `MPI_LOCALRANKID` only, so
  under PALS any of its affinity options stops with
  `could not determine local rank`. The runner binds the GPU itself (D5). The
  `launch` hook calls `xhpl` or `stream_test` directly, with the archive's own
  `lib/nccl` and `lib/nvshmem` first on `LD_LIBRARY_PATH`. It also sets the
  variables the mpich build's `hpc-benchmarks-gpu-env.sh` sets for an HPE Cray
  system: `NVSHMEM_REMOTE_TRANSPORT=libfabric`,
  `NVSHMEM_LIBFABRIC_PROVIDER=cxi`, `FI_CXI_DISABLE_HOST_REGISTER=1`,
  `MPICH_NO_BUFFER_ALIAS_CHECK=1` and `HPL_USE_NVSHMEM=0`.
- **No GPU-aware MPI for HPL.** HPL-NVIDIA communicates between GPUs with NCCL
  (`HPL_P2P_AS_BCAST=1`, its default) and pivots over host MPI, so `nvhpl`
  does not ask for `gpu_aware_mpi`, and does not pay D7's latency cost.

**D9. The GPU node type uses nvhpc only, with the site's `nvhpc/26.1`
module on the host.** Proposed 2026-10-30.
- **The GPU toolchain.** OpenACC and CUDA Fortran build only with nvhpc, and
  NCAR's GPU codes (MURaM, MPAS on GPUs) use them. `nvc++` builds CUDA C++
  as well.
- **NVIDIA's binaries do not care which compiler the image has.** One image per
  MPI family is enough, so the `a100` sets are 2 images, not 6. That disposes of
  the six-copies risk in §6.
- **The host side follows.** `load_host_modules` loads the nvhpc module, and
  with it:
  - Cray MPICH's NVIDIA build (`ofi/nvidia/23.3`);
  - an Open MPI built with nvhpc 26.1
    (`openmpi/5.0.9/nvhpc/26.1/2z45`).

  That is the same path the CPU nodes' nvhpc images already take.
- **NCCL and NVSHMEM come from the module**, not from each app. `nvhpc/26.1`
  ships `comm_libs/12.9/{nccl,nvshmem}` for CUDA 12.9, matching the factory's
  CUDA, at NCCL 2.29.2 and NVSHMEM 3.5.19, the very versions the NVIDIA archive
  bundles. Declared as host software, they are one NCCL for every GPU app on the
  node type, maintained by the site. The archive's `lib/` copies go unused.
  Checked 2026-10-30, `ldd` in `leap-nvhpc-mpich-cuda-26.08` with `nvhpc/26.1`
  loaded: `xhpl` resolves
  - `libnccl` and `libnvshmem_host` from the module's `comm_libs/12.9`;
  - `libmpi.so.12` from the NVIDIA build of Cray's shim;
  - cuBLAS from the image.
- **The pin.** *Made 2026-12-21, as `nvhpc/26.9`, the only nvhpc in either
  26.10 test stack, in the site's `compiler_map` ("Step 3 finished" under
  step 3).* The site maps `nvhpc` to the bare module name, which loads the
  default, 25.9. 25.9 is a Casper-tree install with NCCL 2.27.7. Derecho's
  `compiler_map` pins `nvhpc/26.1`, which is also nearer the image's nvhpc
  26.5. This changes the CPU nodes' nvhpc cells too, so one `derecho-hpcg`
  nvhpc run confirms them before anything else depends on the pin.
- **The factory still builds all six `-cuda` images** (D1), because the set is
  the clusters' and Casper may want others. Derecho pulls two.
- **What the module does not bring: NCCL across nodes.** Its network plugins
  (HPC-X's `nccl_rdma_sharp_plugin` and `nccl_spectrum-x_plugin`) are for
  InfiniBand and RoCE, not libfabric. Slingshot still needs aws-ofi-nccl (§6).
- **The August `leap-nvhpc-mpich-cuda-26.08` image has no OSU.** `find
  /container -name osu_latency` finds nothing. Step 1 found why: OSU's CUDA
  kernel does not compile under nvc++ 26.x, and the build script exited 0
  anyway. Both are fixed there.

## 4. Steps

### Step 0 -- one A100 node, with the August image (no code)

Written, not submitted, because a job needs a billable account:
`a100_check.pbs` and `gpu_probe.cu`, in the session scratchpad and to be
copied into the repository with step 3's tests. Fifteen minutes on one node of
`develop`:

```bash
qsub -A <PROJECT> a100_check.pbs
```

It answers:
- whether the probe sees four A100s and runs a kernel in each of the three
  launches above;
- the GPU nodes' driver;
- `lscpu`, `numactl --hardware` and `nvidia-smi topo -m`: the `a100` geometry,
  and which NUMA domain each GPU is on;
- whether four ranks under PALS `--cpu-bind depth -d 16`, with
  `CUDA_VISIBLE_DEVICES` set from `PMI_LOCAL_RANK` by a wrapper outside the
  container (`set_gpu_rank`'s way), each see one device;
- whether `osu_latency D D` between two GPUs runs through Cray MPICH's ABI shim
  with GTL preloaded and `MPICH_GPU_SUPPORT_ENABLED=1`, in
  `leap-gcc14-mpich-cuda-26.08`, launched as hpcrun launches an mpich image.
  This is the earlier work's first GPU test, run on the factory's leap
  images.

If any launch finds no device, D4 is wrong and is redone before anything is
built.

**Results, 2026-10-30, job 8018411 on `deg0051`** (log in
`/glade/work/kedziora/Jelissa/launch_cf/a100-cuda-check.o8018411`):

- **Driver** 580.65.06 (CUDA 13.0), the same as the login node. Four
  A100-SXM4-40GB, cc 8.0, all connected by NVLink (`NV4`).
- **Geometry.** One EPYC 7763, 64 cores, SMT 2 with block layout (stride 64),
  and 4 NUMA domains of 16 cores and about 126 GB each. The `a100` sketch in D2
  now carries these values.
- **All three launches pass.** In each, the probe sees four devices and a kernel
  runs, at driver API 13000 and runtime 12090:
  - hpcrun's present launch, with no `--nv`, loads `/host_lib64/libcuda.so.1`;
  - `--nv` with hpcrun's library path loads the same file;
  - `--nv --cleanenv` loads `/.singularity.d/libs/libcuda.so.1`.

  So D4 holds, and `--nv` adds the device set-up without changing which driver
  loads. With `/var/run` bound, `--nv` prints a harmless warning about the
  `nvidia-persistenced` socket.
- **The GPUs' NUMA domains run in reverse of the cores'.**

  | GPU (PCI order) | Bus | NUMA domain | CPUs |
  |---|---|---|---|
  | 0 | 03:00 | 3 | 48-63, 112-127 |
  | 1 | 41:00 | 2 | 32-47, 96-111 |
  | 2 | 82:00 | 1 | 16-31, 80-95 |
  | 3 | C1:00 | 0 | 0-15, 64-79 |

  Four ranks under `--cpu-bind depth -d 16` land on NUMA domains 0-3 in order.
  With `set_gpu_rank`'s `CUDA_VISIBLE_DEVICES = local rank`, each saw exactly
  one device and ran its kernel, but rank 0 (NUMA 0) got 03:00 (NUMA 3), rank 1
  got 41:00, and so on: **every rank got the GPU furthest from it.** This is why
  D5 now chooses by NUMA domain.
- **PBS sets `CUDA_VISIBLE_DEVICES`** to the job's four GPU UUIDs. They come in
  an order that is neither PCI's nor NUMA's: CUDA's device 0 was 41:00. Under
  `--cleanenv` the variable is dropped and CUDA enumerates in PCI order. The
  launcher does not use `--cleanenv`, so the binding wrapper must read this list
  rather than overwrite it.
- **OSU through Cray MPICH with GTL: not tested.** Every rank exited with code
  127, `libifport.so.5: cannot open shared object file`. The job left the
  default `intel` environment loaded, so `CRAY_MPICH_DIR` was Cray's Intel
  build (`ofi/intel/2022.1`), whose `lib-abi-mpich` needs Intel's Fortran
  runtime. hpcrun's `load_host_modules` loads `gcc/14.3.0` for a gcc14 image,
  which selects `ofi/gnu/12.3`. Checked on the login node: with that build,
  `ldd` of the image's `osu_latency` resolves everything, `libmpi_gtl_cuda.so.0`,
  the shim's `libmpi.so.12`, the host's `libcuda.so.1` and the image's
  `libcudart.so.12`.
- **The rerun** (`a100_osu_gtl.pbs`, on `deg0039`) loaded `gcc/14.3.0` first,
  and got `CRAY_MPICH_DIR=.../ofi/gnu/12.3`. Each rank got the GPU on its own
  NUMA domain (rank 0, CPUs 0-15, GPU 3 at C1:00). Every case then failed in
  `MPI_Init`, host buffers as well as device buffers:
  `_pmi_pals_init:pals_init2() failed: 2`, then `PMI_Init returned 1`. Error
  2 is ENOENT, so something PALS looks for is missing inside the container.
  This is not GPU-specific, since `H H` failed too. Three explanations are ruled
  out:
  - **PALS version:** `/opt/cray/pals/default` is `1.6`, the version the shim
    links and the working CPU launcher resolves first;
  - **the dropped `/var/run` bind:** in the image `/var/run` is a symlink to
    `/run`, which was bound.
  - **the GTL preload alone:** the `H H` case set `MPICH_GPU_SUPPORT_ENABLED`
    too, so it did not isolate anything.

  The launch differed from hpcrun's working CPU launch in several ways at once:
  the GNU MPICH build, `--nv`, the GTL preload, the GPU variables, and three
  binds (`/var/run`, `/local_scratch`, `/usr/lpp/mmfs`). `a100_pmi_bisect.pbs`
  starts from hpcrun's exact launch and adds one of them per case. It also
  prints the `PALS_*` and `PMI_*` variables and `/run/palsd` as rank 0 sees
  them inside the container.
- **The bisection** (`a100_pmi_bisect.pbs`, job 8018725, on `deg0011`) found
  the cause, and every case reached MPI.
  - **Why job 2 failed.** PALS puts each launch's spool directory, and the
    `apinfo` file PMI reads, under the job's `TMPDIR`:
    `PALS_SPOOL_DIR=/glade/derecho/scratch/kedziora/tmp/<apid>`. Job 2 bound
    only a subdirectory of that tree, not `/glade`, so `apinfo` was missing in
    the container. That missing file was the ENOENT. hpcrun binds `/glade`, which
    is why its launches work, but only because this operator's `TMPDIR` is on
    GLADE. Step 3 makes that explicit: the launcher binds `PALS_SPOOL_DIR`, or
    refuses to start when that directory is not under a bound path.
  - **Measured.** `osu_latency`, two ranks on one node, each on its NUMA-near
    GPU, Cray MPICH 8.1.32 (GNU build) through the ABI shim:

    | Case | Buffers | 8 B | 64 KiB |
    |---|---|---|---|
    | A: hpcrun's launch | host | 0.47 us | 16.1 us |
    | B: + `--nv` | host | 0.47 | 15.2 |
    | C: + GTL preload | host | 0.48 | 15.9 |
    | D: + `MPICH_GPU_SUPPORT_ENABLED=1` | host | **6.94** | 21.7 |
    | E: + `MPICH_OFI_NIC_POLICY=GPU` | device | 15.9 | 22.3 |
    | F: GTL preloaded, GPU support off | device | segfault (signal 11), as expected | |

  - **GPU-aware MPICH works from a factory-style image** (E). Without
    `MPICH_GPU_SUPPORT_ENABLED` a device buffer crashes the rank (F).
  - **`--nv` and the GTL preload cost nothing** on host buffers (B, C).
  - **Turning GPU support on costs host buffers about 6.5 us a message** (D
    against C): small-message latency rises 15-fold. D7 changes accordingly:
    GPU support is not switched on for every cell of the GPU node type.
  - **Device-to-device within a node is 16 us at 8 bytes**, against the 2-3 us
    that CUDA IPC over NVLink should give. It looks staged through the host. A
    likely cause is `MPICH_SMP_SINGLE_COPY_MODE=NONE`, which the Derecho
    description sets because cross-process memory access does not work in the
    container namespace. That is an open question for measurement against a
    native run, not a blocker. (Answered in step 3, "Single copy": `NONE`
    turns off GPU IPC, and XPMEM works with `libxpmem` preloaded.)
  - OSU 7.5 prints `could not identify the local rank` for device buffers,
    because it does not read `PMI_LOCAL_RANK`. That is harmless: each rank sees
    one GPU.
- **The nvhpc path end to end** (`a100_nvhpc_check.pbs`, 2026-10-30).
  - **Set-up:**
    - `leap-nvhpc-mpich-cuda-26.08`, with `nvhpc/26.1` on the host;
    - Cray MPICH's `ofi/nvidia/23.3` shim;
    - the NVIDIA archive bound from GLADE;
    - four ranks under `--cpu-bind depth -d 16`, each on its NUMA-near GPU;
    - GTL preloaded and `MPICH_GPU_SUPPORT_ENABLED` off.

  Everything ran and both HPL runs passed their residual check. **D8 and D9
  hold.**

  | Run | Result |
  |---|---|
  | NVIDIA-STREAM, 2^28 doubles a GPU, one copy per GPU | Triad 1.382-1.386 TB/s on each GPU, 89% of the A100's 1555 GB/s; Copy 1.402-1.404 TB/s; 5.53 TB/s Triad for the node |
  | HPL-NVIDIA, N = 100352, NB 1024, 2 x 2, NCCL and NVSHMEM from `nvhpc/26.1` | 53.73 TFLOP/s (13.43 a GPU), 12.54 s, residual 4.2e-4 PASSED |
  | The same, NCCL and NVSHMEM from the archive | 53.71 TFLOP/s, 12.54 s, the same residual, PASSED |

  - **NCCL.** Both runs report `NCCL version 2.29.2+cuda12.9`, and their
    figures agree within 0.04%. Taking NCCL from the module costs nothing.
  - **GTL preloaded with GPU support off** does not trouble HPL-NVIDIA, which
    moves data between GPUs with NCCL.
  - **No `Illegal instruction`.** The August image's own libraries ran on
    Milan, although they predate the factory's `-tp=x86-64-v3` fix.
  - **The HPL figure is not a tuned one.** It is 69% of the A100's 19.5 TFLOP/s
    FP64 tensor peak, with the running rate near 67 TFLOP/s before the tail.
    N = 100352 fills about half of each GPU's 40 GB. `nvhpl`'s `prepare`
    should size N from GPU memory, about 134,000 for four 40 GB GPUs, before
    any figure is reported.

### Step 1 -- the factory (`NCAR/hpc-dev-container-factory`, a branch)

1. `cluster-images-ghcr.yaml`: a `gpu` input (`nogpu` by default, or `cuda`)
   carrying the x86_64 CUDA 12.9.1 runfile build arguments. Dispatch it from
   the branch with `publish=false`. nvhpc with CUDA is the one most likely to
   run out of runner disk.
2. `CONTRACT.md`, a new section, "GPU images":
   - the `-cuda` tag;
   - `CUDA_HOME`, `CUDA_VERSION` and `nvcc` on `PATH`;
   - the CUDA libraries resolvable through the linker cache and not only
     through `LD_LIBRARY_PATH`;
   - device code built `-arch=all-major`, and an app's own `-arch=` wins;
   - the driver stubs in the cache, so that the image builds and starts
     without a GPU, and the driver is the host's at run time (`--nv`, or the
     host's directory ahead on `LD_LIBRARY_PATH`);
   - HeFFTe's CUDA build and its architectures.

   Each promise is one that step 0 or the inspection above has shown to hold.
3. `check_base_contract.sh`: the same promises, checked in a `-cuda` image.
   - `nvcc` compiles a probe.
   - `ldconfig -p` resolves `libcudart.so.12` outside `stubs/`.
   - The probe's run on a GPU-less host reports the stub, which is the
     expected answer there.
4. **A GPU report in every `-cuda` image**, `/container/bin/report_gpus`,
   added to the contract's §3 tools. It is the probe above: which `libcuda`
   loaded, the driver and runtime versions, and the devices this process sees
   with their PCI bus IDs. It is to the GPU what `report_placement` is to the
   CPU, and it gives the runner a per-rank answer without involving an app
   (open question 3).
5. OSU's `launch` hook takes `OSU_BUFFERS` (for example `D D`, or `-d managed`
   for the collectives), so that its contract can drive the device-buffer
   runs of D7. It is copied into `hpcrun/tests/fixtures/app.d/osu/`.
6. `heffte.conf` names the directory HeFFTe installs to. `hello_world.cu`
   checks its errors, or is no longer used as a test.
7. Merge, then publish the six `-cuda` images to `ghcr.io/ncar/hpcdev-x86_64`.
   That is a public, outward step, taken by decision and not by default.

**Results, 2026-10-30.** Items 1-6 are on the factory branch `cuda-images`
(commits `782055f` and `afe601e`).

- **CI, `publish=false`.** All twelve images built and passed the contract
  check:
  - the six `-cuda` images, in run 41137691527, which took 88 minutes without
    a build cache;
  - the six CPU images, in run 41137694469, which took 22 minutes.
  - Runner disk was enough for nvhpc with CUDA.
- **Every `-cuda` image passes all of check 11:**
  - `CUDA_HOME=/container/cuda/12.9`;
  - the five libraries resolve through the linker cache outside `stubs/`;
  - nvcc's default is sm_50 to sm_120, and `-arch=sm_90` alone gives sm_90;
  - `report_gpus` runs and answers `CUDA driver is a stub library`, exit 2,
    as a GPU-less runner should;
  - `HEFFTE_ROOT` is `/container/heffte/2.4.1-cuda`.

  Every CPU image passes `EXPECT_GPU=nogpu` and skips the GPU checks. Check 10
  (`libheffte` in the linker cache, `lib64/`) passes in all twelve.
- **CI's OSU test hid a failure.** In both nvhpc `-cuda` images OSU's
  `util/kernel.cu` did not compile:
  - OSU runs `nvcc -cuda`, then `$CXX` on the output, and nvc++ 26.x rejects
    that output with a redeclaration in `_cplus_nvcc.h`;
  - OSU's own remedy, `--nvcchost --no_preincludes`, is applied only when
    `$CXX -V` says `pgc++`, and it fails too, as do the other flag
    combinations tried, and g++ as nvcc's host compiler.

  `build_osu-micro-benchmarks.sh` still exited 0, because nothing checked the
  configure and make chain and its last line ends `|| true`. That is how the
  August nvhpc image came to have no OSU.
- **The fix**, in `afe601e`:
  - nvhpc builds OSU `--enable-cuda=basic`, without the kernels. `D D`,
    `-d cuda` and `-d managed` still work; only point-to-point managed buffers
    (`MD`, `MH`) and the GPU compute in the overlap tests go. OSU's `app.yaml`
    says so.
  - The script exits 1 when the build, or the installed `osu_latency`, fails.

  Run in the August nvhpc-mpich-cuda and gcc14-mpich-cuda images on the login
  node, the script builds OSU and runs `osu_latency` in both (rc 0), and a
  forced download failure exits 1. CI run 41148533187 rebuilt the `-cuda` set
  with the fix in 13 minutes, from cache. All six pass the contract check
  again, and OSU builds and runs `osu_latency` in each: nvhpc with
  `--enable-cuda=basic`, the others with the kernels.
- **`hello_world.cu`** (item 6) is used by no build step or check; check 11's
  probes replace it.

### Step 2 -- the description

- `schema/cluster.json`:
  - `subclusters.<name>.images` gains `gpu` and `apps`, and its `required`
    drops to nothing, since a GPU node type might state only `gpu`;
  - `node` gains `gpus`.
- `sitefile.py`:
  - `image_target` becomes "the node type's images, key by key";
  - `image_sets`, `app_builds` and `render_images_mk` add the `cuda` word and
    the GPU target;
  - `target_conflicts` also compares GPU targets.
- `derecho.yaml` moves to `cpu` and `a100` as in D2. `cpu` is the default, so
  every existing Derecho experiment runs as it does today, and
  `sitegen derecho --write` regenerates `cluster.sh` and `images.mk`.
- Tests:
  - `apps/matrix.py derecho --table` lists the CPU images once and the
    `a100` apps once, on the `-cuda` bases;
  - `make derecho-stream` expects both sets;
  - the existing suite is unchanged.

**Done, 2026-11-02**, with these differences from the list above:
- **Derecho is `cpu` (the default) and `a100`.**
  - `cpu` states no `images:` of its own.
  - `a100` states `gpu: {runtime: cuda, target: sm80, arch: -arch=sm_80}`,
    `compilers: [nvhpc]` and `apps: []`, and takes the cluster's znver3 target.
  - Its node is as measured in step 0, and PBS offers it 64 CPUs and 498864mb
    (`pbsnodes deg0066`).
  - So `derecho` on `a100` is `leap-nvhpc-{mpich,openmpi}-cuda.sif`, `cpu` is
    unchanged, and `make derecho` builds all eight. It pulls the `-cuda` pair
    only once those are published.
- **No apps were added to either list.** `stream`, `hpl`, `nvstream` and
  `nvhpl` do not exist yet. Listing them would give `make` sets with no images,
  and the app workflow, by default, jobs that fail. Each is added with its
  contract in step 4. The `a100` naming is tested on a copy of the description
  instead: `leap-nvhpc-mpich-cuda-nvstream-znver3-sm80` from
  `leap-nvhpc-mpich-cuda`, built with `-tp=zen3` and `-arch=sm_80`.
- **Taken from step 3: the GPU request.** `node.gpus` reaches `cluster.sh`
  (`HPCRUN_GPUS_PER_NODE`, `_VENDOR`, `_MODEL`), and the job's select chunk
  ends `:ngpus=4`. Without it an `a100` experiment would have landed on a CPU
  node described as an A100 one. `validate` shows the GPUs on its node line.
- **Left for later:**
  - the `nvhpc/26.1` pin (D9), because it moves the CPU nodes' nvhpc cells,
    and goes in with the run that checks them;
  - `host_software` (D8), in step 3 as planned.
- **Open for step 4: how the description knows an app is contract-only (D3).**
  `nvstream` and `nvhpl` compile nothing, so they should carry no target. A
  name is made from the description alone today. Either the app says so in
  `apps/<app>/` and sitegen reads it, or the description's `apps:` entry does.
- **Schema.** `gpu` is a sub-cluster key only, and `node.gpus` is allowed in
  both `node:` blocks.
- **Checks.**
  - **`sitegen --check`** refuses:
    - a `cuda` node type whose node has no NVIDIA GPUs;
    - a GPU target without its arch, or a sub-cluster target without its march;
    - a sub-cluster compiler with no host module;
    - one GPU target spelled two ways.
  - **Tests:** `test_bench.sh` has 204 tests; it gains 9, and four are
    reworked: the three that took Derecho to be one node type now use a
    one-node-type copy of it, and its base set has two more images.

### Step 3 -- the run path (generic; no app named)

- ~~`jobfile.py`: the GPU request from `node.gpus.count`.~~ Done in step 2.
- `make_apptainer_launcher.sh`:
  - `--nv`;
  - the per-rank device of D5. It is chosen in a wrapper on the host side of
    `apptainer exec`, as `set_gpu_rank` did, because the local-rank variables
    are set there and the launcher does not use `--cleanenv`;
  - the GTL arm of D7, with its preload joined to a variant's;
  - a bind of `PALS_SPOOL_DIR`, or a refusal when it is not under a bound path.
    PALS keeps `apinfo` there, under the job's `TMPDIR`, and a rank that cannot
    read it fails in `PMI_Init` (step 0). This applies to the CPU node types
    too; it has held so far only because the operator's `TMPDIR` is on GLADE.
- `probe_topology.sh`: `gpus`, `gpu_model`, each GPU's NUMA domain (from
  `/sys/bus/pci/devices/<bus id>/numa_node`, so that it does not depend on
  `nvidia-smi`), and `mem_per_node_mb`. That last one is not GPU-specific: HPL
  sizes its matrix from memory, and nothing in the geometry ABI says how much
  there is.
- The geometry ABI (`APP_CONTRACT.md`): `HPCRUN_GPUS_PER_NODE`,
  `HPCRUN_GPUS_PER_RANK`, `HPCRUN_GPU_MEM_MB` and `HPCRUN_MEM_PER_NODE_MB`.
- `checks.py`, `validate` and `submit`: `requires.gpu` (D6), and the GPU
  target against the node type, as 5b did for the CPU target.
- `host_software` (D8):
  - `schema/cluster.json` gains the block, and `schema/app.json` gains
    `requires.host_software`;
  - `sitegen` emits each install's path and mount into `cluster.sh`, as it does
    for `host_libraries`;
  - the launcher binds it for a cell whose app requires it;
  - `validate` refuses one that is missing;
  - `run.meta` records the binary's sha256.
- `run.meta`: GPU model, driver, CUDA runtime (the `cuda` label), and each
  rank's device and its NUMA domain. The placement rules gain one: `gpu_far`,
  a warning when a rank's cores and its GPU are on different NUMA domains.
- `apps/smoke.sh` and the app workflow: the no-GPU skip of D6, and the
  `hpcdev.gpu*` labels.
- Tests: the off-cluster suite covers all of these with fixtures, as
  `test_bench.sh` already does for `pbsnodes` output with `ngpus`.

**Part 1 done, 2026-11-02: the launch path, enough for OSU on `a100`.**
- **`make_apptainer_launcher.sh`** on a node type whose `node.gpus.vendor` is
  `nvidia`:
  - adds `--nv`;
  - sources `lib/gpu_bind.sh` before the exec, so each rank gets one GPU;
  - in the `cray-mpich-abi` recipe, preloads GTL through
    `APPTAINERENV_LD_PRELOAD`, ahead of a variant's preload rather than over
    it, and refuses to start without the library.
  - `MPICH_GPU_SUPPORT_ENABLED` stays the app's or the experiment's to set.
- **On every node type, the launcher binds `PALS_SPOOL_DIR`** at run time,
  unless a site bind already covers it.
- **`lib/gpu_bind.sh`** is D5 as written:
  - the GPU on the NUMA domain of the rank's first core, chosen from the job's
    `CUDA_VISIBLE_DEVICES` UUIDs;
  - read from `/proc/driver/nvidia/gpus/*/information` and `/sys`, a few
    small files per rank instead of a call to `nvidia-smi`;
  - a UUID that is not on this node is dropped, because PALS gives every node
    the first node's list, and a node left with none uses all of its own GPUs;
  - a list of bare indices is left alone;
  - `HPCRUN_GPU_BIND=none` turns the binding off. It is an environment
    variable for now: a variant's `env:` may not set `HPCRUN_*`, so the
    experiment's `gpu_bind: none` waits.
  - Tried on the login node's two A100s: a rank on CPU 24 (NUMA 3) got
    03:00 (NUMA 3), and `report_gpus` in `leap-nvhpc-mpich-cuda` ran its
    kernel there with GTL preloaded.
- **`runner.sh`** on a GPU node type:
  - each cell's placement run logs every rank's GPU to `gpu_bind_<cell>.txt`;
  - `report_gpus`, part of the factory's contract for `-cuda` images, then runs
    once per rank into `gpus_<cell>.out`;
  - one line reports the ranks, their GPUs, whether each is NUMA-near, and on
    how many ranks a kernel ran;
  - a cell where a kernel did not run on some rank is skipped with its reason;
  - a far GPU adds the rule `gpu_far` to the row;
  - `run.meta` gains `gpus`, `gpu_driver` (from `/proc/driver/nvidia/version`)
    and `image_cuda` (the image's `CUDA_VERSION`).
- **`experiments/derecho-osu-gpu.yaml`**: OSU on `a100`, two ranks of 32 cores
  each, on the two nvhpc `-cuda` images: `osu_latency` with host buffers, then
  `osu_latency` and `osu_bw` with `D D` and `MPICH_GPU_SUPPORT_ENABLED=1`. It
  makes 6 one-node jobs. This is D7's first acceptance test, through hpcrun.
- **Tests:** `test_cluster.sh` gains 25: the launcher on a GPU node type and a
  CPU one, the joined preload, the spool bind, and the binding on a fixture of a
  Derecho A100 node, with its reversed NUMA order.

**Single copy, 2026-11-02: XPMEM in place of `NONE`, on both node types.**
- **What `derecho-osu-gpu` showed.** Every job passed, with each rank on its
  NUMA-near GPU. But Cray MPICH moved device buffers at 6.5 GB/s between two
  A100s, where the host Open MPI moved them at 84 GB/s. Cray's `intro_mpi(3)`
  says `MPICH_SMP_SINGLE_COPY_MODE=NONE`, which Derecho's description set, also
  turns off GPU IPC.
- **Job 8052051 (`a100_single_copy.pbs`)** tried `NONE`, `XPMEM`, `CMA` and the
  variable unset:
  - without `NONE`, device buffers reached 88 GB/s;
  - but host buffers over 8 KiB aborted the rank: MPICH fell back to CMA, and
    the container refuses `process_vm_readv` ("Operation not permitted");
  - XPMEM was never used. MPICH said "XPMEM symbols are not visible to Cray
    MPICH": they are weak, Cray's compiler wrappers link `libxpmem` into a
    native app, and an app built in an image has no such link.
- **Jobs 8052660 (`a100`) and 8052661 (`cpu`), `xpmem_check.pbs`**, with the
  host's `libxpmem` preloaded:
  - XPMEM worked between ranks in separate containers on both node types;
  - OSU's `-c` data check passed at every size, point to point and alltoall;
  - with the variable unset, MPICH chose XPMEM itself;
  - against `NONE`:

    | Node | Test | `NONE` | XPMEM |
    |---|---|---|---|
    | cpu | latency across sockets, 4 MiB | 1103 us | 122 us |
    | cpu | bandwidth across sockets, 4 MiB | 3.7 GB/s | 35 GB/s |
    | cpu | alltoall, 128 ranks, 64 KiB | 23.2 ms | 9.7 ms |
    | a100 | latency, host buffers, 4 MiB | 737 us | 120 us |
    | a100 | bandwidth, device buffers, 4 MiB | 6.5 GB/s | 88 GB/s |
    | a100 | alltoall, 4 ranks, device buffers, 1 MiB | 1100 us | 92 us |

  - small messages did not change: single copy starts at 8 KiB on host buffers
    and GPU IPC at 1 KiB, so device latency at 8 bytes stays near 16 us;
  - compute nodes have `libxpmem` only at `/opt/xpmem/lib64`. Cray's
    `/opt/cray/xpmem` is on the login nodes alone, so the first run of the
    job (8052251, 8052263) found no library.
- **The change:**
  - a new key in the cluster schema, `mpi.<family>.preload`: host libraries the
    host MPI needs and an image's app is not linked with. sitegen emits it as
    `bench_site_mpi_preload`, and refuses a path that no bind puts inside the
    container;
  - the launcher preloads it for every image of the family, ahead of GTL's
    and a variant's, and refuses to start if the file is missing;
  - Derecho's `mpich` and `mpich3` drop `MPICH_SMP_SINGLE_COPY_MODE=NONE`,
    preload `/opt/xpmem/lib64/libxpmem.so.0`, and bind `/opt/xpmem` where it
    exists;
  - on the login node, a singleton through the new launcher reports
    `MPICH_SMP_SINGLE_COPY_MODE = XPMEM`;
  - 8 more tests (5 in `test_cluster.sh`, 3 in `test_bench.sh`).
- **MPICH results on Derecho from before 2026-11-02 were measured with two
  copies.** Anything communication-heavy measures differently from now on, so
  old and new results are not directly comparable. Each results directory
  keeps its launcher, which records the setting.
- **Confirmed through hpcrun, 2026-11-04**, at `c4e92ff`:
  - `derecho-osu-gpu`, all 6 jobs finished, every rank on its NUMA-near GPU;
    no output has an XPMEM warning or an error:

    | Image | Test | 8 B | 1 MiB | 4 MiB |
    |---|---|---|---|---|
    | mpich | bandwidth, device buffers | 0.96 MB/s | 72 GB/s | 88 GB/s |
    | mpich | latency, device buffers | 15.9 us | 22 us | 56 us |
    | mpich | latency, host buffers | 0.51 us | 40 us | 154 us |
    | openmpi | bandwidth, device buffers | 1.1 MB/s | 63 GB/s | 84 GB/s |
    | openmpi | latency, host buffers | 2.5 us | 194 us | 758 us |

    The run wrote over the 2026-11-02 results in `derecho-osu-gpu/`; their
    6.5 GB/s is recorded above.
  - `derecho-osu` (2 nodes, 256 ranks, median of 3), against the October run
    (`runs/znver3-2026-10-22/osu`). The three images agree to within a few
    per cent; gcc14's:

    | Test | 16 KiB | 64 KiB | 1 MiB |
    |---|---|---|---|
    | mpich allreduce | 77 -> 57 us | 432 -> 140 us | 2764 -> 1107 us |
    | mpich alltoall | 18.4 -> 13.0 ms | 72.8 -> 56.1 ms | 1117 -> 932 ms |

    Allreduce is 2.5 to 3 times faster from 64 KiB. Alltoall gains less,
    1.2 to 1.4 times, because across two nodes most of its traffic is on the
    network, where single copy does not apply. Small messages and Open MPI's
    allreduce are unchanged.
  - The three Open MPI `osu_alltoall` jobs hit their 20-minute walltime, as in
    October. That is the site's `openmpi/5.0.9` falling back to TCP
    (`ImagePublishingPlan.md`, step 4), not this change: about 450 ms an
    alltoall at 1 KiB, the size both runs stopped at.
- **Open MPI** has single copy turned off the same way
  (`OMPI_MCA_btl_vader_single_copy_mechanism=none`) and was not tested. Its
  1.97 us host latency, against Cray MPICH's 0.5 us, may come from that.
- **Still to do in step 3**, as of 2026-11-04: the probe's GPU and memory
  keys, the geometry ABI, `requires.gpu` and `gpu_aware_mpi`, `host_software`,
  `MPICH_OFI_NIC_POLICY=GPU`, the `smoke.sh` skip, and the `nvhpc/26.1` pin.

**Part 2 done, 2026-11-09: what an app requires, and what it is told.**
Confirmed in jobs the same day: `derecho-osu-gpu` on a100 (jobs 8127891-96,
all 18 runs comparable; 88.0 GB/s Cray MPICH and 84.1 GB/s Open MPI device to
device, as before) and two `derecho-osu` cells of the gcc14 MPICH image on cpu
(8128274-75, within 0.4% and 6.6% of the 2026-11-04 runs). The probe reported
491520 MiB on a100 and 235520 MiB on cpu, the jobs' cgroup limits.
- **`probe_topology.sh`** writes five more keys to `topology.json`:
  - `mem_per_node_mb`: MemTotal, or the job's cgroup limit when that is
    smaller (cgroup v1 or v2);
  - `gpus`, `gpu_model` and `gpu_numa`, from `/proc/driver/nvidia` and
    `/sys`, as `gpu_bind.sh` reads them;
  - `gpu_mem_mb`, from one `nvidia-smi` call a job.
- **The geometry ABI** (`APP_CONTRACT.md`) gains `HPCRUN_MEM_PER_NODE_MB`,
  `HPCRUN_GPUS_PER_NODE` (0 on a CPU node), `HPCRUN_GPUS_PER_RANK` (1 while
  the runner binds, every GPU with `HPCRUN_GPU_BIND=none`) and
  `HPCRUN_GPU_MEM_MB`.
- **`requires:` in `app.yaml`** gains `gpu: cuda`, `gpu_aware_mpi` and
  `host_software: [names]`. `gpu_aware_mpi` without `gpu` is refused.
- **The job reads no YAML, so submit carries `requires:` to it.** `submit`
  reads the contract out of the image (the checkout's copy without apptainer)
  and writes `HPCRUN_REQUIRES_GPU`, `_GPU_AWARE_MPI` and `_HOST_SOFTWARE` into
  `job.env`. A job qsub'd by hand gets none of them, and the runner says so
  when the app's binary is not there.
- **`validate` and `submit` refuse, with exit 5:**
  - a GPU app on a node type without its GPUs;
  - a `-cuda` image on a node type without NVIDIA GPUs (its `hpcdev.gpu`
    label, else the `cuda` word of its name);
  - device code built for another GPU (`hpcdev.gpu_target` against the node
    type's `gpu.target`);
  - host software the cluster does not declare, or whose directory is missing
    for the image's MPI family. A path through a module's `${VAR}` is reported
    `unchecked`, and the launcher checks it in the job.
- **`host_software:` in the cluster description** (D8): `path` (`${mpi}` is the
  image's MPI family), optional `mount`, `lib_dirs` and `version`. sitegen
  writes it into `cluster.sh`. The launcher:
  - binds each install the app requires at its mount, or at its own path when
    no site bind covers it;
  - puts its `lib_dirs` on `LD_LIBRARY_PATH` after the MPI overlay's and before
    the site's;
  - refuses to start when the directory is not there.
- **`run.meta`** gains `host_software` (name, version, host path),
  `binary_sha256` (always: the image digest no longer says what ran) and
  `gpu_aware_mpi`.
- **GPU-aware MPI** (D7): for an app with `gpu_aware_mpi`, the Cray MPICH launcher
  exports `MPICH_GPU_SUPPORT_ENABLED=1` unless a variant set it first. On a node
  type without GTL it warns and leaves it off; the host Open MPI is unchanged.
- **`apps/smoke.sh`** resolves the contract and runs `prepare` and `launch`,
  then skips the run with `run skipped: host has no GPU` when `report_gpus`
  fails, or `run skipped: host software ... is not here` when the binary is
  missing. The app workflow turns each into a warning. It also stamps
  `hpcdev.gpu`, `hpcdev.gpu_target` and `hpcdev.gpu_arch`, and passes
  `APP_GPU_ARCH_FLAGS` (the node type's `gpu.arch`) to `build.sh`.
- **Fixed on the way:** `checks.host_contract` looked for `scripts/app.d/`,
  from before the layout of addendum 4.7, so `validate` had checked no
  checkout contract since.
- **Seen, not changed:** a `*` entry of `container.lib_dirs` is expanded by
  the shell before `_launcher_expand_dir` sees it. So every match goes on
  `LD_LIBRARY_PATH`, three `pals` and three `libfabric` directories on
  Derecho, rather than the newest one the comment promises. This was already
  so in the 2026-11-04 launchers. It belongs with the MPI settings study.
- **Tests:** `test_cluster.sh` 56 -> 73; `test_bench.sh` 210 -> 222.
- **After those jobs:**
  - each `results.jsonl` record gains a `geometry` block, the values its app
    was told (ranks, cores per node, L3 and NUMA domain, memory, GPUs per node
    and per rank, GPU memory). They were set per run and recorded nowhere, and
    a row could be grouped by hardware only through its job's `topology.json`;
  - `binary_sha256` in `run.meta` hashes the contract's `binary`, which a
    launch hook may not run: OSU's names `osu_alltoall` and runs `osu_bw`. Each
    record now carries `app.binary` and `app.binary_sha256` for the executable
    its argv starts, and `run.meta` names the binary it hashed;
  - `collect --best` failed on two cells that tie (every OSU cell has one
    `msg_bytes`) by comparing the rows themselves. Confirmed in jobs
    8128909-11.
- **From the review of PR #11** (2026-11-10):
  - `smoke.sh` reads a flow-style `requires: {...}` too, and finds out
    whether the host has the GPU or host software before the hooks run, so a
    `prepare` that declines without them is a skip, not a failure;
  - an image contract that does not parse or fails its schema is refused
    (exit 5) instead of read as requiring nothing. That needed
    `built_with_march`, which every app's `build.sh` appends, in the schema;
  - `contract_problems` stops at schema errors, so `requires: cuda` is exit
    3, not a traceback;
  - `gpu_bind` keeps an empty `CUDA_VISIBLE_DEVICES` (no GPUs), and
    `HPCRUN_GPUS_PER_RANK` counts the list a rank actually sees when the
    binding leaves it alone (indices, `HPCRUN_GPU_BIND=none`, empty);
  - the memory probe takes the smallest limit from the job's cgroup up to
    the root, and a probed `gpus: 0` overrides the profile's count;
  - every `${NAME}` in an `mpi.<family>.preload` entry is expanded, and a
    file no site bind exposes is bound by itself.
- ~~**For the factory:** OSU's `extract` calls the second column of the last
  line `latency_us` whatever the benchmark, so an `osu_bw` cell records MB/s
  as a latency and `collect` ranks it lower-is-better. The metric should be
  named for what the benchmark reports. The contract is the factory's; copy
  the fixture again when it changes.~~ **Done 2026-12-18**: factory #14, the
  fixture in #22, run on the 26.12 bases (step 5, "OSU on the 26.12 bases").
- **Still to do in step 3** (all three done 2026-12-21, on the 26.10 test
  stack: "Step 3 finished" below):
  - Derecho's `host_software:` entries, once the site install (D8) has a home
    on GLADE outside scratch;
  - `MPICH_OFI_NIC_POLICY=GPU`, which needs a per-node-type `env`. It matters
    only once a job spans nodes, and it touches the MPI settings study;
  - the `nvhpc/26.1` pin, for the same reason and because it moves the CPU
    nodes' nvhpc cells.

**Step 3 finished, on the 26.10 test stack, 2026-12-21.** The three items
above, each settled by what the stack holds:
- **The nvhpc pin: `nvhpc/26.9`**, in the site's `compiler_map`, so Casper
  has it too. Both test stacks have 26.9 and nothing else, and the bare name
  already loaded it, so every nvhpc cell since the switch (the 26.10 smoke,
  HPL and heFFTe runs) ran with it: the pin changes no figure, it only stops a
  later default from moving one. Its Open MPI is
  `openmpi/5.0.11/nvhpc/26.9`, the CUDA-aware build.
- **aws-ofi-nccl comes from the stack, not a site install.**
  `aws-ofi-nccl/1.19.0`, built with gcc 12.5.0 and libfabric 2.3.1, is the
  plugin the runs across nodes measured (2026-12-11 to 14). It is named by
  full path in `NCCL_NET_PLUGIN`, with `NCCL_NET_GDR_LEVEL=PHB` for GPUDirect
  RDMA, which is how those runs named it, from a variant. The module itself
  is not loaded: the job needs only the one file, under `/glade`, which the
  container already binds.
- **NCCL stays the archive's own (2.29.2).** The stack's `nccl/2.29.7-1`
  measured level with it, and `nvhpc/26.9`'s `comm_libs/12.9` holds 2.31.2,
  which nothing has measured. So `nvhpc_comm_libs` (D9's proposal) is not
  declared, and the archive's `lib/` copies stay in use.
- **The NIC policy: `MPICH_OFI_NIC_POLICY=GPU`.** Cray MPICH's default,
  `BLOCK`, deals local ranks to NICs in index order, with no regard to GPUs.
  `GPU` puts each rank on the NIC nearest the GPU it has selected, which is
  what the site's `set_gpu_rank` set and what FastEddy ran with. NCCL needs
  no such setting: it pairs each GPU with its NIC itself (`NET/Libfabric/0`
  and `/1`). Never measured here: no Cray MPICH job across A100 nodes has run
  with it, and the bare-metal OSU study (finding 5) ran without it, at 3.59 us
  and 23.6 GB/s between nodes, about one NIC's worth.
- **Where they go: `subclusters.a100.env`**, new. Each is a fact about the
  node type, not about an app or an MPI family, so the cluster description
  states it once and every job on that node type gets it, whatever its image.
  The launcher sets each per rank as a default (`export X="${X:-...}"`), the
  way it sets `MPICH_GPU_SUPPORT_ENABLED`: an experiment's variant that sets
  one first measures the alternative, which `--env` would not allow.
  `MPICH_OFI_NIC_POLICY` is harmless to an Open MPI image, which ignores it.
- **Open MPI and the plugin.** Under 25.10's `openmpi` module the plugin found
  no provider, because the module set `FI_PROVIDER=cxi+shm:lnx`. 26.10's
  `openmpi/5.0.11` sets no `FI_PROVIDER`, so that fix should no longer be
  needed; not yet run.
- **Next:** OSU with device buffers across two A100 nodes, Cray MPICH, `BLOCK`
  against `GPU` as variants, with `MPICH_OFI_NIC_VERBOSE=2` to log which NIC
  each rank took; then `derecho-nvhpl` on 2 and 4 nodes with no variant, for
  both families, to show the declared plugin gives what the variant gave.

**The 26.10 test stack, used now, 2026-12-21.** The remaining step-3 items
and the runs across nodes no longer wait for the site to publish
`ncarenv/26.10`. They use the Derecho test stack below, switched to by
sourcing its `use_modules`. Checked 2026-12-21:
- it holds `aws-ofi-nccl/1.19.0`, `nccl/2.29.7-1`, `nvhpc/26.9`,
  `cuda/12.9.1`, `openmpi/5.0.11`, `cray-mpich/8.1.32` and `9.1.0`, and
  `libfabric/2.3.1` and `2.5.1`;
- `module load ncarenv/26.10` then `module reset` gives `intel/2026.2.0`,
  `cray-mpich/8.1.32`, `libfabric/2.3.1`, `apptainer/1.5.3`,
  `cray-libsci/26.03.0` and `mkl/2026.2.0`.

Every module path, `host_software` path and `host_libraries` preload taken
from it lives under `/glade/derecho/scratch/bneuman/spack-tests/`, which is
scratch and someone else's.

> **Switch when production 26.10 is out.** Once `ncarenv/26.10` is in
> Derecho's own module tree, drop the `use_modules` line, point every path
> taken from the test stack at the production tree, rerun `hpcrun/sitegen
> derecho --write`, and rerun one cell of each app to show the figures held.

**A CUDA-aware host Open MPI: the site's 26.10 test stacks, 2026-12-04.**
Work on the site's side, done with another agent, built Open MPI with CUDA
in a Spack test stack for each cluster. It is the answer to D7's "Open MPI
waits", if it holds up. The test modules are switched to by sourcing:

```bash
# Derecho
source /glade/derecho/scratch/bneuman/spack-tests/derecho/26.10/envs/build/bin/use_modules
# Casper
source /glade/derecho/scratch/bneuman/spack-tests/casper/26.10/envs/build/bin/use_modules
```

The script replaces the module tree (`module --force purge`, then the
stack's own Lmod init), and `reset_modules` returns to the system's. It
checks `HPC_SYSTEM` against the stack's cluster.
- **What the Derecho stack holds** (inspected 2026-12-04, not run):
  - `openmpi/5.0.11` under `ncarenv/26.10` with `gcc/14.4.0`,
    `intel/2026.2.0` or `nvhpc/26.9`; Casper's has `5.0.10` as well;
  - the nvhpc build, `openmpi/5.0.11/nvhpc/26.9/gvv5`, is configured
    `--with-cuda` (`cuda/12.9.1`, which the module loads: the factory's CUDA
    12.9), and `ompi_info` lists the `cuda` accelerator, `smcuda` BTL,
    `cuda` coll and the `cuda` MPI extension;
  - the network is libfabric 2.5.1 through the `ofi` MTL and BTL, with UCC
    1.9; no UCX;
  - single copy is CMA: it is configured `--without-xpmem`, so the XPMEM
    result for Cray MPICH (step 3, "Single copy") does not carry over.
- **What it would change here:**
  - the `a100` node type's `openmpi` launcher could load this Open MPI in
    place of `openmpi/5.0.9/nvhpc/26.1/2z45`, and `gpu_aware_mpi` would then
    mean something for Open MPI too (D7 sets it only for Cray MPICH);
  - nvhpc 26.9, not 26.1: the pin question above becomes which nvhpc the
    26.10 stack ships;
  - the October TCP fallback of `openmpi/5.0.9` (the `osu_alltoall`
    walltimes) may be gone with libfabric 2.5.1; untested.
- **Not yet:** an OSU run with device buffers through it, on one node and
  across two. The stacks are in scratch and are tests, so `sites/` names
  none of it until the site publishes the 26.10 stack.

### Step 4 -- the apps

Two apps per benchmark, one per node type, with figures of the same names, so
that `hpcrun/collect` compares them directly. BabelStream, the first draft's
choice, is dropped: NVIDIA-STREAM is McCalpin's kernels on the GPU, so
McCalpin's own code on the CPU gives the closer comparison.

- **`stream` (CPU nodes): McCalpin's `stream.c` 5.10**, built from source with
  OpenMP and `APP_MARCH_FLAGS`. Its license allows redistribution.
  - `prepare` sets `STREAM_ARRAY_SIZE` at run time (the 5.10 source takes it as
    a define, so `build.sh` builds it to read the size from the environment, or
    builds a few sizes). The three arrays are at least four times the node's L3:
    512 MB on the CPU nodes, so 2 GB or more.
  - One rank a node with `OMP_NUM_THREADS` over every core is the STREAM run
    rules' configuration. Ranks on several NUMA domains are a variant.
  - Figures: `copy_gbs`, `scale_gbs`, `add_gbs`, `triad_gbs` (primary), and
    `valid=` from the solution check.
- **`stream` as written, 2026-12-04** (`apps/stream/`, not yet built in CI
  or run on a compute node). Two changes from the sketch above:
  - **`stream_mpi.c`, McCalpin's MPI version** (revision 1.8, the 5.10
    kernels), not `stream.c`. hpcrun runs every cell under the MPI launcher,
    and `stream.c` as N ranks is N unsynchronised copies writing into one
    `app.out`. `stream_mpi.c` spreads each array over every rank, puts a
    barrier around each kernel, and rank 0 reports the aggregate, so the
    `numa`, `ccd` and `pureMPI` placements are the same binary. The source
    is unmodified and checked by sha256.
  - **Two compiled sizes, not one sized at run time.** The size is a define
    in both versions, and patching it into a run-time value would make the
    code a variant. `build.sh` builds `stream_mpi` at 1e9 elements an array
    (8 GiB; 24 GiB for three, spread over the job's nodes: 4x the L3 of up
    to 8 Derecho nodes) and `stream_mpi.smoke` at 4e6. `launch` picks by
    `HPCRUN_SCALE`, and `prepare` declines a cell whose share does not fit
    in 90% of `HPCRUN_MEM_PER_NODE_MB`.
  - Smoke runs in the gcc14, nvhpc and oneapi mpich images on a login node:
    built, validated, all four figures extracted. `hpcrun/experiments/derecho-stream.yaml`
    sweeps 1x128, 2x64, 8x16, 16x8 and 128x1 on one node.
  - **First results, 2026-12-04** (app workflow run 47439271301; jobs
    8396701-06, and 8396870-72 for the openmpi images after the fix
    below; one node, 7.6 GiB arrays, 3 repeats a cell, every cell valid):
    - **Triad 233.5-234.2 GB/s in every cell**, whatever the compiler, MPI
      or split of the 128 cores: a 0.3% spread. Add 232.5-233.6, Scale
      209.7-210.5.
    - **Copy 322-325 GB/s, 40% above Triad.** First explained here as each
      compiler turning Copy into a streaming-store `memcpy`. Wrong for gcc
      and nvc (2026-12-07, `objdump`): their Copy is ordinary `vmovupd`
      stores, and only icx calls a `memcpy`. Why Copy is fast without
      streaming stores is open; the tuned runs below measure it.
    - **These are untuned figures, and the wrong ones to set beside
      NVIDIA's.** Scale, Add and Triad with ordinary stores read each
      destination line first, a transfer STREAM does not count, and none
      of gcc, icx or nvc emits streaming stores for them from any flag
      (`-qopt-streaming-stores=always`, `-Mnontemporal`, `-fast` change
      nothing). So `stream` now builds a second binary through STREAM's
      `TUNED` hook with streaming-store kernels (`stream_tuned.c`; nvc
      needs the `vmovntpd` written as inline assembly, since it compiles
      the intrinsic to an ordinary store), chosen by `STREAM_KERNELS` and
      labelled `kernels=tuned`. `derecho-stream` runs both as variants.
      Every app's optimization flags now come from `apps/<app>/flags`
      (`apps/README.md`).
    - **Flags against the tuned kernels, measured, 2026-12-07** (jobs
      8425868 and 8425910, outside hpcrun: one node, 1 x 128, one thread a
      core, two runs each, every run valid; `derecho-stream-flags/`).
      Triad, GB/s:

      | build | gcc 14.3 | icx 2026.1 | nvc 26.5 |
      |---|---|---|---|
      | `stream.c`, 2^28 elements, `-O3 -march/-tp -fopenmp`, `-mcmodel` | 235.8 | 236.4 | -- |
      | + `-fprefetch-loop-arrays` / `-qopt-streaming-stores=always` / `-fast` | 235.6 | 235.1-236.2 | 237.4 |
      | `stream_mpi.c -O3` | 234.5 | 234.5 | 234.0 |
      | + the same flags, or `-qopt-prefetch=3`, `-Mnontemporal` | 234.5 | 234.3 | 234.2 |
      | `stream_mpi.c`, tuned kernels | **327.2** | **327.0** | **327.0** |

      No flag put a `vmovntpd` into any binary, on either source. The
      `-mcmodel=large` that `stream.c`'s static arrays need is `medium` for
      nvc, which rejects `large`.
    - **The sweep, standard and tuned** (`derecho-stream`, jobs
      8426025-30; 6 images x 5 placements x 2 kernel kinds, 3 repeats,
      180 runs, all valid, every placement ok). Median Triad by cell:
      standard 233.5-234.4 GB/s, tuned 326.6-327.2 GB/s, so +40% in every
      image and placement. Tuned Copy 328.2-328.7, Scale 328.2-328.7, Add
      326.4-327.0. Placement changes nothing: 2 x 64 (`socket`) is within
      0.1% of 1 x 128 and of 128 x 1. **The CPU node's figure for the
      comparison is Triad 327 GB/s, tuned** -- 80% of its 409.6 GB/s
      peak; Copy's 324 GB/s with ordinary stores was already near it.
    - **Not the container** (job 8426570, `derecho-stream-baremetal/`,
      one node, 1 x 128, THP `always`). Derecho's own compilers, unmodified
      `stream.c`, no container, Triad: gcc 14.3 235.5-235.9, icx 2025.3
      (`-qopt-streaming-stores=always`) 235.7, CCE 19 236.1-236.2, nvc 26.1
      (`-fast`) 237.5-237.6 GB/s, none with a `vmovntpd`. The same gcc
      binary inside the image: 235.4-235.5. The tuned binary in the same
      job: 327.0-327.1. Derecho has no AOCC, whose `-fnt-store` is how
      untuned Milan results usually get streaming stores; CCE rejects it.
    - **Tuned kernels by pragma, not intrinsics, 2026-12-08.** The
      repository tests compilers, not the hardware, so the tuned binary
      now asks for streaming stores the portable way:
      `stream_tuned.c` is McCalpin's stubs with
      `parallel for simd nontemporal(<dst>)` (OpenMP 5.0), and what each
      compiler does with the request is a result, recorded in the image's
      `app.yaml` as `built_findings` (clause accepted or rejected, and the
      non-temporal stores in each kernel). `build.sh` no longer refuses a
      tuned binary without streaming stores. Checked by building in the
      leap znver3 mpich images:

      | compiler | clause | non-temporal stores, copy/scale/add/triad |
      |---|---|---|
      | icx 2026.1, `-qopenmp -qopt-dynamic-align` | accepted | 3/3/3/3 (`vmovntpd`; `vmovntps` in Copy; `movntsd` at the loop ends) |
      | icx 2026.1, `-fopenmp`, or without `-qopt-dynamic-align` | accepted | 0/0/0/0 |
      | gcc 14.3 | accepted, ignored | 0/0/0/0 (its tuned Copy calls `memcpy`) |
      | nvc 26.5 | **rejected** (a compile error; built without it) | 0/0/0/0 |

      The first images (app workflow run 48144055284) record icx's Copy
      as 0: `build.sh` then counted only `vmovntpd`, and icx's Copy
      streams with `vmovntps`. Counted in any form since.

      Two consequences for the build: the OpenMP probe now tries
      `-qopenmp` first, because icx also takes `-fopenmp`, under which
      clang's front end outlines the parallel region before Intel's
      optimiser sees the loop (`.omp_outlined`), and the clause is lost;
      `-qopenmp` adds `-fopenmp-late-outline` and keeps it (`.extracted`).
      Both link the same runtime, `libiomp5`. And `apps/stream/flags`
      gives oneapi `-O3 -qopt-dynamic-align`. Both change the **standard**
      oneapi binary too (no `vmovntpd` in its kernels, but different
      peeling and OpenMP lowering), so the standard figures above are
      not from today's build. The intrinsic kernels' 327 GB/s stays the
      reference for what the node gives with streaming stores.
    - **The sweep with pragma kernels** (`derecho-stream`, jobs
      8450255-60, `derecho-stream-pragma/`; 180 runs, all valid, every
      placement ok). Median over both MPIs and the five placements, GB/s,
      against the intrinsic sweep (jobs 8426025-30):

      | compiler | kind | Copy | Scale | Add | Triad |
      |---|---|---|---|---|---|
      | icx | tuned, pragma | 328.5 | 328.5 | 326.7 | **326.9** |
      | gcc | tuned, pragma | 323.8 | 210.1 | 232.9 | 234.1 |
      | nvc | tuned, pragma | 323.3 | 210.1 | 232.8 | 233.9 |
      | all | tuned, intrinsics | 328.4-328.7 | 328.5-328.6 | 326.7-326.9 | 326.8-327.0 |
      | icx | standard, now | **208.0** | 207.1 | 233.1 | 234.2 |
      | icx | standard, before | 323.0 | 209.8 | 232.7 | 233.9 |
      | gcc, nvc | standard | 323.2-323.7 | 210.1-210.2 | 232.9-233.0 | 233.9-234.0 |

      - **icx with the pragma matches the intrinsics** in every kernel, to
        0.1%: the clause is enough, with the right flags.
      - **gcc's and nvc's "tuned" are their standard kernels**, as their
        builds recorded: within 0.2% of standard in every kernel.
      - **icx's standard Copy fell from 323 to 208 GB/s, a regression
        from `-qopenmp`.** Under `-fopenmp`, icx turned McCalpin's Copy into
        a call to `_intel_fast_memcpy`, which streams; under `-qopenmp` it
        compiles it as a loop of `vmovups` stores. 208 is what Copy would
        report if each store first read its line (208 x 3/2 = 312 GB/s
        moved), but that is a reading, not a measurement. Not seen in gcc or nvc,
        whose standard Copy is also a loop of ordinary stores and still
        gets 323 -- the open question above about why their Copy is fast.
        Scale also fell 1.3%. Add and Triad are unchanged.
    - **HPCG under `-qopenmp`** (`derecho-hpcg`, jobs 8451369-74,
      `derecho-hpcg-qopenmp/`; 2 nodes, 54 runs, all valid, every
      placement ok). HPCG's probe took the same change. oneapi + mpich
      against its 2026-09-30 run (`-fopenmp`, an older base image), median
      GFLOPS: pureMPI 85.90 -> 86.18, ccd 73.37 -> 73.42, numa 43.35 ->
      43.52 -- within the repeats' spread, so no effect. HPCG has no loop
      icx turns into `memcpy`. Across the sweep, oneapi leads by 1.5% at
      ccd and 2-5% at numa; mpich beats openmpi by 6-10% in the threaded
      placements and by 2% in pureMPI. gcc14 + mpich pureMPI was erratic
      (54.0, 67.2, 82.2 in successive runs, every other cell within 1%)
      -- cause unknown, not yet rerun; read nothing into it.
    - **The PR #13 images, run end to end, 2026-12-09** (images from app
      workflow run 48387183840 for STREAM and 48401872136 for HPCG and
      HeFFTe, both at `85bff14`; results in `2026-12-pr-13-test/`).
      `derecho-stream` (jobs 8465507-12, 1 node, 180 runs),
      `derecho-hpcg` (jobs 8465516-21, 2 nodes, 54 runs) and `derecho-simd`
      (job 8465514, 1 node, 9 runs): every run comparable, every
      placement ok. Each results directory has `labels.txt`, and
      `collect` shows the BUILD column from `app.yaml`'s `built_with_*`.
      - STREAM repeats the table above to 0.6%: icx tuned Triad 326.7-327.2
        GB/s against 233.8-234.6 standard; gcc's and nvc's tuned within
        0.2% of their standard, as their 0 non-temporal stores say; icx's
        standard Copy 207.9-208.6, the `-qopenmp` regression, unchanged.
      - HPCG repeats `derecho-hpcg-qopenmp/` within 2.1% in every cell
        (median GFLOPS; oneapi within 0.6%), and gcc14 + mpich pureMPI,
        erratic there (median 67.2), is steady: 85.89, 85.91, 85.87. The
        earlier spread was that job's, not the image's.
      - `derecho-simd`'s three FFTW builds are within 0.2% of each other
        (0.1795-0.1799 s, 100.7-100.9 GFLOP/s): the avx512 build dispatches
        to its AVX2 codelets on Zen 3 and loses nothing.
    - **Compilers NCAR does not offer: aocc and gcc16, 2026-12-09/10.**
      The factory's single-image workflow gained a `gcc16` choice
      (NCAR/hpc-dev-container-factory#12: gcc 16.1.0, mpich only, since the
      factory builds no gcc16 with Open MPI 5.0.10) and published
      `leap-aocc-{mpich,openmpi}` and `leap-gcc16-mpich` at 26.12. Derecho's
      `images:` lists both compilers, and a new `images.exclude` keeps them
      to stream and drops gcc16 + openmpi; both map to `gcc/14.3.0` on the
      host, which picks only the host MPI's build. App images at
      `image_version=26.12`, the new bases' only dated tag.
      - **What the builds record.** aocc 5.2.0 (clang 17) and gcc 16.1
        take `-fopenmp`, accept the `nontemporal` clause and emit no
        non-temporal stores for it, as clang's early outlining does for
        icx under `-fopenmp`. aocc's own `-fnt-store=aggressive`
        (`apps/stream/flags`) streams every kernel, standard and tuned;
        plain `-fnt-store` adds none, as it streams only a loop whose trip
        count it knows to be large, and `stream_mpi.c`'s is computed at
        run time.
      - **gcc's fast Copy is not `memcpy`.** gcc16's standard binary has
        no call to `memcpy` and no non-temporal stores, yet its Copy runs
        at 324 GB/s, against aocc's 208 (without the flag) from the same
        kind of loop. Why is still open; the loops have not been compared.
      - **The sweep** (`derecho-stream`, jobs 8473529-37,
        `derecho-stream-half/`; 9 images, 324 runs, all valid, every
        placement ok). It adds `half`: 1 rank x 64 threads bound to all
        128 cores (`cores_per_rank: 128`) under `OMP_PROC_BIND=spread`, one
        thread on every other core, four to each CCD. GB/s, mean of mpich
        and openmpi (gcc16: mpich only):

        | compiler | kind | placement | Copy | Scale | Add | Triad |
        |---|---|---|---|---|---|---|
        | aocc, `-fnt-store=aggressive` | standard | node | 328.4 | 328.6 | 325.2 | 325.3 |
        | aocc, `-fnt-store=aggressive` | standard | **half** | **345.5** | **345.4** | **343.7** | **343.7** |
        | icx | tuned, pragma | node | 328.5 | 328.5 | 326.7 | 326.9 |
        | icx | tuned, pragma | **half** | **345.5** | **345.5** | **344.3** | **344.4** |
        | gcc14 | standard | node | 324.1 | 209.8 | 232.5 | 233.5 |
        | gcc14 | standard | half | 338.0 | 218.8 | 242.0 | 243.3 |
        | gcc16 | standard | node | 324.2 | 210.2 | 233.2 | 234.1 |
        | gcc16 | standard | half | 338.1 | 219.2 | 242.6 | 243.7 |
        | nvc | standard | node | 323.4 | 210.1 | 232.6 | 233.5 |
        | nvc | standard | half | 339.8 | 219.7 | 241.8 | 242.6 |
        | icx | standard | node | 207.9 | 206.8 | 232.7 | 233.6 |
        | icx | standard | half | 216.9 | 215.9 | 241.9 | 243.0 |

        - **Half the threads, 4-5% more bandwidth**, in every kernel and
          every compiler: 344 GB/s Triad with streaming stores, against
          326-327 on all 128 cores. The other placements (node, socket,
          numa, ccd, pureMPI) stay at 326-327.
        - **aocc's `-fnt-store=aggressive` matches icx's pragma** from
          McCalpin's unmodified kernels, standard and tuned alike (its
          tuned are within 0.5%, but for one openmpi Scale median of
          338.8). Without the flag (`derecho-stream/`, 2026-12-09) aocc
          was icx's standard: 208.7 Copy, 233.6 Triad at node.
        - **gcc16 is gcc14**, to 0.3% in every cell.
        - **Spread is close where a rank has as many threads as cores.**
          The experiment now binds spread throughout (`half` needs it); the
          five other placements repeat 2026-12-09's close-bound sweep
          (`derecho-stream/`) to 0.5% for the images that did not change.
      - **The runner learned `cores_per_rank`** for `half`: the product held
        to the node is ranks x cores a rank, `validate` refuses a span
        narrower than the threads or a wider one bound other than spread,
        and the placement check judges straddling by the span. A new rule,
        `spread_short`, fails any spread rank whose threads reach fewer L3
        groups than its span holds, or than it has threads when it has
        fewer (`fixtures/spread_half_mpich.out`, captured from this sweep,
        and five derived: an SMT placement and a thin spread are no
        failure, and one well-spread rank does not hide a packed one).
    - **Where these results are.** Every results directory named in
      this step (`derecho-stream*/`, `derecho-hpcg-qopenmp/`) is under
      `/glade/derecho/scratch/kedziora/hpc-dev-app-runners-results/2026-12-stream/`,
      except the compiler experiment's (`derecho-stream/`,
      `derecho-stream-aocc-ntstore/`, `derecho-stream-half/`), which are
      under `2026-12-compilers/` beside it. All are outside the
      repository; their `job.json` still records the path they
      were written to. New runs set `HPCRUN_RESULTS_ROOT` to keep them out.
    - **Fixed on the way:** Open MPI 5 refused the 1x128 cell (exit 254,
      "bound to CPUs in more than one package"), and `pe=` admits no
      binding but core or hwt. `mpi_launch_flags` now leaves a rank wider
      than a socket unbound (`--map-by ppr:1:node --bind-to none`), and
      OpenMP pins its threads; the placement check passes it. And
      `collect --best` ranks only the figures an app declares, not every
      number it prints (`threads_counted`, `array_mib`).
- **`nvstream` (A100 nodes): NVIDIA-STREAM 26.2.0** (`stream_test`, from the
  archive, D8).
  - It is not MPI. Each rank runs one copy on the GPU the runner gave it, and
    the launch passes `-d 0`, because each rank sees only its own GPU.
  - `prepare` chooses `-n` from `HPCRUN_GPU_MEM_MB`: a fixed fraction of the
    40 GB, far past the 40 MB of L2.
  - A small wrapper in the app writes each rank's output to its own file.
    `extract` reports the same four figures, summed across ranks, and the
    slowest rank's Triad.
  - Results are labelled as NVIDIA's variant of STREAM, as McCalpin's rule 3b
    asks.
  - **Done, 2026-12-10.** As designed, with these specifics:
    - **The install** (D8): `sites/ncar/install_nvidia_hpc_benchmarks.sh`
      holds NVIDIA's two URLs and the archives' sha256, downloads, checks
      and unpacks. Installed in `/glade/work/kedziora/nvidia-hpc-benchmarks/`
      (fresh downloads matched the August copies' checksums). Derecho
      declares it as `host_software: nvidia_hpc_benchmarks`, the `cuda12`
      tree, mounted at `/opt/nvidia-hpc-benchmarks` -- step 3's last
      `host_software` item.
    - **Contract-only images** (D3, the open question of step 2): an app
      says so with `apps/<app>/contract-only`, which `sitefile` reads. Its
      tag names no target and its build gets no target flags:
      `leap-nvhpc-{mpich,openmpi}-cuda-nvstream`, on the 26.11 `-cuda`
      bases (app workflow run 48626483970). `validate` accepts their empty
      `hpcdev.target` and `hpcdev.gpu_target` on `a100`.
    - **The arrays**: 2^28 elements a GPU, the largest power of two whose
      three arrays fit in a quarter of its 40 GB; `stream_test` reports
      16384 MB allocated. It checks no results, so `valid=true` says only
      that every GPU printed its table.
    - **The sweep** (`derecho-nvstream`, jobs 8474775-76, 1 node, 4 ranks
      x 16 cores, one a GPU on its NUMA domain; 6 runs, all valid, every
      placement ok, a kernel on 4/4 GPUs), GB/s, median of 3:

      | image | Copy | Scale | Add | Triad | slowest GPU's Triad |
      |---|---|---|---|---|---|
      | nvhpc + mpich, `-cuda` | 5614.9 | 5608.3 | 5530.7 | **5529.8** | 1380.6 |
      | nvhpc + openmpi, `-cuda` | 5615.3 | 5608.3 | 5531.9 | **5534.3** | 1381.2 |

      1.38 TB/s Triad a GPU, 89% of the A100's 1555 GB/s, as in step 0's
      hand-run check; 5.53 TB/s a node, 16.1 times a CPU node's best (344
      GB/s, `half` with streaming stores). The MPI family does not matter:
      `stream_test` is not an MPI program, and both archives' binaries
      have one sha256. The GPU driver is now 595.91.07 (580.65 in October).
      Results in `/glade/derecho/scratch/kedziora/hpc-dev-app-runners-results/2026-12-nvstream/`.
- **`nvhpl` (A100 nodes): HPL-NVIDIA 26.02.04** (`xhpl`, from the archive, D8),
  one rank per GPU.
  - `prepare` writes `HPL.dat` from the archive's `sample-dat/HPL-<n>GPUs.dat`
    shape: N from the GPUs' memory (about N^2 x 8 bytes, roughly 0.9 of
    4 x 40 GB at `node` scale, which gives N about 134,000; small at `smoke`),
    NB 1024, and P x Q from the rank count (2 x 2 for one node), column-major.
  - `extract` reads HPL's result line (`gflops`, primary) and the residual
    check (`valid=`).
  - **No AVX-512.** Checked 2026-10-30: neither binary names a `%zmm` register,
    and `xhpl` is AVX2 code, so both run on Milan.
  - **Done, 2026-12-10.** As designed, with these specifics:
    - **Contract-only**, like `nvstream`: `leap-nvhpc-{mpich,openmpi}-cuda-nvhpl`
      on the 26.11 `-cuda` bases (app workflow run 48657907712), binding the
      same `host_software: nvidia_hpc_benchmarks`. No runner change.
    - **N is not 0.9 of the memory.** At 0.85, N = 134144, HPL-NVIDIA
      reported 38.2 GiB of buffers a GPU (33.5 GiB of matrix, the rest its
      workspace) beside 2.6 GiB of system use under mpich and 4.5 GiB under
      Open MPI: the mpich run fit, at 64.65 TFLOP/s, and the Open MPI one
      ran out of memory in `cudaMalloc`. `prepare` now keeps 12 GiB of
      each GPU back (`NVHPL_GPU_RESERVE_MB`) and fills the rest: N =
      121856 on four 40 GB A100s, 35-37 GiB used. The same rule gives
      190464 for four 80 GB GPUs, the N of NVIDIA's own `HPL-4GPUs.dat`.
      NB 1024, P x Q as square as the rank count divides, P <= Q. At
      `smoke`, N = 20480. `NVHPL_N` overrides.
    - **The launch**: `run_xhpl` sources the archive's
      `hpc-benchmarks-gpu-env.sh`, so NCCL and NVSHMEM come from the
      archive's `lib/` and each MPI family gets NVIDIA's settings (the Cray
      ones for mpich), and sets what `hpl.sh` would. NCCL from the
      `nvhpc/26.1` module (D9) is not used: step 0 found the two equal, and
      the pin would move the CPU nodes' nvhpc cells. It stays the way to one
      NCCL for every GPU app, once that pin is made.
    - **`extract`** reads the `WC` result line, HPL-NVIDIA's per-GPU rate
      in parentheses, and the residual check; the norms printed after the
      check begin with `||Ax-b||_oo` too, and are not it.
    - **The sweep** (`derecho-nvhpl`, jobs 8476627-28, 1 node, 4 ranks x 16
      cores, one a GPU on its NUMA domain; 6 runs, all PASSED, every
      placement ok), median of 3:

      | image | TFLOP/s | a GPU | HPL time | N | residual |
      |---|---|---|---|---|---|
      | nvhpc + mpich, `-cuda` | **63.27** | 15.82 | 19.07 s | 121856 | 2.9e-4 |
      | nvhpc + openmpi, `-cuda` | **65.04** | 16.26 | 18.55 s | 121856 | 2.9e-4 |

      81-83% of four A100s' 19.5 TFLOP/s FP64 tensor peak, against step 0's
      53.7 at N = 100352. Each image's three runs agree within 0.2%, and
      the development runs (jobs 8476331-32) gave the same, so Open MPI's
      2.8% lead is real. Unlike `stream_test`, the two archives' `xhpl`
      differ (sha256 `cfa61717...` mpich, `3e16dd09...` openmpi), as do the
      host MPIs; which one makes the difference is not known.
      Results in `/glade/derecho/scratch/kedziora/hpc-dev-app-runners-results/2026-12-nvhpl/`.
    - **Across nodes (2026-12-11).** The same four GPUs and N = 121856, as
      1 node x 4, 2 nodes x 2 and 4 nodes x 1 ranks (`placement.nodes`,
      `derecho-nvhpl.yaml`), with four network setups. The two plugin setups
      ran from scratchpad experiments, because they name the 26.10 test
      stack's scratch paths (`use_modules`):
      - NCCL over TCP sockets (`HPL_P2P_AS_BCAST=1`, the archive's NCCL
        2.29.2, no plugin);
      - the broadcast over host MPI (`HPL_P2P_AS_BCAST=3`);
      - the plugin with the archive's NCCL (26.10's `aws-ofi-nccl/1.19.0`
        through `NCCL_NET_PLUGIN`, `NCCL_NET_GDR_LEVEL=PHB`);
      - the plugin with 26.10's `nccl/2.29.7-1` (`NCCL_PATH`, which the
        archive's env script honours).

      TFLOP/s, median of 3; every completed run PASSED, and repeats agree
      within 1%:

      | setup | mpich 1 | mpich 2 | mpich 4 | openmpi 1 | openmpi 2 | openmpi 4 |
      |---|---|---|---|---|---|---|
      | one node, NVSHMEM off | 63.4 | | | 61.1 | | |
      | one node, NVSHMEM on | segfaults | | | **64.6** | | |
      | NCCL over TCP sockets | | 57.3 | 20.5 | | 54.2 | 16.3 |
      | broadcast over MPI | | 56.8 | 20.3 | | 54.1 | 16.4 |
      | plugin, NCCL 2.29.2 | | **63.9** | **61.0** | | 61.1 | 57.5 |
      | plugin, NCCL 2.29.7 | | 63.4 | 60.8 | | 61.1 | 57.5 |

      (Open MPI's plugin rows are with the lnx settings below; with
      `FI_PROVIDER=cxi` instead, 60.7-60.8 and 57.8.)
      - **The plugin is what makes more than one node pay.** Over sockets,
        four nodes give a third of one node; with the plugin, 96% (mpich)
        and 94% (Open MPI). NCCL's log shows "Loaded net plugin Libfabric",
        provider `cxi`, and every channel between nodes `GDRDMA`, each rank
        on the NIC beside its GPU (`NET/Libfabric/0` and `/1`). The NCCL
        version changes nothing.
      - **The broadcast over MPI doesn't help:** the row swaps still go
        through NCCL, over sockets.
      - **Under the `openmpi` module the plugin finds no provider** ("No
        eligible providers") and NCCL quietly uses sockets: the module's
        `FI_PROVIDER=cxi+shm:lnx` matches no provider (the bare-metal OSU
        study, `/glade/derecho/scratch/kedziora/runs/osu-baremetal-2026-10-22/`,
        finding 3). `FI_PROVIDER=cxi`, or the study's
        `FI_PROVIDER=lnx,cxi,shm`, `FI_LNX_PROV_LINKS=cxi+shm`,
        `OMPI_MCA_mtl_ofi_provider_include=lnx`, `OMPI_MCA_mtl_ofi_av=table`
        and `OMPI_MCA_btl_tcp_if_include=hsn0`, fixes it; the two are within
        0.7%. `NCCL_NET=Libfabric` (the 1.19 plugin's name, not "AWS
        Libfabric") makes a missing plugin fail rather than fall back.
      - **NVSHMEM must be off between nodes.** The openmpi archive leaves it
        on, with an InfiniBand remote transport, and every 2- and 4-node run
        failed at its init ("Peer GPU 0 is not accessible"). `run_xhpl` now
        sets `HPL_USE_NVSHMEM=0` when `HPCRUN_NODES > 1`, unless the
        experiment sets it. The mpich archive turns it off itself, and
        forcing it on segfaults rank 0.
      - **NVSHMEM is Open MPI's lead on one node:** 64.6 with it, 61.1
        without. With it off, Open MPI trails mpich by 4-5% at every node
        count.
      - **Settings reported to work well at NERSC add nothing (2026-12-14,
        jobs 8519234-37).** The set: `FI_CXI_RDZV_GET_MIN=0`,
        `FI_CXI_SAFE_DEVMEM_COPY_THRESHOLD=16777216`,
        `FI_CXI_DISABLE_HOST_REGISTER=1`, `NCCL_CROSS_NIC=1`,
        `NCCL_SOCKET_IFNAME=hsn`, `NCCL_NET_GDR_LEVEL=PHB` and
        `FI_MR_CACHE_MONITOR` unset. `NCCL_NET` was `Libfabric`; NERSC's is
        "AWS Libfabric", an older plugin's name. Open MPI kept the lnx settings.

        | TFLOP/s, median of 3 | mpich 2 | mpich 4 | openmpi 2 | openmpi 4 |
        |---|---|---|---|---|
        | the plugin setup above | 63.9 | 61.0 | 61.1 | 57.5 |
        | the NERSC set | 63.6 | 60.5 | 61.0 | 56.8 |
        | the plugin setup + the two `FI_CXI_*` only | 63.6 | 60.5 | 61.0 | 56.9 (2 runs) |

        The two new rows agree within 0.2%. Both are 0.2-1.2% under the
        first, probably other nodes rather than the settings. Every run went
        through the plugin with GPUDirect RDMA. `NCCL_CROSS_NIC=1` opened more
        channels on 2 nodes (63-64 against 56), on the same two NICs. The
        4-node Open MPI job ran out of its 20 minutes in its last run.
      - **Cray MPICH's GPU path for the broadcast is no faster than NCCL
        (2026-12-14, jobs 8520129-31, mpich).** HPL-NVIDIA has no NCCL-free
        mode. Its `TUNING` and the variables built into `xhpl` offer the
        panel broadcast over CUDA-aware MPI (`HPL_P2P_AS_BCAST=2`), but the
        row swaps stay on NCCL or NVSHMEM. The MPI side was set as the
        bare-metal OSU study recommends (findings 5, 7, 9, 22):
        - `MPICH_GPU_SUPPORT_ENABLED=1` and `MPICH_GPU_IPC_THRESHOLD=512`;
        - GTL and XPMEM, which the launcher already preloads;
        - GDRCopy, the site's `gdrcopy/2.5.1` `libgdrapi.so.2` through
          `APPTAINERENV_LD_PRELOAD`.

        MPICH reported its GPU support and IPC on, and XPMEM within a node.
        Each job ran the four setups on the same nodes. TFLOP/s, median of 3,
        all PASSED:

        | broadcast | row swaps | 1 node | 2 nodes | 4 nodes |
        |---|---|---|---|---|
        | NCCL (control) | NCCL, plugin | **63.6** | **63.1** | **59.8** |
        | GPU-aware MPICH + GDRCopy | NCCL, plugin | 60.9 | 60.2 | 59.6 |
        | GPU-aware MPICH, no GDRCopy | NCCL, plugin | 60.9 | 60.2 | 59.7 |
        | GPU-aware MPICH + GDRCopy | NCCL, TCP sockets | 60.9 | 54.3 | 20.1 |

        - MPICH's broadcast is 4.3-4.6% slower on 1 and 2 nodes, where some
          of it crosses NVLink, and level on 4, where every broadcast
          crosses Slingshot. That matches the study, where MPICH and NCCL
          are close at the megabyte sizes HPL broadcasts.
        - GDRCopy changes nothing; it helps messages of hundreds of bytes.
        - Without the plugin, MPICH doesn't rescue the TCP case: the row
          swaps set the pace.
        - So `nvhpl` keeps `HPL_P2P_AS_BCAST=1`. The study's MPICH settings
          are for apps that pass GPU buffers to MPI themselves.
        - The control gave 59.8 on 4 nodes here, against 61.0 in earlier
          jobs: other nodes. Compare each row with its own job's control.
      - Results in `.../2026-12-nvhpl/` (`derecho-nvhpl-nodes`,
        `derecho-nvhpl-ofi`, `derecho-nvhpl-ofi-nccl2297`, `openmpi-nodes`,
        `openmpi-ofi-cxi`, `openmpi-ofi-lnx`, `nvshmem-1node`, `nersc-mpich`,
        `nersc-openmpi`, `mpich-gpumpi`), every run and the tables in
        `nvhpl-across-nodes.xlsx`.
- **`hpl` (CPU nodes): netlib HPL 2.3 on the base's OpenBLAS** (CBLAS; serial, so one rank
  a core), CPU nodes only to begin with.
  - `prepare` writes `HPL.dat`: N from `HPCRUN_MEM_PER_NODE_MB` and the node
    count (about 80% of memory at `node` scale, small at `smoke`), and P x Q
  from the rank count.
  - HPL's residual check gives `valid=`.
  - HPL's time is spent in DGEMM, which OpenBLAS dispatches at run time, so this
    is not the "first compute-bound app" that 5b wanted for measuring an app's
    own tuned loops.
  - **Done, 2026-12-14.** As designed, with these specifics:
    - **MPI only**, one rank a core: the base's OpenBLAS (0.3.30,
      `DYNAMIC_ARCH`) is single-threaded. CBLAS through `HPL_CALL_CBLAS`,
      HPL's own `Make.<arch>` (not its autoconf), OpenBLAS in the rpath.
      `leap-{oneapi,gcc14,nvhpc}-{mpich,openmpi}-hpl-znver3`, app workflow
      run 49352112012. aocc and gcc16 are excluded, as for `hpcg`.
    - **`HPL_dlamch.c` at `-O0`.** HPL builds it with `CCNOOPT`, no `-O`
      flag, which gcc takes as `-O0` and icx as `-O2`. Under icx, eps came
      out 0, every residual `inf`, every check FAILED. `build.sh` says
      `-O0`. `-fp-model=precise` alone did not fix it.
    - **`prepare`**: N fills `HPL_MEM_FRACTION` (0.8) of the job's memory,
      `HPCRUN_MEM_PER_NODE_MB` x the node count, as N^2 doubles: 157056 on
      a CPU node's 230 GiB. NB 192 (`HPL_NB`), P x Q as square as the rank
      count divides, P <= Q (8 x 16), row-major. `HPL_N` overrides N.
      Each run takes about 13 minutes.
    - **The sweep** (`derecho-hpl`, jobs 8521745-50, 1 node, 128 ranks x 1
      core; 18 runs, all PASSED, every placement ok), median of 3:

      | image | TFLOP/s | HPL time | spread |
      |---|---|---|---|
      | gcc14 + openmpi | **3.433** | 752 s | 0.6% |
      | oneapi + openmpi | 3.428 | 753 s | 0.5% |
      | nvhpc + openmpi | 3.425 | 754 s | 0.2% |
      | oneapi + mpich | 3.366 | 767 s | 0.5% |
      | nvhpc + mpich | 3.302 | 782 s | 1.0% |
      | gcc14 + mpich | 3.292 | 785 s | 1.0% |

      - **The MPI decides, not the compiler.** The three Open MPI images
        are within 0.3% of each other and 2-4% ahead of the MPICH ones
        (Cray MPICH through the ABI shim). Within an MPI the compilers
        differ by 2% at most: DGEMM is OpenBLAS's, the same in every image.
      - 68% of the node's 5.02 TFLOP/s FP64 peak at the 2.45 GHz base clock
        (128 cores x 16 flops a cycle with AVX2 FMA).
    - **Against the A100 node** (`nvhpl`, one node, the same N-from-memory
      rule): 63.4 TFLOP/s with mpich, 64.6 with Open MPI and NVSHMEM, so
      one A100 node does HPL 18.5-18.8 times as fast as one CPU node.
      Results in `/glade/derecho/scratch/kedziora/hpc-dev-app-runners-results/2026-12-hpl/`,
      and on the `hpl` sheet of `2026-12-nvhpl/nvhpl-across-nodes.xlsx`.
    - **Tuning (2026-12-14).** Published runs reach 3.9-4.25 TFLOP/s on a
      node of two 64-core Milan-X 7773X, with ranks x threads on a threaded
      BLAS. Stockholm's README: 4.246 at N 351680 (about 1 TB of matrix), NB
      224, 4 x 8 ranks x 4 threads. HPC Systems' report (netlib HPL 2.3, AOCC,
      AOCL 4.0, Open MPI): 3.92 at N 140000, rising to 4.14 at 220000. Two
      things were tried, each against the 3.433 above.
      - **NB and N** (`hpl-sweep`, jobs 8524110-15, gcc14 + Open MPI, 128 x 1;
        18 runs, all PASSED), median of 3, TFLOP/s:

        | NB | N from 0.8 of memory | from 0.9 |
        |---|---|---|
        | 192 | 3.421 | 3.413 |
        | 224 | 3.429 | **3.462** |
        | 232 | 3.444 | 3.452 |

        At most 1%. NB and N are not the gap.
      - **An OpenMP OpenBLAS built with each image's own compiler.** The
        base's OpenBLAS is single-threaded and built with the system gcc
        (the factory's choice: a serial library has no runtime to clash).
        A threaded one built the same way would put gcc's OpenMP runtime
        into icx and nvc apps beside their own, and a pthreads one would
        ignore `OMP_PROC_BIND` and start threads inside an app's parallel
        regions. So `apps/hpl/build.sh` builds OpenBLAS 0.3.30 again with
        `USE_OPENMP=1`, with the image's compiler, as `libopenblas_omp`,
        and links `xhpl-omp` to it; `HPL_BLAS=omp` runs it (a `launch`
        hook; `prepare` declines the cell where the image has none).
        - **Every compiler builds it**, gcc, icx (with
          `-fp-model=precise`) and nvc, the base's flags otherwise
          (`DYNAMIC_ARCH`, `TARGET=GENERIC`, BLAS and CBLAS), in about
          3 minutes on 40 cores. Each library needs only its own
          compiler's runtime: `libgomp`, `libiomp5`, `libnvomp`.
        - In the gcc14 image the loader finds the system's `libgomp`
          (`/usr/lib64`), not gcc 14's; one runtime either way, but an
          rpath would make it the compiler's own.
        - `hpl-ompblas`, jobs 8524878-89, the Open MPI images, NB 192, N from
          0.8 of memory; 24 runs, all PASSED, every placement ok. Median of
          2, TFLOP/s:

          | compiler | 128 x 1 | 32 x 4 | 16 x 8 | 8 x 16 | serial `xhpl`, 128 x 1 | best against serial |
          |---|---|---|---|---|---|---|
          | gcc14 | 3.431 | **3.530** | 3.421 | 3.408 | 3.433 | +2.8% |
          | oneapi | 3.422 | 3.456 | 3.378 | 3.354 | 3.428 | +0.8% |
          | nvhpc | 3.429 | 3.497 | 3.404 | 3.330 | 3.425 | +2.1% |

        - **32 x 4 is best, by 1-3%**, for every compiler. At 128 x 1 the
          threaded library costs nothing (within 0.1% of serial). Wider ranks
          lose again, with more spread (up to 4%): netlib HPL's panel
          factorization is one thread a rank, and it is on the critical path.
        - **So the gap to 3.9-4.25 is mostly not the BLAS's threading.**
          Part of it is N: a CPU node's 230 GiB holds N 157000, while
          Stockholm's 4.25 used N 351680, and HPC Systems' rate rose 6% from
          N 140000 to 220000. At a like N (their 3.92 at 140000), the gap is
          about 11%. Their 7773X has a lower base clock (2.2 GHz against 2.45)
          but 3x the L3, and they ran AOCL's BLIS, not OpenBLAS. HPC Systems
          ran netlib HPL 2.3 too, so the BLAS and the cache were the likely
          remainder; BLIS was tried next, and is not it (below).
        - **For the factory:** building a threaded OpenBLAS with each image's
          compiler is feasible, and the design this prototype argues for; for
          HPL alone it is worth 1-3%. It belongs in the factory if an OpenMP
          app that calls BLAS needs it, not for HPL.
      - **AMD's BLIS** (AOCL-BLAS 6.0.0, the latest, 2026-11-11), the BLAS of
        the published Zen runs. `build.sh` builds it (`amdzen`: kernels for
        every Zen, picked from CPUID at load; OpenMP; CBLAS) and links
        `xhpl-blis`; `HPL_BLAS=blis` runs it.
        - BLIS's configure knows gcc and icx (as clang) but not nvc, so the
          nvhpc images build it with the system gcc 14. Its libgomp is then
          loaded beside the libnvomp that nvc links into every program. As
          first built, libnvomp came first and answered BLIS's calls
          (`LD_DEBUG=bindings`), but libgomp still started up, and that broke
          the nvhpc runs (below); `xhpl-blis` now links libgomp first.
        - Builds in about 45 s; it picks its `zen3` kernels on Milan
          (`BLIS_ARCH_DEBUG=1`).
        - `hpl-blis`, jobs 8529452-64, the same cells as `hpl-ompblas`. Median
          of 2, TFLOP/s, all PASSED:

          | compiler | 128 x 1 | 32 x 4 | 16 x 8 | 8 x 16 |
          |---|---|---|---|---|
          | gcc14 | 2.449 | 2.964 | 3.390 | 3.370 |
          | oneapi | 2.442 | 2.944 | 3.375 | **3.475** |
          | nvhpc, as first linked | 2.455 | 1.10 (1 run) | killed | killed |
          | nvhpc, fixed (2026-12-16) | 2.444 | 3.017 | 3.445 | 3.279 |

          The fixed nvhpc row is `derecho-hpl-blas` (jobs 8564739-42, one
          node a placement), after the link fix below; in the same jobs
          nvhpc's OpenMP OpenBLAS gave 3.41, **3.49**, 3.45 and 3.33, and
          every run PASSED.

        - **BLIS is no faster, with any of the three compilers.** nvhpc's
          best, 3.445 (16 x 8), is below its OpenMP OpenBLAS at 32 x 4 (3.49).
          Its best overall, 3.475 (oneapi, 8 x 16), is level
          with the serial OpenBLAS (3.43) and below OpenBLAS with OpenMP at
          32 x 4 (3.53).
        - **Its shape is the reverse of OpenBLAS's.** One rank a core loses
          29% (2.45), and it does best with 8 or 16 threads a rank, the one
          rank per L3 or per NUMA domain AMD's guides recommend for BLIS.
          On one core alone the two libraries are level (49 GFLOP/s each,
          N 8000, one rank, on a login node), so the loss at 128 x 1 is in
          128 copies side by side, presumably in the shared L3. Not measured.
        - **The nvhpc row is a link error, not a measurement.** 32 x 4's first
          run took 2373 s against 800-1100; its second, and the first runs of
          16 x 8 and 8 x 16, did not finish within the 1-hour walltime. The
          cause (job 8548850, 2026-12-15, 16 x 8 at N 60000): libgomp, loaded
          for BLIS, starts up and pins the main thread to its first core; the
          worker threads, started through libnvomp, inherit that one core, so
          a rank's threads shared one core, under Open MPI's binding and under
          PALS's `--cpu-bind depth -d 8` alike. With libgomp preloaded the same
          binary gave 3.01 TFLOP/s, level with gcc14's BLIS (3.00) and nvhpc's
          OpenMP OpenBLAS (3.00). Fixed 2026-12-16: `build.sh` links gcc's
          libgomp ahead of libnvomp (`-Wl,--no-as-needed`), so one runtime
          starts and places the threads; a DGEMM on 8 cores in the nvhpc image
          went from 28.6 GFLOP/s, all threads on one CPU, to 398. nvc's
          `-nomp` is no fix: BLIS then runs one thread. Rerun on the rebuilt
          image (table above), nvhpc's BLIS is level with gcc14's and
          oneapi's, within 2%, a run taking 750-1060 s.
        - **So the remaining gap is not the BLAS either**, at least not
          OpenBLAS against BLIS on these nodes. What is left is N, which the
          node's memory bounds, and the 7773X's cache and clock, neither of
          which a container changes.
      - Results in `.../2026-12-hpl/` (`hpl-sweep`, `hpl-ompblas`, `hpl-blis`),
        and on the `hpl tuning (CPU node)` sheet of
        `2026-12-nvhpl/nvhpl-across-nodes.xlsx`.

### Step 5 -- builds and acceptance

The site installs the NVIDIA archives first (D8). Then
`gh workflow run app-image-builder-ghcr.yaml -f cluster=derecho -f apps=stream,hpl,nvstream,nvhpl`,
then `make derecho-stream derecho-hpl derecho-nvstream derecho-nvhpl`, then:
- `derecho` (OSU, device buffers) on `a100`, the six `-cuda` base images;
- `derecho-stream` and `derecho-hpl` on `cpu`;
- `derecho-nvstream` and `derecho-nvhpl` on `a100`;
- `hpcrun/collect` over the results, where Triad GB/s and HPL GFLOP/s of the
  two node types sit in one table.

The node count can stay at one throughout: the question is whether the path
works and what one node gives, not scaling.

**Done, 2026-12-17.** All 25 jobs exited 0 with placement `ok`, and every app
that judges its own result passed. On one node an A100 node is about 19 times
a CPU node at HPL and 16 times at STREAM.

- **Builds.** App workflow run 50148476415 (from `main`) built the `stream`,
  `hpl` and `nvstream`/`nvhpl` images, apart from seven whose bases have no
  26.10 tag. The workflow's default `image_version` is 26.10, but the factory
  publishes aocc and gcc16 only at 26.12 and the `-cuda` bases only at 26.11.
  - Those seven were rebuilt at their bases' own versions: runs 50155706616
    and 50155727155.
  - The two aocc `stream` images then failed in CI with SIGILL, on an Intel
    runner. aocc's `-fnt-store=aggressive` streams scalar stores with
    `movntsd`, which is SSE4a, an AMD-only extension; the binaries are right
    for Derecho.
  - `arch_check` now treats SSE4a as it treats AVX-512: on a host without it,
    the smoke test skips the run with a warning naming what was lacking.
    After that, run 50162297586 built both images.
  - `make derecho-stream derecho-hpl derecho-nvstream derecho-nvhpl` built
    the 19 `.sif` files. The two base `-cuda` images OSU uses were current
    (same digest as 2026-11-02).
- **The experiments.**
  - `derecho-osu-gpu`: the plan's `derecho` on `a100`, the two nvhpc
    `-cuda` base images.
  - `derecho-stream` and `derecho-hpl` on `cpu`.
  - `derecho-nvstream` and `derecho-nvhpl` on `a100`. `derecho-nvhpl` was
    submitted from a copy with only its one-node placement, since across
    nodes NCCL still falls back to TCP (section 6).
  - Jobs 8575644-70.

| (median of 3) | CPU node, 2 x EPYC 7763 | A100 node, 4 x A100 | A100 / CPU |
|---|---|---|---|
| HPL | 3.31-3.44 TFLOP/s (netlib, OpenBLAS, 128 x 1) | 63.3-65.2 TFLOP/s (HPL-NVIDIA) | ~19 |
| STREAM Triad | 344 GB/s (oneapi tuned or aocc, 64 threads) | 5.53 TB/s (NVIDIA STREAM) | ~16 |

- **CPU HPL.** 3.42-3.44 TFLOP/s on Open MPI and 3.31-3.34 on MPICH, for
  every compiler, as on 2026-12-14. Threaded BLAS gives 3.53 (`xhpl-omp`,
  32 x 4, #17). The node's DGEMM ceiling is 3.9 (section 7).
- **A100 HPL.** 65.2 TFLOP/s on Open MPI and 63.3-63.6 on MPICH. The `nccl`
  and `mpibcast` broadcasts are within 0.5% on one node.
- **CPU STREAM falls in three groups**, as in the 2026-12-10 sweep:
  - oneapi's tuned kernels and aocc, both kernels: 326 GB/s on all 128 cores
    and 344 on 64 threads (`half`);
  - gcc14, gcc16, nvhpc, and oneapi's standard kernels: 234 and 243.
  - The aocc MPICH image ran here for the first time, since CI had skipped
    it, and matches aocc on Open MPI.
- **OSU between two A100s of one node** (8 B / 4 MiB):

  | | MPICH | Open MPI |
  |---|---|---|
  | host-buffer latency | 0.49 / 137 us | 2.53 / 735 us |
  | device-buffer latency | 15.8 / 55.3 us | 14.9 / 57.7 us |
  | device-buffer bandwidth, 4 MiB | 88.0 GB/s | 83.9 GB/s |

  - Cray MPICH repeats step 0 (0.47 and 15.9 us) and the 88 GB/s since
    XPMEM single copy (step 3).
  - The host Open MPI from ncarenv/25.10 takes five times as long as MPICH
    with host buffers, at 8 B and at 4 MiB. With device buffers the two
    are close. 25.10's Open MPI is known to be untuned; 26.10's is better.
- ~~**OSU's extract records only the largest message size, always as
  `latency_us`**, including bandwidth runs (4 MiB in MB/s). The table above is
  read from each run's `app.out`. OSU's contract is the factory's, so the fix
  belongs there; `hpcrun/tests/fixtures/app.d/osu/` then needs copying again.~~
  Fixed 2026-12-18; see below.

Results in `hpc-dev-app-runners-results/2026-12-step5/`.

**OSU on the 26.12 bases, 2026-12-18.** The rows now record what OSU
measures, and the figures are as above.
- **The fix.** OSU's `extract` names each figure for its column in OSU's
  table header:
  - `latency_us`;
  - `bandwidth_mbps`;
  - `messages_per_s` (`osu_mbw_mr`).

  Each is given at the largest size (`msg_bytes`) and, with `_small`, at the
  smallest (`small_msg_bytes`). It also reads the `# OSU MPI-CUDA ...` title
  that device buffers give, which the old pattern missed.
  - It is the factory's: NCAR/hpc-dev-container-factory#14, with a
    `check_base_contract.sh --published` check of a bandwidth table.
  - The runner's fixture was copied in #22.
- **Before any image had it** (jobs 8586791-92), it ran through
  `HPCRUN_APP_DIR` in the 26.11 `leap-nvhpc-mpich-cuda.sif`. The rows
  recorded `bandwidth_mbps` 88018 and no `latency_us`, with
  `app_dir_override: true`.
- **The factory's 26.12 release**, same day, rebuilt every leap base from
  `main`: the six CPU and six `-cuda` images, aocc and gcc16. Factory runs
  50365339512 and 50365344735 built the cluster sets; 50365349580, 50365354715
  and 50365359932 built aocc and gcc16 by dial-an-image. The new check passed
  in all 15. #23 makes 26.12 the app workflow's default `image_version`.
- **`derecho-osu-gpu` on the rebuilt `-cuda` `.sif` files** (jobs
  8587514-19, develop queue, 1 node, 3 repeats, all exit 0 and placement `ok`;
  `app_dir_override: false`). Medians of 3, 8 B / 4 MiB:

  | | MPICH | Open MPI |
  |---|---|---|
  | host-buffer latency | 0.51 / 136.6 us | 2.62 / 746.9 us |
  | device-buffer latency | 15.87 / 55.5 us | 15.06 / 57.9 us |
  | device-buffer bandwidth, 4 MiB | 88,045 MB/s | 84,055 MB/s |

  - Within 2% of the step-5 table above at 4 MiB, and within 0.16 us at
    8 B. The new bases moved nothing measurable.
  - `collect --best` now ranks `bandwidth_mbps` higher-first, and the 8 B
    figures come from the rows (`latency_us_small`), not from `app.out`.

Results in `hpc-dev-app-runners-results/2026-12-osu-extract/`
(`derecho-osu-gpu-extract`, the override run; `derecho-osu-gpu`).

**Every Derecho app image on the 26.12 bases, 2026-12-18.** The step-5 set
and the earlier apps, rebuilt and run once each at smoke scale.
- **The images.** App workflow run 50387340363, from `main` with
  `-f cluster=derecho`, built all 37 of `apps/matrix.py derecho`. That is
  six each of blas, heffte, hpcg and hpl, nine of stream (aocc and gcc16
  included), and two each of nvstream and nvhpl. Every image is pinned to its
  base's digest (#21).
- **The `.sif` files.** `make derecho` rebuilds only the nine base `.sif`
  files; the app files need `make derecho-<app>` for each app. All 37 app
  files were rebuilt, and each one's `hpcdev.base.name` label names a 26.12
  base.
- **The smoke runs** (jobs 8589105-43, develop queue, 1 node, 1 repeat,
  `scale: smoke`). One job per image, since `per_job` cannot hold `images`.
  All 37 exited 0, `valid`, placement `ok`, `app_dir_override: false`, and
  every row's `image.base` is a 26.12 tag.

  | App | Images | Smoke-scale figure |
  |---|---|---|
  | blas | 6 | DGEMM 2123-2277 GFLOP/s a node |
  | heffte | 6 | 8.5-19.3 GFLOP/s, max error at most 1e-15 |
  | hpcg | 6 | 50.9-52.0 GFLOP/s |
  | hpl | 6 | 167-397 GFLOP/s, N=3840, residual 3.09e-3 in all six |
  | stream | 9 | Triad 758-863 GB/s; aocc 302 and 326 |
  | nvstream | 2 | Triad 5485 and 5471 GB/s, all four GPUs reporting |
  | nvhpl | 2 | 6656 (MPICH) and 9359 (Open MPI) GFLOP/s, N=20480 |

  - These check that each image builds, launches and reports its figures.
    The runs last under a second, so the gaps between MPIs in hpl, heffte
    and nvhpl are not measurements.
  - Smoke STREAM's 30.5 MiB arrays fit in L3, so most compilers report
    cache bandwidth. aocc's 302-326 GB/s matches its node-scale figure with
    7.6 GiB arrays, which fits its non-temporal stores
    (`-fnt-store=aggressive`) writing past the cache at any size.
  - Each Open MPI job takes about 3 s longer end to end than its MPICH twin,
    in every app: start-up, not app time.

Results in `hpc-dev-app-runners-results/2026-12-apps-26.12/smoke-<app>/`.

## 5. HPL and STREAM on the GPUs: NVIDIA's HPC-Benchmarks archives

*Revised 2026-10-30.* The first draft had no good GPU HPL. NVIDIA publishes
the binaries of its NGC `hpc-benchmarks` container as plain archives as well,
one per MPI family:

```
https://developer.download.nvidia.com/compute/nvidia-hpc-benchmarks/redist/nvidia_hpc_benchmarks_mpich/linux-x86_64/nvidia_hpc_benchmarks_mpich-linux-x86_64-26.02.04-archive.tar.xz
https://developer.download.nvidia.com/compute/nvidia-hpc-benchmarks/redist/nvidia_hpc_benchmarks_openmpi/linux-x86_64/nvidia_hpc_benchmarks_openmpi-linux-x86_64-26.02.04-archive.tar.xz
```

Both are unpacked in `/glade/derecho/scratch/kedziora/NvidiaBench/`, about
370 MB each. Inspected 2026-10-30.

- **Contents.** Each archive has a `cuda12/` and a `cuda13/` tree, each with:
  - HPL-NVIDIA (`xhpl`, netlib HPL 2.1 underneath, with `sample-dat/` inputs and
    `TUNING`);
  - HPL-MxP;
  - HPCG;
  - NVIDIA-STREAM (`stream_test` and `stream_test_fp32`);
  - NCCL, NVSHMEM and OpenMP microbenchmarks;
  - `lib/` with NCCL 2.29.2, NVSHMEM 3.5.19 and OpenMP runtimes.
- **The mpich archive is built for an HPE Cray system.** Its
  `hpc-benchmarks-gpu-env.sh` selects NVSHMEM over libfabric's `cxi`
  provider, which is Slingshot. `xhpl` links `libmpi.so.12`, which Cray
  MPICH's ABI shim provides.
- **It resolves in the factory's image.** In `leap-gcc14-mpich-cuda-26.08` with
  hpcrun's mpich launch (`gcc/14.3.0` loaded), `ldd` resolves every library of
  `xhpl`:
  - `libcuda` and `libnvidia-ml` from `/host_lib64`;
  - `libcublas.so.12` and `libcublasLt.so.12` from the image's CUDA 12.9;
  - `libmpi.so.12` from `ofi/gnu/12.3/lib-abi-mpich`;
  - `libnccl` and `libnvshmem_host` from the archive's `lib/`.

  `stream_test` needs only `libcudart`, `libcurand` and `libnvidia-ml`. Not
  yet run on a GPU node.
- **The license, the same in both archives, decides how they are used.** It
  grants use "only for your internal use", and its §2.2 forbids distributing
  "any portion of the Software" except to the licensee's own employees and
  contractors on its network (§3). Hence D8: the site installs the archive,
  and no image or repository carries it.
- **Its "Purpose" clause is a question for NCAR, not for this plan.** The
  grant is for use "in systems with NVIDIA GPUs and NVIDIA CPUs". Derecho's A100
  nodes have AMD CPUs. Whether that clause reaches them should be settled
  before results are published.

What the archives do not change:
- **HPL on the CPU nodes stays netlib HPL.** The x86_64 archives carry no CPU
  HPL; NVIDIA's CPU builds are for Grace.
- NVBLAS-offloaded netlib HPL, the first draft's first option, is no longer
  needed.

The same mechanism brings **NVIDIA's HPCG** to the A100 nodes, for comparison
with the CPU `hpcg` app that Derecho already runs, and **HPL-MxP**. Each is
one more contract-only app, with no runner change. They are follow-ons, not
part of this phase's acceptance.

## 6. Risks and open questions

- ~~**GPU-node geometry.**~~ Measured in step 0: NPS4, block SMT, and the GPUs'
  NUMA domains in reverse of PCI order.
- ~~**Intra-node device-to-device latency**~~ (16 us, step 0). It was
  `MPICH_SMP_SINGLE_COPY_MODE=NONE`, which turns off GPU IPC: with XPMEM, 88
  GB/s between two A100s (step 3, "Single copy"). The 16 us at 8 bytes stands.
  It is below the GPU IPC threshold.
- **Across nodes** only `nvhpl` has run (2026-12-11, step 4). Step 5 stayed
  on one node; a two-node OSU run, as the earlier work did, is still to do.
- **HPL-NVIDIA across nodes needs NCCL to reach Slingshot.**
  - Within a node, NCCL uses NVLink.
  - Across nodes, it needs a libfabric network plugin, aws-ofi-nccl. None of
    these has one:
    - the archive;
    - Derecho's 25.10 module tree (`module spider nccl` and `aws-ofi-nccl` find
      nothing);
    - `nvhpc/26.1`, whose plugins are InfiniBand ones (D9).
  - Without it NCCL falls back to TCP sockets: on four nodes, 20.5 TFLOP/s
    against 63.4 on one (measured 2026-12-11, step 4's `nvhpl` entry). Host
    MPI for the broadcast (`HPL_P2P_AS_BCAST=3`) doesn't help. Until then a
    multi-node `nvhpl` cell stays on one node.
  - The fix is a site build of aws-ofi-nccl against Derecho's libfabric, as a
    module or in a Spack downstream. It is declared as one more
    `host_software` entry and found through `NCCL_NET_PLUGIN`.
    - The 26.10 test stack has one, `aws-ofi-nccl/1.19.0`: with it four
      nodes give 61.0 TFLOP/s. Declare it from the test stack now
      (2026-12-21), and switch to production `ncarenv/26.10` when it is out,
      with `NCCL_NET=Libfabric` and `NCCL_NET_GDR_LEVEL=PHB`, and for the
      openmpi image the lnx settings (the `openmpi` module's
      `FI_PROVIDER` hides `cxi` from the plugin).
- ~~**Six copies of a contract-only image.**~~ Settled by D9: the GPU node type
  builds nvhpc images only, two per app.
- **The nvhpc pin moves the CPU nodes too** (D9). `nvhpc/26.1` instead of the
  default 25.9 changes the host Open MPI build and the Cray MPICH flavour
  that every nvhpc cell on Derecho loads.
- ~~**Runner disk for nvhpc with CUDA.**~~ It fit, in step 1's CI.
- **Image size.** The gcc14 CUDA `.sif` is 2.9 GB, against a CPU image's; that
  is fine on GLADE, but six of them per app set add up.
- **oneAPI with CUDA.** nvcc uses the system gcc as its host compiler. It built
  in August; whether a mixed icx/nvcc app links is found out in step 4.
- **FastEddy** (`build_fasteddy.sh` in the factory's `scripts/`) was the earlier
  work's real GPU app, and it uses GPU-aware MPI. It is the natural third GPU
  app, after STREAM and HPL, once D7 is shown to work.
- **CUDA 13.** Upstream's `cuda13` branch would put a 13.2 runtime on a 13.0
  driver. Revisit when Derecho's driver moves.
- **Casper's GPUs** (A100 and H100 `nvgpu` nodes) are the next node types this
  fits. The H100 is sm_90, a second GPU target, and so a test of D3's naming.
- `BenchmarkRunnerPlan.md` §11 item 3 (GPU placement) is answered by D5, step
  1.4 and the `gpu_far` rule, if they are accepted.

## 7. The DGEMM ceiling of a CPU node (2026-12-16, remeasured 2026-12-17)

**The question.** The TOP500 entry for Derecho's CPU partition is 10.32
PFLOP/s on 316,416 cores: 2,472 nodes of 128 cores, 4.18 TFLOP/s a node, 83%
of a node's 5.02 TFLOP/s peak at the 2.45 GHz base clock (128 cores x 16
flops a cycle). Netlib HPL here gives 3.43-3.53 (step 4's `hpl`). Is the gap
in HPL, in the BLAS, or in the node?

**The probe.** `apps/blas` measures the arithmetic alone: one single-threaded
DGEMM a rank on its own matrices, every core busy, no communication.
`blas_probe` now also reports the node's sustained rate: every rank's work
over the time its timed calls took, each call as long as its slowest rank,
since the rest wait at the next barrier. It also reports each rank's clock,
from its own cycle counter (`perf_event_open`, user mode), counted inside
the DGEMM calls only. Four libraries, as variants
on one node:
- the image's OpenBLAS (DYNAMIC_ARCH);
- AMD's BLIS (AOCL-BLAS 6.0.0, `amdzen`, single-threaded), built in the image
  beside it as `blas_probe-blis`;
- HPE Cray LibSci 25.03.0 and oneMKL 2025.2 from the host, preloaded through
  `host_libraries:` (sites/ncar/derecho.yaml).

**One core** (a login node, inside the gcc14 image): all four near peak.

| library | GFLOP/s | clock | flops a cycle (of 16) |
|---|---|---|---|
| LibSci | 53.7 | 3.54 GHz | 15.2 |
| BLIS | 53.1 | 3.54 GHz | 15.0 |
| OpenBLAS | 51.9 | 3.54 GHz | 14.7 |
| MKL (its generic `def` kernels) | 49.8 | 3.55 GHz | 14.0 |

So the BLIS built here is not a poor build: a core does 94% of what it can.

**A whole node** (`derecho-dgemm`, job 8572655, `dec0569`; N 6000, 20 calls,
about 5 minutes of every core busy; mean of two runs). Flops a cycle are a
busy core's, its median rate over its clock:

| library | TFLOP/s a node | clock under load | flops a cycle |
|---|---|---|---|
| LibSci | **3.875** | 2.25 GHz | 13.9 |
| OpenBLAS | 3.777 | 2.10 GHz | 14.2 |
| BLIS | 3.754 | 2.28 GHz | 13.0 |
| MKL | 3.172 | 1.86 GHz | 13.6 |

**The first runs summed the ranks' rates** (job 8561790, `dec0373`,
2026-12-16). That gave LibSci 4.008, OpenBLAS 3.841, BLIS 3.809 and MKL 3.251,
and each clock also counted the cycles a rank spun in `MPI_Barrier`. Copilot's
review of #18 pointed out that both lean high. The probe now keeps the old sum
as `dgemm_sustained_gflops_ranksum`, and on the new node it repeats: LibSci
4.005. The node's own rate is 1.3-3.2% below the sum: least for BLIS and
OpenBLAS, most for LibSci, whose ranks are the least even (2.20-2.27 GHz).
Being uneven also makes it vary more from run to run: two LibSci runs on one
node gave 3.861 and 3.917, where their sums agreed within 0.1%.

**Busy cores** (`derecho-dgemm-cores`, job 8572656, `dec0533`;
`derecho-dgemm-idle`, job 8572657, `dec0523`, with its own 128-core control;
both 128-core controls gave 3.889).
112 and 96 ranks leave 16 and 32 cores idle, spread one and two a CCD by
`idle_cores_per_node` (BenchmarkRunnerPlan.md, "Idle cores per node"); 64
and 32 by `cores_per_rank`. LibSci:

| busy cores | TFLOP/s a node | clock | GFLOP/s a busy core | against 128 |
|---|---|---|---|---|
| 128 | 3.889 | 2.25 GHz | 30.4 | |
| 112 | 3.636 | 2.38 GHz | 32.5 | -6.5% |
| 96 | 3.387 | 2.53 GHz | 35.3 | -12.9% |
| 64 | 2.676 | 2.91 GHz | 41.8 | -31% |
| 32 | 1.493 | 3.14 GHz | 46.7 | -62% |

OpenBLAS: 3.796, 2.567 and 1.450 at 128, 64 and 32. The first runs (jobs
8563049 and 8563500) lost about as much a step: -6%, -13%, -31%, -62%.

**What it says.**
- **The ceiling is the node's, not HPL's.** With every core busy the cores
  hold 2.1-2.3 GHz, below the base clock, and no library gets past 3.92
  TFLOP/s of DGEMM. Three nodes agree: 3.875, 3.889 and 3.889 on LibSci.
  HPL cannot beat its own DGEMM, so 4.18 a node, 8% above that, is out of
  reach of these nodes as they run today, whatever the image holds.
- **The node is limited by power.** Each library runs at its own clock
  (OpenBLAS 2.10, BLIS 2.28, MKL 1.86 GHz), as code that draws more power a
  cycle is given fewer cycles. One core alone runs at 3.54.
- **Netlib HPL is already close.** 3.53 TFLOP/s (`xhpl-omp`, 32 x 4) is 93%
  of the node's OpenBLAS DGEMM and 91% of LibSci's, a usual ratio. LibSci's
  DGEMM is 2.6% above OpenBLAS's; an `xhpl` on LibSci might reach 3.6.
- **Fewer busy cores never pay.** The clock rises, and so does a core's work
  per cycle (13.9 to 14.7 flops a cycle at 64 cores), but never enough: every
  core taken away loses more than the rest gain. The TOP500 run did not get
  its 4.18 by leaving cores idle.
- **BLIS is not faster than OpenBLAS here**, on one core or on all of them.

**The nvhpc BLIS runs of `hpl-blis` were a setup error** (job 8548850,
2026-12-15, 16 x 8, N 60000). In the nvhpc images `xhpl-blis` loads two
OpenMP runtimes: libgomp, for the gcc-built BLIS, and libnvomp, which nvc
links into every program. libgomp starts first and pins the main thread to
its first core; the worker threads, started through libnvomp, inherit that
one core, so a rank's eight threads shared one core, under PALS's
`--cpu-bind depth -d 8` as under Open MPI's binding. With libgomp preloaded
the same binary gives 3.01 TFLOP/s at that N, level with gcc14's BLIS (3.00)
and nvhpc's OpenMP OpenBLAS (3.00). The fix, in `apps/hpl/build.sh`
(#17), links libgomp ahead of libnvomp. nvc's `-nomp` is no fix: BLIS then
runs only one thread.

**AMD's own builds, bare metal** (2026-12-17). AMD publishes prebuilt Zen
benchmarks: AMD Zen HPL 2026_10_30 (HPL 2.3 with AMD's changes, AOCL-BLAS
6.0.0 linked in), AMD Zen HPCG 2026_10_15 and 2024_10_07, and AMD Zen STREAM
2026_10_16. They ran on one CPU node each, outside any container, under the
site's `openmpi/5.0.9` (gcc 14.3); single node, so shared memory only.
- **Which of them run on Milan.** A probe (job 8577094, `dec1366`) and the
  login node's Zen 3 agree:
  - HPL runs. AOCL picks its kernels from CPUID at load
    (`AOCL_ENABLE_INSTRUCTIONS`, `BLIS_ARCH_TYPE`), and that dispatch is
    compiled into the binary; Derecho has no AOCL or AOCC module, and needs
    none.
  - HPCG 2026_10_15 and STREAM 2026_10_16 die with SIGILL. HPCG faults on
    a masked AVX-512 load (`kmovd`, `vmovdqu32 ...{%k1}{z}`) on the path
    from `main`, in its own code; its AOCL-Sparse dispatches, but that
    cannot save code outside the library. STREAM (AOCC, built for Venice)
    has no AOCL at all and uses `zmm` non-temporal stores.
  - HPCG 2024_10_07 (AOCL-Sparse 5.0) has no AVX-512 in it and runs.
- **The node as it runs them.** THP `always` (defrag `madvise`). The
  node's `AnonHugePages` counts every anonymous huge page on the node, the
  matrix and every rank's buffers alike, so it bounds the matrix's share
  rather than measuring it. From about 9 GiB at job start it rose by
  193-203 GiB in the full-size HPL runs, whose matrices are 200 GiB
  (N 163840) and 205 GiB (N 165888), and by 160 GiB in the N 159744 run
  (190 GiB): most of each matrix was in huge pages, but how much of the
  rise was buffers is not known. `craype-hugepages2M` does nothing
  for these binaries: it needs libhugetlbfs linked in at build time.
  `acpi-cpufreq`, governor `performance`, boost on, `bios_limit` 2450 MHz.
  turbostat and RAPL's `energy_uj` are root only, and AMD HPL's own
  effective-clock column needs `perf_event_paranoid` -1, so each core's
  clock was sampled every 5 s from `cpufreq/cpuinfo_avg_freq` (APERF/MPERF)
  instead.
- **HPL** (jobs 8577153, 8577154 and 8577169). N is about 82% of MemTotal,
  a multiple of NB x 16 so that it divides NB x P and NB x Q for every grid;
  PMAP 0, DEPTH 1, AMD's auto-selected values otherwise (BCAST 7, its
  hybrid shared-memory broadcast; SWAP 211; MXSWP 1); ranks bound one a
  core group within an L3 (`--map-by ppr:<8/NT>:l3cache:pe=<NT>`). One run
  a cell, all PASSED, TFLOP/s:

  | ranks x threads | P x Q | NB 384, N 165888 | NB 256, N 163840 |
  |---|---|---|---|
  | 128 x 1 | 8 x 16 | 2.962 (N 159744) | 3.101 |
  | 64 x 2 | 8 x 8 | 3.258 | 3.242 |
  | 32 x 4 | 4 x 8 | 3.184 | 3.240 |
  | 16 x 8 | 4 x 4 | **3.402** | 3.393 |

  At NB 384 the 128 x 1 run ran out of memory: a 205 GiB matrix plus 128
  ranks' buffers is more than the 227 GiB `MemAvailable` reported at job
  start. The next N down, 159744 (76% of MemTotal), fits.
- **Against netlib HPL in the images** (step 4's `hpl`, NB 192,
  N 157056):

  | ranks x threads | AMD Zen HPL | netlib + BLIS | netlib + OpenMP OpenBLAS |
  |---|---|---|---|
  | 128 x 1 | 2.96-3.10 | 2.44-2.45 | 3.42-3.43 |
  | 32 x 4 | 3.18-3.24 | 2.94-3.02 | **3.53** |
  | 16 x 8 | **3.40** | 3.38-3.45 | 3.38-3.42 |

  - **AMD's HPL is no faster.** Its best, 3.40, is 4% below `xhpl-omp` at
    32 x 4 and level with the serial OpenBLAS `xhpl` (3.43), with a larger
    N, which alone is worth about 1%.
  - **On BLIS it fixes the many-small-ranks loss.** Against netlib HPL on
    the same BLIS it gains 21-27% at 128 x 1 and 8-10% at 32 x 4, and is
    level at 16 x 8, one rank an L3. It does not raise the best.
  - **NB hardly matters**: 384 and 256 are within 0.3% at 16 x 8, as NB 192
    to 232 were within 1% in `hpl-sweep`.
  - **It is at 91% of BLIS's DGEMM ceiling** (3.75, above), as `xhpl-omp`
    is at 93% of OpenBLAS's.
- **Clocks under HPL agree with the power limit above.** Over the middle 60%
  of each run the node's average clock had a median of 2.30-2.36 GHz, and
  70-78% of samples were below 2.45 GHz (16 x 8: median 2.35, p10 2.25,
  p90 2.59). That is BLIS's 2.28 GHz from the DGEMM probe, read a little
  higher because the samples include time outside DGEMM. The clamp holds
  under the performance governor with boost on, so no job setting removes it.
- **HPCG 2024_10_07** (job 8577338): 60 s checks gave 61.56 GFLOP/s at
  32 x 4 (AMD's layout for 3rd-generation EPYC) and 61.91 at 64 x 2; the
  1800 s run at 64 x 2, local 120^3, 82.5 GB, gave **61.86 GFLOP/s,
  VALID**, at a node average of 2.83 GHz. The images' reference HPCG 3.1
  gives 42.2-43.1 a node (128 x 1, 2 nodes, 60 s; `derecho-hpcg`), so
  AMD's is 44% faster. That gap is in the code (AMD's optimized kernels
  against the reference ones), not in the container: the six images agree
  within 2%. Unlike HPL, HPCG is limited by memory bandwidth, not by the
  arithmetic's power draw, so its clock stays near 2.8 GHz.

**Open.**
- Whether the CPU nodes' power settings (power-management mode, configured
  power limit, any node-level cap) changed after the TOP500 run, and which
  HPL build and `HPL.dat` it used: a question for CISL or HPE.
- An `xhpl` on LibSci, for the remaining 2-3%.
- `idle_cores_per_node` under Open MPI on a compute node; only the PALS path
  has run.

Results in `hpc-dev-app-runners-results/2026-12-dgemm/rerun-2026-12-17/`
(`derecho-dgemm`, `derecho-dgemm-cores`, `derecho-dgemm-idle`; the first runs
are beside it, in `2026-12-dgemm/`),
`2026-12-hpl/blis-nvhpc-diag/`, and, for AMD's builds,
`2026-12-amd/` (`probe`, `derecho-baremetal-amd-hpl`,
`derecho-baremetal-amd-hpcg`, `derecho-baremetal-amd-stream`; its README).
