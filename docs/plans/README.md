# Plans

The design record, kept beside the code it describes. Each plan dates its
decisions; where two disagree, the later date holds.

| Plan | What it covers | Status |
|---|---|---|
| [BenchmarkRunnerPlan.md](BenchmarkRunnerPlan.md) | The runner: the app contract, the site contract, placement checks, the experiment and results formats, and the phases that built them. §10 has the phases, §11 the open questions, §12 the decisions. | **Current.** Phase 5b (per-sub-cluster app targets) is done, 2026-10-29. Phase 4.6 (Slurm, for TACC) waits for an account. |
| [GpuNodesPlan.md](GpuNodesPlan.md) | Phase 5c: GPU node types, starting with Derecho's A100 nodes -- the factory's `-cuda` images, a sub-cluster with GPUs, and STREAM and HPL as the first apps, NVIDIA's binaries on the GPUs as site-installed host software. | **Current.** Steps 1 and 2 done; step 3 done except Derecho's `host_software:` entries, the NIC policy and the `nvhpc/26.1` pin, 2026-11-09. Step 4: `stream` on the CPU nodes done, 2026-12-08 -- tuned kernels by OpenMP's `nontemporal` clause, which only icx honours (`-qopenmp -qopt-dynamic-align`), at the intrinsics' 327 GB/s Triad; aocc (`-fnt-store=aggressive`) and gcc16 added from the factory, 2026-12-10, and 64 threads spread over the 128 cores give 344. `nvstream` done, 2026-12-10: NVIDIA-STREAM from the site's install, 5.53 TB/s Triad an A100 node. `nvhpl` done, 2026-12-10: HPL-NVIDIA from the same install, 63-65 TFLOP/s an A100 node. `hpl` next, then step 5. Proposed 2026-10-30. Step 0 ran the same day: the CUDA path works, each rank's GPU must be chosen by NUMA domain, and GPU-aware Cray MPICH works through the ABI shim, turned on per app because it slows host-buffer messages; NVIDIA's STREAM and HPL run from the site's install in the nvhpc CUDA image. |
| [BenchRunnerPlanAddendum.md](BenchRunnerPlanAddendum.md) | Phase 4.7: laying the repository out by concern, which gave `apps/`, `sif/`, `hpcrun/` and `sites/`. | Done. Its paths under `containers/` and `scripts/` describe the repository before the factory left. |
| [ImagePublishingPlan.md](ImagePublishingPlan.md) | Who builds the base images and where they are published: option D, the factory in `NCAR/hpc-dev-container-factory`, and the switch of this repository onto its images (§5). | Steps 3 and 4 of §5 done, 2026-10-29: Derecho and Casper run app images built here on the factory's base. The move to `NCAR/hpc-dev-app-runners` is left. |
| [SeparateConcerns.md](SeparateConcerns.md), [SeparationAnalysis.md](SeparationAnalysis.md) | The first arguments, August 2026, that the factory and the runner should be separate. | Superseded. The split they argued for has happened, but not in the shape they sketched: no submodule, no `run.sh` per app, and the deployment scripts went with the runner, not the factory. |

The factory's own record -- its `CLAUDE.md`, `CONTRACT.md` and history -- is in
[NCAR/hpc-dev-container-factory](https://github.com/NCAR/hpc-dev-container-factory).
