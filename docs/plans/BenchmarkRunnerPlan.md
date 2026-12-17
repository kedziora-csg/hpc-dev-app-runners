# Plan: An App Benchmark Runner With A Real App Contract

Status: **design accepted 2026-08-19; all four DECISIONs answered (see §12).
Phases 0–4 implemented (see §10) and **verified on both clusters**: Derecho, and
Casper as of 2026-09-03. Casper describes one node type, the EPYC 9554
high-throughput nodes, which is the type the scheduler gives when the request
names none.
**Phase 4.5 half built**: the site/cluster rename landed 2026-09-05 -- NCAR is
the site, Derecho and Casper are clusters of it -- and sub-clusters (node types)
are the remaining half. **Phase 4.6** follows: Slurm, for TACC, which is both a
second site and a second scheduler.
**Phase 4.7a built 2026-09-29** (the moves; 4.7b and 4.7c to follow), awaiting
its on-cluster checks. **Phase 4.7 proposed 2026-09-25**: lay the repository out by concern -- factory,
machine-targeted image builder, delivery to SIF, runner, machine descriptions --
before sub-clusters and TACC. Summary in §10; the evidence and the steps are
in `BenchRunnerPlanAddendum.md`, whose decisions 5-7 were answered 2026-09-29:
the runner's directory becomes `hpcrun/`.
**The factory leaves this repository** (decided 2026-09-29, option D of
`ImagePublishingPlan.md`): it becomes its own product in
`NCAR/hpc-dev-container-factory`, the fork stops tracking upstream, and this
repository keeps the image builder, delivery, runner and machine descriptions.
Its open questions are to be settled before phase 5.**

This document proposes the concrete interfaces that `SeparateConcerns.md` and
`SeparationAnalysis.md` gesture at but do not specify. Those two argued *that* the
container factory and the application runners should be separable. This one argues *how*
the runner side should be built: what an application must provide, what a cluster must
provide, what a result looks like, and what the file layout and rename path are.

Decisions are recorded inline where they apply and collected in §12.

---

## 1. The problem, restated

`Placement_derecho_opt.pbs` is no longer a placement script. It already does four
different jobs:

1. sweeps container images (via `submit_placement_matrix.sh`, one job per image),
2. sweeps rank/thread decompositions (`CONFIGS` array),
3. verifies the resulting placement, and
4. runs and times an application, extracting a figure of merit.

Only (3) is "placement". The name is the least of it — the real problem is that (4) is
hardcoded per application. There is a `*/xhpcg)` case that writes `hpcg.dat`, and a
`grep -hoE 'GFLOP/s rating of=[0-9.]+'` that knows HPCG's output format. Adding WRF, or
MPAS, or an OSU collective means editing the runner. That does not scale, and it is the
whole reason this needs a contract instead of another `case` arm.

The three things that must be decoupled:

```
  APP CONTRACT              RUNNER                  SITE CONTRACT
  what an app must          app-agnostic,           what a cluster must
  provide so the            site-agnostic           provide so the runner
  runner can drive it       sweep + measure         can launch on it
  ------------------        --------------          ------------------
  prepare / extract         placement probe         scheduler dialect
  metric declaration        wall-clock timing       module bootstrap
  validity self-report      provenance capture      container/host-MPI overlay
  requirements              results.jsonl           topology constants
                                                    bind list, queues
```

`report_placement` and the pathology rules sit *beside* the runner as an optional
instrument, not inside it. (Benchpark calls this a *modifier*; see §2.)

---

## 2. Prior art: what exists, and what to take from it

You asked whether anything out there already does this. Yes — four things do most of it,
and none of them do the one part that is actually hard here.

### Frameworks that do the sweep-and-tabulate job

| Tool | Origin | Config | What it gives you | Why it does not just drop in |
|---|---|---|---|---|
| [**Ramble**](https://github.com/GoogleCloudPlatform/ramble) | Google + LLNL | YAML workspace | `variables`, vectors/`zips`/`matrices` for sweeps, `figures_of_merit` extraction, `success_criteria`, `workspace analyze` → results JSON/CSV, upload/index/report | Package managers are Spack / EESSI / pip. **No container runner.** It assumes it builds or modules the software. |
| [**Benchpark**](https://github.com/LLNL/benchpark) | LLNL | YAML system + benchmark specs on Ramble | Cross-site reproducible specs; **modifiers**: `affinity=on`, `hwloc=on`, `caliper=<variant>` | Inherits Ramble's Spack assumption; adds a system-description model we would have to fit Derecho into. |
| [**JUBE**](https://github.com/FZJ-JSC/JUBE) | Jülich (JSC) | YAML or XML | Parameter combinatorics, script generation + submission (Slurm/PBS), `patternset` + analyser → result tables | Lightweight and the closest in spirit, but no container or host-MPI story at all; you would write the launcher yourself. |
| [**ReFrame**](https://github.com/reframe-hpc/reframe) | CSCS | Python classes | Parameterized tests, sanity + performance patterns, PBS/Slurm backends, and **first-class `container_platform` support (Apptainer/Singularity/Docker/Sarus/Shifter)** | Its container support runs a container; it does not inject the *host* MPI into one. Ramble's authors' critique also applies: ReFrame tests tend to bind tightly to one site's module names. |

**The part none of them do:** `make_apptainer_launcher.sh`. Displacing the container's
`libmpi.so.12` with Cray MPICH's `lib-abi-mpich` shim, getting `LD_LIBRARY_PATH` ordering
right, binding GPFS because NCAR's OpenMPI has a hard `NEEDED` on `libgpfs.so`, and
`OPAL_PREFIX` pinning — that is site × MPI-family surgery, it is the highest-value thing
in this repo, and every framework above would have us supply it as a custom launcher
anyway. So adopting one of them does not remove work; it relocates it and adds a
framework to learn.

### Tools that do the placement-reporting job

- [**xthi**](https://github.com/ARCHER2-HPC/xthi) (Cray/ARCHER2) — the canonical
  MPI+OpenMP affinity checker. Prints rank, thread, node, and pinned CPU, then a
  placement summary. Notably it distinguishes `sched_getcpu()` ("cpu", the `-g` flag)
  from the cpuset ("affinity") — **exactly the distinction `report_placement.cxx` makes,
  and the same reason** (`cpu` is a sample and varies run to run; the mask is stable).
- [**hello_jobstep**](https://github.com/PawseySC/hello_jobstep) (ORNL, via Pawsey) and
  LUMI's `hybrid_check` / `gpu_check` — same idea, plus GPU visibility per rank.
- [NERSC's affinity documentation](https://docs.nersc.gov/jobs/affinity/) is the best
  written explanation of the failure modes we are checking for.
- **Benchpark's `affinity` modifier** is the direct analog of what we have: `affinity=on`
  emits `affinity.mpi.out` with per-rank/per-thread core placement, and when Caliper is
  also on, folds that placement into the run's recorded metadata.

`report_placement` is a reimplementation of xthi with L3/NUMA/socket columns added. That
is fine and it is better instrumented than xthi for our purpose (chiplet straddling is
the Milan-specific thing we care about, and xthi does not report L3). Worth keeping.

### Recommendation

**Build the thin runner, but make its interface a deliberate subset of Ramble's
semantics**, so the exit ramp stays open:

- name the app-side hooks and fields after Ramble's (`figures_of_merit`,
  `success_criteria`, `variables`, `matrices`) — a later translation to a Ramble
  workspace then becomes mechanical rather than a redesign;
- treat placement reporting as a **modifier** (an on/off instrument), following Benchpark,
  rather than baking it into the run loop;
- follow JUBE's split of *measurement* from *judgment* (`patternset` extracts, `analyser`
  decides) — this is the same split §5 recommends for the pathology rules.

And set an explicit exit criterion so this is a decision later rather than drift:

> **Revisit adopting Ramble or ReFrame when we have ≥2 sites and ≥3 apps in the config.**
> Below that, our own runner is smaller than the framework. Above it, theirs is.

If we ever publish benchmark results as a deliverable, look at
[Caliper](https://github.com/LLNL/Caliper)/Adiak for the metadata format and
[Thicket](https://github.com/LLNL/thicket) for the analysis side, rather than growing our
own table tooling.

**DECISION 1 — answered: build thin, borrow vocabulary, revisit later.** Build on the
container infrastructure we already have; keep the exit criterion above as the trigger to
reconsider.

### The borrowed vocabulary, stated explicitly

Borrowing names only helps if the correspondence is written down, so here it is. Every
left-hand column is something this plan defines; the right-hand columns are what the same
idea is called in the framework we would migrate to.

| This plan | Ramble | ReFrame | Notes |
|---|---|---|---|
| `bench/experiments/*.yaml` | workspace `ramble.yaml` | test file + config | ours is flatter: no inheritance |
| `images` × `placements` × `omp_variants` | `variables` + `matrices` | `@parameter` decorators | our `sweep.matrix` is Ramble's `matrices`; `sweep.per_job` has no equivalent in either |
| `app.d/<app>/app.yaml` | application definition (`application.py`) | `RegressionTest` subclass | ours is declarative data, not code — deliberately, so an app author writes YAML + two scripts |
| `prepare` | `executables` / input generation | `@run_before('run')` | |
| `launch` | `executables` | `executable` + `executable_opts` | |
| `extract` → `key=value` | `figures_of_merit` (regex + units) | `@performance_function` | ours moves the regex into the image with the app version it was written for |
| `app.yaml: figures_of_merit` | `figures_of_merit` | `perf_variables` | same noun on purpose |
| `app.yaml: success_criteria` | `success_criteria` | `@sanity_function` | same noun on purpose |
| placement reporting as a toggle | Benchpark `modifier` (`affinity=on`) | no direct equivalent | Benchpark's `affinity.mpi.out` ≈ our `placement_<cell>.out` |
| `topology.json` | Benchpark system description | `system`/`partition` config | ours is probed per job, not declared |
| `sites/<site>.yaml` | Ramble/Benchpark system config | `systems:` in `settings.py` | |
| `results.jsonl` | `workspace analyze` output | `--performance-report` / run report | |
| `bench/collect` | `ramble results report` | `reframe --restore-session` | |

Two asymmetries worth remembering, because they are where a migration would actually cost
something:

- **`sweep.per_job` is ours alone.** Neither framework lets you say "these axes iterate
  inside one scheduler allocation, those axes become separate jobs." Ramble generates one
  job per experiment; ReFrame one job per test instance. Keeping this knob means a migration
  either gives it up or wraps N cells in a single generated script.
- **Nobody models the host-MPI overlay.** In both frameworks it would live in a custom
  launcher/container-platform subclass, i.e. exactly `make_apptainer_launcher.sh` with a
  different call signature.

---

## 3. The app contract

An application contributes four executables and one metadata file. The runner never
learns an application's name.

```
/container/app.d/<app>/
    app.yaml      # metadata, requirements, declared metrics
    prepare       # prepare <rundir>            -- write inputs; exit!=0 = skip this cell
    launch        # print the argv to run       -- optional; default: exec `binary`
    extract       # extract <rundir>            -- print `key=value` lines to stdout
```

### Where these live

**In the image**, installed by `scripts/build_<app>.sh` alongside the binary. The SIF then
fully describes what it can run, the extractor regex travels with the app *version* it was
written against, and a recorded result can name an image digest and mean it.

The cost is that fixing an extractor regex means rebuilding an image. So the runner also
honours `BENCH_APP_DIR=<host path>` to override, bind-mounted in — fast iteration during
development. Results produced with an override get `app_dir_override: true` in the record,
so they are never mistaken for reproducible ones.

**DECISION 2 — answered: in-image as the contract, `BENCH_APP_DIR` as the override.**

### On the "generalized layers" mental model

Worth refining before it hardens, because the metaphor holds for part of this stack and
bends in a specific place. There are really *two* composition mechanisms, and only one of
them is layers:

| | Build-time composition | Run-time composition |
|---|---|---|
| Mechanism | OCI layers, selected by build-args | bind mounts, `LD_LIBRARY_PATH`, env injection |
| Behaviour | **additive** — each layer only adds | **substitutive** — the host MPI *displaces* the container's `libmpi.so.12` |
| Artifacts | `base_os → … → compiler → mpi → iolibs → final`, then the app image `FROM` it | the generated launcher |
| Where it lives | `containers/devenv/Dockerfile`, `containers/apps/Dockerfile` | `make_apptainer_launcher.sh` + the site profile |
| Portable? | yes — that is the image contract | no — deliberately host-specific |

So: the app image genuinely *is* another Docker layer, and that is the strongest argument
for DECISION 2 — the contract rides the topmost build layer, so it travels with the content
it describes. But the Apptainer step is **not** a layer; it is a format change that
*flattens* the OCI layers into one immutable SquashFS. And the host-MPI overlay is a
run-time substitution, which no Docker layer can express — layers cannot remove or replace,
only add. The benchmark runner is not a layer at all: it is a driver that sits outside the
container and invokes it.

Stated that way the model earns its keep, because it predicts the right design: the app
contract belongs in the image (build-time, additive, portable), and the site profile cannot
(run-time, substitutive, host-specific). Baking the site into the image would destroy the
portability the overlay exists to provide.

### The seam has a provenance gap

The OCI → SIF flattening loses layer identity, which matters for §7. Both
`libexec/Deffile` and `libexec/Deffile.apps` bootstrap from a **mutable tag**:

```
From: ghcr.io/kedziora-csg/hpcdev-apps-x86_64:<tag>-latest
```

There is no `%labels` block and no digest anywhere, so a finished `.sif` cannot say which
image build produced it — and two SIFs built a week apart from the same `-latest` tag are
different content with no way to tell them apart. The `image.digest` field in §7's result
record is therefore **currently unfillable**.

Fix at SIF build time, in `libexec/Makefile`: resolve the tag to a digest once
(`docker buildx imagetools inspect --format '{{.Manifest.Digest}}'`, or `skopeo inspect`),
and stamp it into the definition file's `%labels` along with the app name and version.
`apptainer inspect` then recovers it, and the runner reads it into every result row. Without
this, phase 1 records an image name that cannot be resolved to an artifact — which defeats
the point of recording it.

### The image does not say what it can run on

The same class of gap as the digest, and with the same consequence: a property of
the artifact that the artifact cannot state.

Nothing in an image records the **microarchitecture its binaries were built for**,
and nothing in a result records it either — §7's `image` block carries `sif`,
`digest`, `os`, `compiler` and `mpi`, and stops there. That makes rows
non-comparable in a way that is invisible:

> `nvhpc-mpich` at 86.10 and `oneapi-mpich` at 86.05 GFLOP/s reads as a compiler
> comparison. It is not. `MARCH_FLAGS` is set only for nvhpc, so one of those
> binaries has AVX2 and FMA and the other is baseline `x86-64` — and no field in
> the record says so. HPCG happens to be DRAM-bound, so the difference does not
> show; for a compute-bound app it would, and the table would attribute it to the
> wrong cause.

Two failure modes, and only one of them is loud:

| | symptom | how it is found |
|---|---|---|
| target too **wide** | `SIGILL` on every rank, no output | immediately, painfully |
| target too **narrow** | runs perfectly, gives up half the FLOPs | never, without measuring |

`nvc` defaults to `-tp native` — the *build runner's* CPU — which is the wide
case, and is why `MARCH_FLAGS` exists at all. gcc and icpx default to generic
`x86-64`, which is the narrow case, and is why nobody noticed.

What is needed, in four pieces that each fit somewhere that already exists:

1. **An override per app image.** The base image sets one `MARCH_FLAGS` for every
   library in it, and that value is a compromise across every consumer of that
   image. An application is built for one machine and can afford to be specific —
   Derecho is Zen 3, so `-march=znver3` / `-tp=zen3` is available to an app in a
   way it is not to a general-purpose base. `APP_MARCH_FLAGS` on the app
   Dockerfile does this; empty inherits, which is the safe default.
2. **A record of the effective value**, stamped into the installed `app.yaml` as
   `built_with_march:`. The runner already copies `app.yaml` into every results
   directory, so this costs nothing and makes a row self-describing.
3. **`image.target_arch` in the results record** (§7), for the base image's own
   value, alongside the digest.
4. **A site-declared expectation** (§4) checked at job start, so an over-wide
   image is one line of output rather than a `SIGILL` three hours into a queue.

Note the spelling is per compiler family and cannot be translated centrally
without care: `nvc` rejects `-march=` and silently ignores it, and `-march=x86-64-v3`
is not merely suboptimal on the `aarch64` axis of `matrix-build-images.yaml` — it
fails to compile. Any shared mechanism has to be arch-aware, which is the main
reason this is a build-arg carried by the matrix rather than a constant.

### Three tiers, and the rule that decides which one owns a thing

`SeparationAnalysis.md` proposes a two-way boundary: a container factory and an
app-runner. Microarchitecture shows the app-runner half is really two, because
*being site-specific* is not the same as *running at the site*:

| | site-aware? | runs | produces | promise |
|---|---|---|---|---|
| **base image factory** | no | GitHub CI | `hpcdev-<arch>` | runs anywhere of this arch |
| **site image builder** | **yes** | GitHub CI | `hpcdev-derecho-<arch>`, `hpcdev-apps-<arch>` | runs on *this machine*, well |
| **HPC runner** | **yes** | the cluster | results | measures, never builds |

The middle tier is the one that had no name. `derecho-images-ghcr.yaml` has always
been it — its header is a list of choices made because Derecho is the target (leap
matches the host OS, gcc14 matches `gcc/14.3.0` exactly, mpich because only MPICH
can be displaced by the Cray ABI shim) — but it published into the factory's
namespace, which was harmless only for as long as its images were interchangeable
with the factory's.

The rule that settles ownership:

> **A thing belongs to the tier that would have to change if the machine changed.**

Microarchitecture moves with the machine, so it belongs to the site tier — even
though it is applied by a compiler running in CI. Scheduler dialect, module names
and bind lists move with the machine too, and they are already in the runner tier
(§4). Compiler *version*, MPI *family*, and the library set do not move with the
machine; they are factory concerns, which is why the factory keeps them.

The corollary is a namespace rule, and it bit immediately: both
`derecho-images-ghcr.yaml` and `matrix-build-images-ghcr.yaml` build
`leap-<compiler>-<mpi>`, and the latter *defaults* to `os: leap`. Publishing both
to `.../hpcdev` left one tag meaning either "runs anywhere" or "needs Zen 3",
whichever ran last. A different promise needs a different repository, not a suffix
on a shared one — hence `hpcdev-derecho-<arch>`.

Note what this does **not** argue for: building at the site. Where the compiler
executes is irrelevant, because gcc and icpx target generic `x86-64` no matter what
they are running on. Only `nvc` defaults to native, and that is the behaviour
`MARCH_FLAGS` exists to suppress. Site-specific *workflows* are the unit; a
site-specific *runner* would buy `-march=native` — a flag whose value never appears
in any log — in exchange for self-hosted runner maintenance and images that cannot
be reproduced from CI.

### The geometry ABI

Hooks are handed the run geometry through the environment — the same variables for every
app, so a hook is a small shell script and not an argument-parsing exercise:

| Variable | Meaning |
|---|---|
| `BENCH_APP` | app name |
| `BENCH_RUNDIR` | private, empty, writable cwd for this cell |
| `BENCH_NODES` | nodes in this job |
| `BENCH_RANKS` | total ranks |
| `BENCH_RANKS_PER_NODE`, `BENCH_THREADS` | the decomposition |
| `BENCH_PLACEMENT` | placement name (`ccd`, `numa`, …) — for labelling only |
| `BENCH_SCALE` | app-defined size class (`smoke`, `node`, `weak`, `strong`) |
| `BENCH_TARGET_SECONDS` | how long the run should aim to take |
| `BENCH_CORES_PER_NODE`, `BENCH_CORES_PER_L3`, `BENCH_CORES_PER_NUMA` | probed topology, for apps that size inputs from cache/memory |
| `BENCH_SCRATCH` | site scratch, for apps needing large input trees |

### `app.yaml`

```yaml
app: hpcg
version: "3.1"
binary: /container/bin/xhpcg
requires:
  mpi: true
  openmp: true
  min_ranks: 1
primary_fom: gflops
figures_of_merit:            # Ramble's noun, on purpose
  gflops: {units: GFLOP/s, better: higher}
  wall_s: {units: s, better: lower, provided_by: runner}
success_criteria:
  app_self_validates: true   # extract must emit valid=true|false
notes: |
  Runs shorter than 1800 s are not valid HPCG submissions -- comparison only.
```

### Hook rules

- `prepare` writes into `$BENCH_RUNDIR` and nothing else. Exit non-zero to decline a cell
  (e.g. ranks are not a supported shape) — the runner records `skipped` with the reason
  rather than failing the job.
- `extract` reads only `$BENCH_RUNDIR`, does no network, and prints `key=value` lines.
  Unparseable output is a *missing metric*, not a failed run: exit 0 with no output.
- `extract` emits `valid=true|false` when `app_self_validates` is set. A `valid=false` row
  is recorded but excluded from any "best configuration" comparison.
- **An app with no hooks at all is legal.** Drop in an `app.yaml` with just `binary:` and
  you get wall time. That zero-effort entry point matters for adoption; a contract nobody
  can satisfy in ten minutes will be bypassed.

### What this deletes

From the current PBS script: the `HPCG_NX`/`HPCG_SECONDS` knobs, the `if [ "${APP}" =
"hpcg" ]` block, the `*/xhpcg)` `hpcg.dat` heredoc, and the `GFLOP/s rating` grep. All of
it moves into `/container/app.d/hpcg/{prepare,extract}`, built by `build_hpcg.sh` — which
already writes a reference `hpcg.dat` and already knows the output filename pattern, so
the knowledge is moving to where it already lives.

---

## 4. The site contract

> **Naming, as of phase 4.5 (§10).** What this section calls a *site* is a
> **cluster**. NCAR is the site, Derecho and Casper are clusters within it, and
> each cluster has several node types. The vocabulary here is left as written
> because it is what the code says today; phase 4.5 is where both change
> together.

Derecho first, but the abstraction is worth doing now because **the duplication has
already started**: `PBS/OSU_derecho.pbs` and `PBS/OSU_casper.pbs` are two copies of one
idea, and `Placement_derecho.pbs` and `Placement_derecho_opt.pbs` are two more.

### Already site-agnostic (keep as is)

- `mpi_launch_flags` — the PALS-vs-OpenMPI dialect split. This is the right shape already.
- `_launcher_sniff_family` / `_launcher_sniff_compiler`.

### Site-specific but not yet named as such

| Thing | Where it is now |
|---|---|
| `#PBS` directives, `$PBS_NODEFILE` | copied into every PBS script |
| `module --force purge && module load ncarenv/25.10 …` | copied into every PBS script |
| Cray/PALS/libfabric/GPFS paths | `_launcher_common_paths` |
| container-tag → host-module map | `_launcher_compiler_module`, `load_host_modules` |
| bind list (`/glade`, `/local_scratch`, `/opt/cray`, `/usr/lpp/mmfs`) | `make_apptainer_launcher` |
| **topology constants** | `check_placement.sh`: `SMT_SIBLING_STRIDE=128`, `SMT_CPUS_PER_CORE=2`, `MILAN_CORES_PER_L3=8` |
| queue, walltime, account handling | `submit_placement_matrix.sh` + PBS headers |

### Proposed: `sites/<site>.yaml` + `sites/<site>/`

```yaml
site: derecho
scheduler: pbspro                 # pbspro | slurm
submit: qsub
queue: main
node:                             # fallbacks; `topology: probe` overrides at job start
  cores: 128
  smt: 2
  smt_stride: 128
  cores_per_l3: 8
  cores_per_numa: 16
  sockets: 2
topology: probe
modules:
  bootstrap: >
    module --force purge && module load ncarenv/25.10 &&
    module reset && module load apptainer
  compiler_map: {oneapi: intel, gcc14: gcc/14.3.0, nvhpc: nvhpc, gcc: gcc}
container:
  runtime: apptainer
  overlay: cray-mpich-abi         # selects the launcher recipe in libexec/
  binds: [/glade, /local_scratch, /opt/cray, /etc/cray, /usr/lpp/mmfs]
launcher: {mpich: pals, mpich3: pals, openmpi: openmpi}
scratch: "${SCRATCH}"
```

with `sites/derecho/job.tmpl` (the scheduler-directive skeleton) and
`sites/derecho/site.sh` (anything genuinely imperative). Adding Casper is then a second
YAML plus whatever its overlay recipe differs by; adding a Slurm site is a second
`job.tmpl` and a `srun` arm in `mpi_launch_flags`.

### `site.sh` is split out early; the YAML is not

The two halves have very different payback, so they land in different phases.

`sites/derecho/site.sh` exists **as of phase 1**, because without it a PBS script has
no way to answer "where is the harness" except `$(pwd)` — which forces every job to be
submitted from inside the checkout. That is backwards: a benchmark run belongs in a
scratch directory of the operator's choosing, and the harness belongs wherever it was
cloned. Those are independent paths and neither should be derived from the other.
It also removes the `module --force purge && module load ncarenv/25.10 …` bootstrap
that was copied into all five PBS scripts.

It carries five settings and one function — `NCAR_HPC_ROOT`, `BENCH_IMAGE_DIR`,
`BENCH_RESULTS_ROOT`, `BENCH_SCRATCH`, `BENCH_SITE`, and `bench_site_modules` — and is
found in three places, first one found wins: `$BENCH_SITE_CONF`, then
`~/.config/hpcdev/site.sh`, then `sites/<site>/site.sh` walking up from
`$PBS_O_WORKDIR`. The last keeps a submit-from-the-checkout workflow working with no
setup; the middle one is what makes `qsub /path/to/Placement_derecho.pbs` work from any
directory on the machine.

A copy inside the checkout works `NCAR_HPC_ROOT` out from its own location, so two
checkouts cannot be crossed and cloning the repository somewhere new needs no edit. A
copy outside one has nothing to work it out from and must state it — which is the single
line the setup instructions tell you to change.

`sites/derecho.yaml` — scheduler dialect, queue, bind list, topology fallbacks, the
container/host-MPI recipe — stays at **phase 4**, unchanged. It is a *description*
rather than a dependency: nothing is blocked without it, and its shape cannot be
validated until a second site exists to disagree with it. Splitting it out now would be
guessing at Casper's requirements from Derecho's.

### The site declares the instruction set it can run

`site.sh` already names four paths and a module bootstrap. It should also name
what the hardware supports:

```bash
BENCH_TARGET_ARCH=x86-64-v3        # Derecho: 2 x EPYC 7763, Zen 3 -- AVX2, no AVX-512
```

The runner then checks the app binary against it once, at job start, using
`report_cpu_features` — which already reports both what a node offers and what an
executable requires. That converts the loud failure mode from a `SIGILL` on every
rank three hours into a queue, with no output and an exit code of 132, into one
line before the first cell runs.

It is deliberately a *check*, not an input to anything: the image was built in CI
long before the site profile was read, so a site cannot influence what it
contains — only refuse to measure it.

### Probe the topology, do not hardcode it

`check_placement.sh` argues — correctly — that `MILAN_CORES_PER_L3` must not be *measured
from the placement report*, because a run that does not fill a node touches only part of
each CCD and would silently under-count, then declare the resulting placement optimal.

That argument is against inferring topology from the *run*. It is not an argument for
hardcoding. Probe the *machine* instead, once per job, on a compute node:

```bash
lscpu -p=CPU,CORE,SOCKET,NODE   # SMT stride, cores/socket, NUMA count
lscpu -C                        # or: lstopo-no-graphics --of xml   (hwloc)
```

Write the result to `topology.json` in the results directory and derive every constant
from it. This keeps the stated intent, removes three Milan-specific constants, makes the
rules correct on Casper and on any future non-Milan node, and captures the topology as
provenance — which we currently do not record at all. Keep the YAML values as fallbacks
for when the probe fails.

---

## 5. Placement reporting: warn only on pathology, and make rules cheap to add

You asked for exactly two things here. The good news is that half of it already exists.

### There are already two checkers, and the sweep uses the wrong one

- `check_placement <file> <expected_L3_groups>` — asserts against a **caller-supplied
  expectation**. Used by `Placement_derecho_opt.pbs` and `submit_placement_matrix.sh
  --collate`, both of which carry a hardcoded `want=2` for the `numa` config.
- `placement_summary <file>` — **derives** the expectation from the data plus topology
  (`ceil(threads / cores_per_l3)`) and prints named pathologies. Used by
  `Placement_derecho.pbs`.

`placement_summary` is already the design you are asking for. The action is to **delete
`check_placement` from the benchmark path** and use `placement_summary` everywhere, which
also removes the duplicated `case "${cfg}" in numa) want=2` logic from the collator.

### The checker cannot express a deliberate experiment

`Placement_derecho_opt.pbs` currently sets, uncommented:

```bash
export OMP_PROC_BIND=spread
export OMP_PLACES=threads
```

`OMP_PLACES=threads` binds each OpenMP thread to a **single logical CPU**.
`report_placement.cxx` reports `nallowed`/`affinity` from `sched_getaffinity` called *on
each OpenMP thread* (confirmed at `scripts/report_placement.cxx:466`), so under this
setting every thread reports `nallowed 1` and an affinity list of one CPU.

`check_placement` requires `nallowed == SMT_CPUS_PER_CORE` (2) and `affinity == c,c+128`.
Both fail. **As committed, every configuration in the sweep reports PLACEMENT NOT AS
INTENDED**, and `--collate` prints `FAIL` for all of them.

The defect is in the *checker*, not the script. Toggling `OMP_PLACES` between `threads` and
`cores` is a deliberate experiment — it is how you ask whether SMT siblings should
participate in the threaded computation — and `check_placement` simply has no way to
represent the `threads` intent. It asserts `OMP_PLACES=cores` against every run regardless
of what the run declared.

So the fix is not to change the script back, it is the argument for the design: **the rules
must be told
the intent.** `OMP_PLACES=cores` → expect `smt_cpus_per_thread=2`; `OMP_PLACES=threads` →
expect 1. Since OpenMP settings are about to become a swept axis (§6), the rule set has to
take them as input.

A second, latent instance of the same class: `max_numa > 1` and `max_sock > 1` are
**absolute** thresholds in `placement_summary`, while the L3 rule is derived. Today's three
configurations top out at 16 threads = one NPS4 domain, so neither fires. A `4:32`
configuration would trip `max_numa > 1` for a rank that *cannot* fit in one NUMA domain.
Derive both the same way L3 is derived.

### Split measurement from judgment

Today one awk program both computes facts and decides pathology, which is why adding a
rule means editing awk in the middle of a `printf`. Split it:

1. **awk emits facts only**, as a flat block — `rows`, `ranks`, `nodes`, `threads`,
   `worst_occ`, `oversub_cores`, `max_core`, `max_l3`, `max_numa`, `max_sock`, `strays`,
   `single`, `roam`, `splitcore`.
2. **bash evaluates a rule table**, where a rule is one line:

```bash
#    name              severity  condition                            message
rule oversubscription  fail  '(( worst_occ > want_smt ))'             '%d core(s) carry more threads than intended (worst %d)' oversub_cores worst_occ
rule unpinned          fail  '(( roam > 0 ))'                         '%d thread(s) free to migrate across cores' roam
rule partial_core      warn  '(( single > 0 && want_smt == 2 ))'      '%d thread(s) on one SMT sibling, not a whole core' single
rule split_mask        fail  '(( splitcore > 0 ))'                    '%d thread(s) masked across two different cores' splitcore
rule l3_straddle       warn  '(( max_l3   > min_l3 ))'                'rank spans %d L3 groups; %d would do' max_l3 min_l3
rule numa_straddle     warn  '(( max_numa > min_numa ))'              'rank spans %d NUMA domains; %d would do' max_numa min_numa
rule socket_straddle   fail  '(( max_sock > min_sock ))'              'rank spans %d sockets' max_sock
```

where `want_smt`, `min_l3`, `min_numa`, `min_sock` are derived from the probed topology
and the run's intent. Adding a pathology is then one line, and the runner's contract with
the rest of the world is just:

- **no rule fires** → print nothing beyond a one-line summary. This is the "only warn if
  something is pathological" behaviour you asked for.
- **`warn` fires** → print it, record it, still compare the timing.
- **`fail` fires** → print it, record it, **exclude the timing from best-configuration
  comparison.** A mis-bound run measures the binding, not the code.

### Make the rules testable

`libexec/fixtures/` already holds `trap_openmpi.out`, `trap_mpich.out`, `bound_mpich.out`.
Add `libexec/fixtures/expected/<fixture>.rules` listing the rule names that must fire, and
`libexec/test_rules.sh` to assert it. Then "easy to add new pathological cases" means:
capture one bad run into `fixtures/`, add one `rule` line, add one expectation file. And
the existing three fixtures immediately become regression tests, which they are not today.

### Parse the CSV rows, not the prose

`report_placement` already emits `csv: rank,thread,nthreads,host,cpu,core,socket,numa,l3,
place,nallowed,affinity` rows with a header. `check_placement.sh` parses the *human*
`MPI rank …` lines with positional `for (i…) if ($i == "core")` scanning. Parse the `csv:`
rows instead — that is the stable machine interface the tool already offers, and it means
a change to the human format cannot silently break the checker.

---

## 6. The configuration file

Host-side authoring format is YAML. **The job never parses YAML**: `bench/submit` expands
the matrix and writes a flat `job.env` (plus `job.json` for provenance) into each results
directory, and the in-job runner sources that. This avoids YAML-in-bash entirely and makes
each job's inputs an artifact you can read after the fact.

```yaml
# bench/experiments/derecho-hpcg.yaml
schema: 1
site: derecho
account: SCSG0001                  # --account overrides
defaults:
  nodes: 2
  walltime: "00:30:00"
  repeats: 3                       # see timing hygiene, §7

images:
  from_make: derecho-hpcg          # ask libexec/Makefile -- one definition of "the six"
  # list: [leap-oneapi-mpich-hpcg.sif, ...]   # or name them explicitly

apps:
  - name: hpcg
    scale: node
    target_seconds: 60

placements:
  - {name: pureMPI, ranks_per_node: 128, threads: 1}
  - {name: ccd,     ranks_per_node: 16,  threads: 8}
  - {name: numa,    ranks_per_node: 8,   threads: 16}

omp_variants:
  # Default is ONE variant.  Measured on HPCG (2026-08-19) the difference between these
  # two is minor at best, so crossing them doubles every sweep for little signal -- opt in
  # per experiment instead, via sweep.matrix below.
  - {name: percore, OMP_PROC_BIND: close,  OMP_PLACES: cores}    # 2 logical CPUs/thread
  # - {name: perthr,  OMP_PROC_BIND: spread, OMP_PLACES: threads}  # 1 logical CPU/thread

sweep:
  matrix:  [images, apps, placements, omp_variants]   # the full cross product
  per_job: [placements, omp_variants]                 # what ONE job iterates
```

**First measured data point.** On HPCG, `OMP_PLACES=threads` versus `cores` made little or
no difference to the score. That is consistent with HPCG being memory-bandwidth-bound — DRAM
is the limit, not core throughput or the shared FPU that SMT siblings contend for — so the
*magnitude* of this axis should be expected to be app-dependent, and an FP-throughput-bound
code (HPL, dense kernels) could behave quite differently. Two consequences:

- keep the toggle, drop it from the default cross-product (above);
- treat "which axes actually move this app" as something `app.yaml` could eventually
  declare, so a sweep does not spend node hours on axes a given app is insensitive to.

`per_job` is the knob that is hardcoded today (one job per image; all placements inside
it). Naming it explicitly lets you trade queue wait against job length without editing a
script — and lets a long app go one-cell-per-job.

`ranks × threads` is currently constrained to `cores_per_node` by prose in the header
comment. Make it a validation in `bench/submit`, but with **two** legal products rather than
one:

| `ranks × threads` | Meaning | SMT siblings |
|---|---|---|
| `cores_per_node` (128) | one thread per physical core | **not** used for compute |
| `cores_per_node × smt` (256) | one thread per hardware thread | both siblings compute |
| anything else | rejected unless `allow_undersubscribed: true` | — |

The rejection matters because `--cpu-bind depth` packs consecutively from core 0, so a
smaller product crowds every rank onto the low chiplets rather than idling cores — a wrong
answer that looks like a valid data point.

The 256 row is the one worth calling out, because it is easy to conflate with `OMP_PLACES`.
**At `ranks × threads == 128`, neither `OMP_PLACES=cores` nor `OMP_PLACES=threads` puts work
on both SMT siblings** — you have 128 threads on 128 cores either way, and the two settings
differ only in whether a thread's mask is one logical CPU or two. Genuinely engaging SMT for
computation requires the 256 product (e.g. `16 ranks × 16 threads`, or `8 × 32`). So
"threads vs cores" and "SMT on vs off for compute" are two different axes, and the config
needs to express both.

### Running the winner

Once the sweep has an answer, the same tool runs the best configuration:

```yaml
profiles:
  production:
    placement: ccd
    omp: percore
    images: [leap-oneapi-mpich-hpcg.sif]
```

`bench/submit --profile production` then runs only that cell. Better:
`bench/collect --emit-profile` **generates that block** from the results, so the
benchmark's output is the production configuration rather than something transcribed by
hand from a table.

**DECISION 3 — answered: YAML, definitively.** Human readability of the experiment
definition is a requirement, not a preference; JSON stays only as the degraded fallback if
PyYAML is unavailable.

### Designing for an eventual local-LLM agent

Asked whether a future agent that authors these configs and app contracts should influence
the design. It does — but almost entirely by *reinforcing* the same choices, with three
cheap additions. It does not argue for a different architecture.

What already helps, unchanged: declarative YAML over imperative scripts; `results.jsonl`
over prose; `key=value` from `extract`; the facts/rules split in §5; `csv:` rows from
`report_placement`. An agent and a careful human want the same things.

The three additions worth making, and they help humans first:

1. **A JSON Schema for both YAML formats** (`bench/schema/experiment.json`,
   `bench/schema/app.json`). This is the single highest-value item: it turns "did I write
   this correctly?" into a check that runs in a second instead of a build failure three
   hours into a queue. It also gives editors autocomplete, and gives an agent a target it
   can validate against without a cluster.
2. **`bench validate` with structured output and stable exit codes.** Expand the matrix,
   check every image exists, check every referenced app declares a contract, print the cells
   that *would* run — submit nothing. Distinguish, by exit code, *config invalid* /
   *image missing* / *app contract missing* / *geometry rejected by the app*. An agent
   cannot read prose failure text reliably; neither can a script.
3. **Keep files small and single-purpose.** A local model has a small context window, so
   five 150-line scripts with a header comment each beat one 700-line runner. This also
   happens to be the right call for review and testing.

What to **avoid** doing for an agent's sake: adding templating, conditionals, or macros to
the YAML to make it more expressive. Agents do worse with clever formats, not better — the
same as humans. And do not build a natural-language front end; the schema *is* the
interface.

The observation that makes this tractable: **the app contract already turns app onboarding
into an agent-sized task.** "Write `prepare` and `extract` for app X, then prove it under
`BENCH_SCALE=smoke` in CI" is bounded, has a fast verifier, and cannot damage anything else.
That is a far better shape for delegation than "modify the runner."

Schema and `validate` are cheap enough that they belong in **phase 3**, alongside the config
file they describe, rather than waiting for phase 6.

---

## 7. The results contract

### What the runner always records, for every cell

`wall_s`, `exit`, the placement verdict and the list of rules that fired. No app
cooperation needed.

### The record

One JSON object per cell, appended to `results.jsonl` in the job's results directory.
JSONL rather than CSV because metric sets differ per app, appending is crash-safe, and
`bench/collect` can flatten to CSV or a table at read time.

```json
{
  "schema": 1,
  "timestamp": "2026-08-17T18:04:11Z",
  "site": "derecho", "job_id": "7024910.desched1", "nodes": 2,
  "image": {"sif": "leap-oneapi-mpich-hpcg.sif",
            "digest": "sha256:…", "os": "leap",
            "compiler": "oneapi", "mpi": "mpich",
            "target_arch": "-march=x86-64-v3"},
  // target_arch: what the BASE image was built for.  The app may differ -- see
  // app.built_with_march below and the discussion in §3.  Without both, two rows
  // can differ by an instruction set and the table will call it a compiler.
  // digest: requires the SIF-labels fix in §3 -- today's Deffiles bootstrap
  // from a mutable `-latest` tag and record no digest at all.
  "app": {"name": "hpcg", "version": "3.1", "scale": "node",
          "app_dir_override": false, "built_with_march": "-tp=zen3"},
  "placement": {"name": "ccd", "ranks_per_node": 16, "threads": 8,
                "omp": {"OMP_PROC_BIND": "close", "OMP_PLACES": "cores"},
                "mpiexec_flags": "-ppn 16 --cpu-bind core -d 8",
                "verdict": "ok", "rules": []},
  "repeat": 1,
  "wall_s": 71.4, "exit": 0, "valid": true,
  "metrics": {"gflops": 12.83}
}
```

### Provenance header

You asked that the app output, or a file beside it, carry everything that is in the
`Placement_derecho.pbs` file header. `run_placement()` in that script already writes a
`# key value` block into each `.out`; generalize it into one `emit_provenance` function
used by every cell, and write these siblings into each results directory:

| File | Contents |
|---|---|
| `run.meta` | the `# key value` header: image, digest, compiler, MPI family, nodes, ranks, threads, OMP settings, exact `mpiexec` line, launcher path, site, job id, git SHA of the harness |
| `topology.json` | probed node topology (§4) |
| `modules.txt` | `module list` output |
| `env.txt` | full environment as the run saw it |
| `launcher.sh` | the generated Apptainer launcher, verbatim |
| `job.env` / `job.json` | the expanded configuration this job was given |
| `placement_<cell>.out` | `report_placement` output, header block included |
| `results.jsonl` | the records above |

Keep the `# key value` shape — `grep '^#'` gives a human the header, and it stays
machine-parseable. The rule is: **a results directory is self-contained.** Reading it
should never require the config file, the workflow log, or knowing which script ran.

### What goes to stdout

The same rule settles what the job log should look like, because the two are the same
question asked twice. Both PBS scripts currently print their diagnostics — `module
list`, the environment dump, `ldd`, the generated launcher — into the log.
`Placement_derecho.pbs` spends about 86 lines on it once, which is tolerable.
`Placement_derecho_opt.pbs` spends roughly 375 lines per job on it against about 40
lines of narrative, and two items account for most of that: a 113-line `cat
${launcher}`, and an unfiltered `ldd` repeated for every configuration.

The fix is **not** a `--verbose` flag. Relocate, do not suppress: every file in the
table above is written unconditionally, and stdout carries only what a person reads
while a job is queued or after it fails —

- the geometry of each cell and its placement verdict,
- the figure of merit and the wall time,
- anything that made the runner decline, skip or abort a cell.

A flag that *hides* detail by default is the wrong trade for the case it exists to
serve. Porting to a new site, or bringing up a new app, is exactly when the detail is
wanted — and exactly when re-queuing a job to get it back costs hours. A file costs
nothing and is there either way. So `BENCH_VERBOSE=1` means only "also echo those
files to stdout as they are written", for watching a live job. It changes what is
*displayed*, never what is *recorded*, and no run is ever missing information because
nobody set it.

Two specifics to carry into the rewrite, since they are the current noise and both
dissolve once the loop moves into `bench/runner.sh`:

| Today | Then |
|---|---|
| `cat ${launcher}` into the log | `launcher.sh`, verbatim, in the results directory — already in the table above |
| unfiltered `ldd` per configuration | the one `libmpi` line into `run.meta`, the full `ldd` into a sibling file, once per image rather than once per cell |

Note while moving the second one: it is announced as `--- ldd check on $APP ---` but
inspects `${REPORT_EXE}`, so it has never checked the application binary it names.

### Timing hygiene

- **`SECONDS` has 1-second granularity.** The current `t0=${SECONDS}` is too coarse for
  short cells. Use `date +%s.%N` (SLES 15 ships bash 4.4, so `EPOCHREALTIME` is not
  available).
- `wall_s` is launch-to-exit and **includes** per-rank Apptainer startup and the first
  read of the `.sif` off GPFS. That cold-cache cost lands on whichever cell runs first.
  Either run one discarded warm-up cell per image, or record `warm: false` on the first
  cell so it can be excluded. Prefer the app's own timer for cross-configuration
  comparison and treat `wall_s` as the fallback.
- `repeats:` with min-and-median reporting, not a single sample.
- Record whether the node was shared (`#PBS -l place=…`); an unshared node is a
  precondition for comparing anything.
- Rows with a `fail` placement rule, or `valid=false`, are recorded but never win.

---

## 8. File layout and the rename path

> **Superseded as a target by phase 4.7** (`BenchRunnerPlanAddendum.md` §6).
> The tree below is what phases 3 and 4 built. Phase 4.7 moves `bench/` to the
> repository root as `hpcrun/`, with `sites/` beside it, the runner's libraries
> from `ncar-hpc/libexec/` into `hpcrun/lib/`, and the SIF build into `sif/`,
> and files the two cluster entry points under `sites/ncar/derecho/`. The
> reasoning in the two subsections below still holds.

```
containers/deploy/
  bench/
    submit                     # host: read YAML, expand matrix, generate + submit jobs
    runner.sh                  # in-job: site- and app-agnostic sweep body
    collect                    # host: results.jsonl* -> table/CSV; --emit-profile
    experiments/
      derecho-hpcg.yaml
      derecho-osu.yaml
  sites/
    derecho.yaml
    derecho/{job.tmpl,site.sh}
    casper.yaml                # later
  ncar-hpc/
    libexec/                   # unchanged: launcher, placement rules, fixtures, Makefile
    PBS/
      App_benchmarker_derecho.pbs    # was Placement_derecho_opt.pbs
      Placement_derecho.pbs          # KEEP, unchanged in purpose (see below)
      OSU_{derecho,casper}.pbs       # fold into bench/ as an app, then delete
```

### On the rename

`App_benchmarker_derecho.pbs` becomes a **thin** entry point — PBS directives, source the
site profile, `exec bench/runner.sh` — for the hand-`qsub` case. For matrix submission,
`bench/submit` generates a job script per job from `sites/derecho/job.tmpl` and submits
that. Both paths run the same `runner.sh`.

Why generate rather than reuse one static file: scheduler directives cannot be fully
parameterized inside the file. You are already fighting this — `submit_placement_matrix.sh`
overrides `-l select=` and `-l walltime=` on the `qsub` line and smuggles the rest through
`-v NCAR_HPC_ROOT=…,container_img=…,RESULTS_DIR=…`. A generated script puts the real
`select=` in the file, drops the `-v` channel, and leaves behind *the exact script that
ran* as an artifact. JUBE and Ramble both generate; it is the right call.

### Keep the two placement scripts separate

`Placement_derecho.pbs` answers **"does this image work on this host?"** — does the Cray
MPICH ABI shim displace the container's `libmpi`, does the binding come out clean. It is
an image-certification integration test, and it belongs to the factory.

`App_benchmarker_derecho.pbs` answers **"which configuration is fastest?"** It is a
consumer of certified images.

Different questions, different audiences, different cadence. Do not merge them. They
already share everything worth sharing through `libexec/`, which is the correct amount of
coupling.

---

## 9. `hpcg-smoketest-ghcr.yaml` → `app-image-builder-ghcr.yaml`

> **Paths change under phase 4.7** (`BenchRunnerPlanAddendum.md` §8). The
> generic Dockerfile becomes `apps/Dockerfile`, and it copies `apps/<app>/`
> from its own build context instead of running
> `/container/extras/build_${APP}.sh` out of the base image. Today's app layer
> builds from the recipe that was current when the *base* image was built, so a
> fix to an app's build script or extractor needs a base rebuild before it
> reaches an app image (addendum finding F1). Phase 5 also takes over three
> more items from the addendum: build flags read from the machine description,
> app image repositories named for their target, and image identity read from
> SIF labels rather than file names.

Current shape: HPCG's name appears in the workflow name, the job name, the tag string, the
Dockerfile path, the smoke-test body (`test -x /container/bin/xhpcg`, the `hpcg.dat`
heredoc, the `GFLOP/s` grep), the artifact name, and the log filename.

Target shape:

```yaml
on:
  workflow_dispatch:
    inputs:
      app: {type: choice, options: [hpcg, osu, wrf, kokkos], default: hpcg}
      os: {type: choice, options: [leap, almalinux9, noble], default: leap}
      app_march_flags: {type: string, default: ""}   # empty inherits the base image; see §3
      compilers: {type: string, default: "oneapi,gcc14,nvhpc"}
      mpis: {type: string, default: "mpich,openmpi"}
      image_version: {type: string, default: "26.08"}
  workflow_call:                # so a controller can drive it
    inputs: { ...same... }
```

Two changes make it genuinely app-generic:

1. **One Dockerfile for all apps.** Replace `containers/apps/hpcg/Dockerfile` with
   `containers/apps/Dockerfile` taking `ARG APP` and running
   `/container/extras/build_${APP}.sh`. The current file is already app-agnostic apart from
   the two `HPCG_`/`xhpcg` strings. Per-app extras go in an optional
   `containers/apps/<app>/args.env` sourced for build args.
2. **The smoke test runs the app contract**, not app-specific YAML steps:

```bash
docker run --rm --env OMP_NUM_THREADS=2 "$app_image" bash -lc '
  d=/container/app.d/'"$app"'
  test -d "$d"                                  # contract present?
  rundir=$(mktemp -d) && cd "$rundir"
  BENCH_SCALE=smoke BENCH_RANKS=2 BENCH_THREADS=2 BENCH_RUNDIR="$rundir" \
    "$d"/prepare "$rundir"
  mpiexec -n 2 $mpiexec_args $("$d"/launch)
  "$d"/extract "$rundir"                        # must print key=value
'
```

That is the payoff of the contract: **CI exercises the same hooks the Derecho benchmark
calls**, so a broken extractor fails in GitHub Actions rather than three hours into a
queued PBS job. `BENCH_SCALE=smoke` is what keeps it seconds long.

Also worth doing here: stamp the app name, version, and `app.yaml` digest into image labels
so a results record can name the exact image it measured.

Note the matrix-axis gotcha from `CLAUDE.md` applies: if `compilers`/`mpis` become
dispatch inputs, they have to be expanded into the matrix via `fromJSON` on a base axis,
not bolted on with `include:`.

**DECISION 4 — answered: it replaces `matrix-smoketest-applications.yaml`**, with
benkirk's consent to the direction.

So phase 5 *deletes* that workflow rather than leaving it beside the new one. Two
consequences:

- The old workflow builds apps inside base images and discards them; the new one publishes
  app-bearing images and smoke-tests them through the app contract. Anything the old matrix
  covered that the new one does not — notably its `arch: [x86_64, aarch64]` axis and its
  `continue-on-error` app list — has to move into `app-image-builder-ghcr.yaml`'s inputs, or
  be dropped deliberately rather than by omission. Enumerate that before deleting.
- `matrix-smoketest-applications.yaml` is currently in **`UpstreamPRPlan.md` Bucket A** (PR 2
  edits it to swap `hello_world_mpi` → `report_placement`). Upstream still has the file, so
  that hunk stays valid for PR 2 — but with benkirk's consent on record, the replacement
  itself becomes a *future* upstream contribution rather than a fork-only change. Noted
  there.

### Phase 5, as built (2026-09-29)

Built on the branch `phase-5-app-images` and merged 2026-09-30. It takes in the addendum's F1, F2 and F5,
and follows the target-in-the-tag decision in `ImagePublishingPlan.md` §2.

**`apps/`, not `containers/apps/`.** `apps/Dockerfile` takes `ARG APP` and
copies `apps/<app>/` from its own build context: `build.sh`, plus the contract
in `app.d/` beside it. `scripts/build_hpcg.sh` and `scripts/app.d/hpcg/` moved
there with `git mv`. From the base image the build relies only on the base
contract. So a fix to HPCG's build or its extractor reaches the next app image
without a base rebuild (F1). OSU's contract stays in `scripts/app.d/`, because
it belongs to the base image. `build.sh` no longer runs `docker-clean`:
`apps/Dockerfile` does that, and run by hand under apptainer it would have
emptied the host's `/tmp`.

**What is built comes from the machine description (F2).** Each cluster's
`images:` block gains `target:` and `march:`, the flags per compiler family.
Derecho and Casper both state `znver3`, spelled `-march=znver3` and, for
nvhpc, `-tp=zen3`. The addendum sketched these per sub-cluster. They belong to
the image set instead, because Casper's two node types run one set.
`sitegen --check` refuses two clusters that spell one target differently,
since one tag would then mean two builds. The target joins every app image's
name, and `images.mk` lists the app images outright, so `sif/Makefile`
chooses the app repository by membership rather than by suffix.
`apps/matrix.py <cluster>` turns the block into the workflow's matrix, as
`{"include": [...]}` for `fromJSON`. So the images the workflow publishes and
the images `make <cluster>-<app>` pulls are one list, and a test compares them.
The dispatch inputs narrow it and cannot widen it.

**`app-image-builder-ghcr.yaml`.** A `plan` job runs `matrix.py` for the
chosen cluster. Then one build job per app image builds `apps/Dockerfile` on
`<base_repo>-x86_64:<os>-<compiler>-<mpi>-<version>`, publishes it as
`hpcdev-apps-x86_64:<tag>-{<version>,latest}`, and smoke-tests the published
image. The base repository is an input, defaulting to today's `hpcdev-derecho`,
so switching to the NCAR factory is one default. The smoke test is
`apps/smoke.sh`: the contract's own hooks, driven by hpcrun's
`app_contract.sh` at `HPCRUN_SCALE=smoke`, and it passes only if `extract`
prints the app's `primary_fom` and no `valid=false`. It ran on Casper against
three existing HPCG images and one base image carrying OSU, and it failed as
it should on an image with no HPCG contract. `build.sh` then built HPCG on the
oneapi-mpich and nvhpc-openmpi base images under apptainer (`-march=znver3`,
`-tp=zen3`), and the smoke test passed on the result.

**Labels (F5, and §9's "stamp the app into image labels").** Each app image
carries `hpcdev.app`, `.app.version`, `.app.yaml.sha256`, `.os`, `.compiler`,
`.mpi`, `.target` and `.march`, and `apptainer build` keeps them in the `.sif`.
`make_apptainer_launcher.sh` reads `hpcdev.compiler` and `hpcdev.mpi` before it
falls back to the file name, and `runner.sh` takes `hpcdev.os` and
`hpcdev.target` from the labels too, recording the target as `image.target`
in every row. Older images have no such labels and are read exactly as
before.

**What `matrix-smoketest-applications.yaml` covered, and where each part
goes.** It has never run in this fork. It crossed six compilers, two MPI
families, `{nogpu, cuda}` and `{x86_64, aarch64}` on the portable
`ncarcisl/hpcdev` images, and in each job it did three things:
- printed the environment;
- built and ran `report_placement`;
- built DART, WRF, MPAS, ESMF and Kokkos with `continue-on-error`.

`report_placement` is part of the base contract, and every Casper and Derecho
job exercises it. The five app builds test that the base stack can build
science codes, which is a factory concern (`ImagePublishingPlan.md` §4), so
they leave with the factory rather than moving here. The `aarch64` and `cuda`
axes are dropped deliberately: no cluster description names either.
`hpcg-smoketest-ghcr.yaml` is superseded outright. Both are deleted, with
`containers/apps/hpcg/Dockerfile`, now that the new workflow has published and
smoke-tested the Derecho set.

**The first dispatch failed, and its cause condemns the old smoke test.** The
base images' `ENTRYPOINT` is `bash --rcfile /container/config_env.sh --login
-c '${*}' --`, which joins its arguments and splits them again on
whitespace. So the workflow's `bash -lc "smoke.sh hpcg 2 2"` ran `smoke.sh`
with no arguments: `hpcg 2 2` became `$0 $1 $2` of the inner shell. The same
splitting means `hpcg-smoketest-ghcr.yaml`'s one multi-line `bash -lc '...'`
only ever ran `set`, which prints the environment and exits 0. Its green runs
never ran HPCG. The step now hands the entrypoint plain words:
`docker run <img> /src/apps/smoke.sh hpcg 2 2`.

**Checked, 2026-09-30.**
- *The workflow.* Dispatched from the GitHub website, first for gcc14 +
  openmpi alone, then for Derecho's full set. It published all six
  `leap-*-hpcg-znver3` images and passed their contract smoke tests. The
  nvhpc images, which have the largest base (about 8 GB), fit the runner.
- *On Casper.* `make derecho-hpcg` built the six `.sif` files, and `make
  check-images` reports each current. The workflow's eight `hpcdev.*`
  labels survive `apptainer build`. `-march=znver3` is real in the binary --
  185 `%ymm` and 65 `vfmadd` instructions, identical to the old image's -- even
  though its GNU property note reads `x86-64-baseline`, because gcc fills that
  note in only with `-mneeded`.
- *Jobs.* All were on harness `beb4022`, clean tree.
  - Casper `casper-hpcg`, all three images, on `htc-genoa`: nine runs, all exit
    0. Each image got the host Open MPI built with its own compiler, which the
    launcher now reads from `hpcdev.compiler`: 5.0.8 for gcc14 and nvhpc,
    5.0.9 for oneAPI. nvhpc's contract records `-tp=zen3`, the others
    `-march=znver3`.
  - Derecho, `leap-oneapi-mpich-hpcg-znver3`: three cells, nine runs, all exit
    0 and `placement=ok`. `libmpi.so.12` came from Cray MPICH's
    `lib-abi-mpich`, which the label `hpcdev.mpi: mpich` selected. The medians
    -- 85.9 GFLOPS at pureMPI, 73.4 at ccd, 43.3 at numa -- agree with the
    2026-09-29 run of the image it replaces (85.9, 73.4, 43.6) to within 0.7%,
    as identical code should.
  - Every row recorded `image.target: znver3` and its image digest.

  Results are in `/glade/derecho/scratch/kedziora/hpcrun-phase5-casper-set` and
  `/glade/derecho/scratch/kedziora/hpcrun-phase5-derecho`.

The experiments name sets, not files, so they needed no edit.

---

## 10. Phasing

Each phase is independently useful and independently revertible.

| Phase | Work | Why first / value |
|---|---|---|
| **0** | Split measurement from judgment in `check_placement.sh`; rule table with severities; probe topology into `topology.json`; make `want_smt` follow `OMP_PLACES`; derive the NUMA/socket thresholds; turn `fixtures/` into a test | Fixes the FAIL-everything bug in §5, and nothing else can be trusted until the checker is. No renames, no new files outside `libexec/`. |
| **1** | `emit_provenance`, `run.meta`, `results.jsonl`, `bench/collect`; **stamp the source image digest into SIF `%labels`** (§3); **quiet the job log by relocating the diagnostics into the sibling files, with `BENCH_VERBOSE=1` to echo them** (§7); **`sites/derecho/site.sh` so a job can be submitted from anywhere** (§4) | Results become self-contained and machine-readable. Still HPCG-specific. Without the digest stamp, `image.digest` cannot be filled. The stdout cleanup is the same edit as writing the sibling files, so it costs nothing here and would be duplicated work done separately. |
| **2** | App contract: `/container/app.d/<app>/{app.yaml,prepare,launch,extract}` installed by `build_<app>.sh`; `libexec/app_contract.sh` drives it; runner stops knowing about `hpcg.dat`; `bench/collect` ranks by the app's declared `primary_fom` and `better:` | The structural change. Every HPCG string is gone from the PBS script. Proven by adding OSU as the second app with no runner edit — deliberately unlike HPCG (no input file, flags via `launch`, results on stdout), and `libexec/test_app_contract.sh` exercises both off-cluster. |
| **3** | `bench/{submit,runner.sh}` + YAML config + generated job scripts; **JSON Schema for both YAML formats + `bench validate` with stable exit codes** (§6); rename to `App_benchmarker_derecho.pbs`; retire `submit_placement_matrix.sh` | The rename lands here, after it is true. Schema and `validate` come now, not at phase 6 — they pay for themselves in human use and are what make agent authoring viable later. |
| **4** | `sites/derecho.yaml` (the declarative half; `site.sh` landed in phase 1, see §4); fold the remaining `OSU_*.pbs` / `FE_derecho.pbs` module bootstraps onto it; add Casper | Second site validates the abstraction. Doing this before Casper is speculative. **Built — see below.** |
| **4.5** | Rename the middle level: **site → cluster**, and introduce the three-level model site (NCAR) / cluster (Derecho, Casper) / sub-cluster (node type). Merges §11.6. **Rename built; sub-clusters not yet — see below.** | The name is wrong now and every value it governs is being written twice. Must precede 5, which builds an image for a "named machine" — naming it correctly is a prerequisite, not a follow-up. |
| **4.6** | A second scheduler: Slurm, for TACC. Named the PBS assumptions and the Slurm shape; **implement when there is an account to test against** | The abstraction is half there already — per-scheduler templates, an `srun` arm in `mpi_launch_flags`, `scheduler.kind`. What is missing is three places that still assume PBS in code. Designing the rest from a manual is how the Casper node type came out wrong twice. |
| **4.7** | Lay the repository out by concern: `bench/` to the root as `hpcrun/`, `sites/` beside it, the runner's libraries into `hpcrun/lib/`, the SIF build into `sif/`, `NCAR_HPC_ROOT` removed; then image sets and the host-MPI root read from the machine description. **Proposed; runs before the sub-cluster half of 4.5.** See below and `BenchRunnerPlanAddendum.md` | Sub-clusters should be written at the final paths, and TACC is the point at which a runner loading its libraries from `ncar-hpc/` through `NCAR_HPC_ROOT` stops being awkward and becomes false. |
| **5** | `app-image-builder-ghcr.yaml` + generic `containers/apps/Dockerfile`; **delete `matrix-smoketest-applications.yaml`** after enumerating what it covered (§9); carry `app_march_flags` through as a per-app build-arg (§3) | CI now validates the contract on every app build. The microarchitecture override belongs here because this is where an app image is built for a *named machine* rather than for everyone. |
| **5b** | Per-sub-cluster app targets: a sub-cluster's `images.target`/`march` override its cluster's, so each node type gets app images built for it (Casper: `znver4` for Genoa, `cascadelake` for Cascade Lake). **Proposed 2026-10-13; done 2026-10-29** -- see "Per-sub-cluster app targets" below and `ImagePublishingPlan.md` §5, steps 3-4 | Casper runs Derecho's Zen 3 app builds today, forgoing AVX-512 on both node types, and on its own base images named for and tuned to Derecho. The switch to the factory's portable base rebuilds every app image anyway, so the targets cost no extra rebuild there -- and not before, so no Cascade Lake build sits on a Zen 3-tuned base. |
| **5c** | GPU node types: Derecho's A100 nodes as a sub-cluster with `node.gpus`, app images on the factory's `-cuda` base, `--nv`, one GPU a rank (as `set_gpu_rank` did) and GPU-aware Cray MPICH (GTL), `requires.gpu`, and `host_software` for vendor binaries the site installs; STREAM and HPL on both node types, McCalpin and netlib on the CPUs and NVIDIA's HPC-Benchmarks binaries on the GPUs; the GPU node type uses nvhpc only, with NCCL from the site's `nvhpc/26.1`. **Proposed 2026-10-30** -- see `GpuNodesPlan.md` | The factory's CUDA images have never been built or run here, and the runner has no GPU anywhere in it; both are found out on one node before anything is built on them. |
| **6** | Decision point: Ramble/ReFrame re-evaluation against the §2 exit criterion, using the mapping table in §2 | Deliberate, with data. |
| **6+** | Agent-assisted app onboarding, on top of the phase-3 schema | Optional. The contract, not the tooling, is what makes it possible. |

Phases 0–2 are worth doing regardless of whether you accept the rest of this document.

### Phase 3, as built

Landed as `bench/{submit,validate,runner.sh}`, `bench/benchlib/`,
`bench/schema/{experiment,app}.json`, `bench/experiments/derecho-{hpcg,osu}.yaml`
and `sites/derecho/job.tmpl`. `Placement_derecho_opt.pbs` became
`PBS/App_benchmarker_derecho.pbs` — 502 lines down to 131, of which about 90 are
the header and the site-profile search. `submit_placement_matrix.sh` and
`timings.txt` are gone; `bench/test_bench.sh` (40 checks, no cluster) runs from
`libexec/Makefile test` beside the other suites.

Five things the plan left open were decided while building it:

1. **`sweep.per_job` may not hold `images` or `apps`.** A job builds one
   launcher, resolves one app contract, and records one `ldd` and one `run.meta`
   — all properties of an image and an app, none of which change between cells.
   Letting either vary inside a job would mean re-deriving them per cell and a
   results directory that no longer describes a single thing. Rejected with
   `EXIT_CONFIG` rather than accepted into a `job.env` the runner would
   half-honour. Every use `per_job` is named for in §6 — trading queue wait
   against job length, one cell per job for a long app — is still expressible.

2. **The exit codes are numbered in the order the checks run**: 3 config, 4
   geometry, 5 image, 6 contract. §6 lists them in a different order, but it is
   an enumeration, not an ordering. Numbering by check order makes "the lowest
   code found" and "the earliest thing that is wrong" the same rule, which
   matters because the later checks are only meaningful once the earlier pass.

3. **`apps:` entries take an optional `label:`.** Two entries of the same app
   differing only in `env:` — `osu_alltoall` and `osu_allreduce` — need
   something to name their job directories and result rows apart. Defaults to
   `name`, so the single-app case is unchanged.

4. **The host reads its node geometry from `site.sh`**
   (`BENCH_CORES_PER_NODE`, `BENCH_SMT`), not from `sites/derecho.yaml`, which
   stays at phase 4. `bench/validate` has to reject an illegal `ranks × threads`
   before there is a node to ask, and that is the only moment the rejection is
   cheap. The job still probes `lscpu` and its answer is the one that reaches
   `topology.json`; the runner re-checks against it, because a job can also
   arrive by hand or land on a node unlike the one the profile describes.

5. **PyYAML has a fallback reader, not a JSON-only fallback.** DECISION 3 made
   JSON the degraded path if PyYAML is missing. In practice the two places
   PyYAML is least likely to be installed — a bare login node and a CI container
   — are exactly where "did I write this correctly?" most needs an answer in a
   second, and a validator you cannot run is not a validator. `benchlib/yamlish`
   uses PyYAML when it imports and otherwise parses the subset our own files
   use, refusing anchors, aliases, tags and multi-document input rather than
   guessing. `test_bench.sh` parses every shipped `.yaml` both ways and asserts
   they agree, so the risk of drift is checked rather than hoped about. The same
   pattern covers `jsonschema`, which is likewise optional.

### Phase 4, as built

Landed as `sites/{derecho,casper}.yaml`, `bench/schema/site.json`,
`bench/benchlib/sitefile.py`, `bench/sitegen`, `libexec/check_arch.sh` and
`libexec/test_site.sh`. `sites/derecho/job.tmpl` became
`sites/job.pbspro.tmpl`; `sites/casper/site.sh` and
`bench/experiments/casper-hpcg.yaml` are new. The three legacy PBS scripts
now source a site profile instead of carrying their own module bootstrap.
All five suites run from `libexec/Makefile test`: 157 checks, no cluster.

Six things were decided while building it.

1. **The YAML generates `site.sh`; it is not read at submit time.** §4 left
   open how the declarative half would reach a job, and the obvious answer —
   `bench/submit` expands it into `job.env` — reaches only jobs that went
   through `bench/submit`. The hand-qsub entry point does not, and neither does
   the factory's `Placement_derecho.pbs`, the three legacy scripts, or the
   off-cluster suites. The one file all of them already source is
   `sites/<site>/site.sh`, so `bench/sitegen` writes a marked block into it and
   the four per-operator paths above the marker are never touched. That split
   is the real content: those four are properties of the *operator*, everything
   generated is a property of the *machine*. `bench/sitegen --check` fails
   `test_bench.sh` while a block is stale, which is the contract `schemadoc`
   already has with `schema/README.md`.

2. **No defaults were kept behind the moved constants.** The bind list, the
   module maps and the launcher dialects are gone from
   `make_apptainer_launcher.sh` rather than left as `${VAR:-<literal>}`
   fallbacks. A defensive default would mean a typo in a YAML key silently
   resolves to Derecho's paths — which on Derecho looks like everything
   working, and is exactly the failure a second site exists to expose. Sourcing
   the launcher with no profile now fails at source time, naming the missing
   function. The same applies to `probe_topology.sh`: with no profile its
   fallback reports one core and no SMT, which refuses every real placement,
   rather than inventing 128 cores on a machine that has 36.

3. **`bench_site_*` are shell functions, not a table of variables.** A `case`
   statement generated per lookup reads better than twenty
   `BENCH_COMPILER_MODULE_<tag>` variables, survives a family name that is not
   a legal identifier, and gives one place for the `*)` arm that says the site
   does not support this thing.

4. **The generated assignment is `[ -n "${X:-}" ] || X='value'`.** The obvious
   `X="${X:-value}"` breaks on a value containing `${NAME}` — which a
   `lib_dirs` entry naming a module's variable does — because the inner brace
   closes the outer expansion at the wrong place, and escaping the dollar does
   not help since it is the *brace* that ends it. Single quotes take no
   expansion at all, so the stored text is exactly what the YAML said, and the
   only forbidden character is the single quote itself, which the generator
   refuses rather than tries to quote.

5. **The overlay recipe stayed as code.** The YAML names *which* recipe an MPI
   family uses — `cray-mpich-abi`, `host-openmpi`, `none` — and supplies its
   binds, library path and environment. The body stayed in
   `make_apptainer_launcher.sh`, because which of Cray's two library
   directories carries the MPICH ABI, and why `OPAL_PREFIX` must be pinned when
   the container ships an OpenMPI of its own, are arguments rather than data.
   This is the line §4 already drew and it held.

6. **`job.tmpl` became per-scheduler, not per-site.** Derecho's was generic PBS
   Pro, and Casper's would have been a byte-for-byte copy. It is now
   `sites/job.pbspro.tmpl`, with `sites/<site>/job.tmpl` still winning where a
   site needs directives of its own. A Slurm site is one new
   `sites/job.slurm.tmpl` rather than one file per machine.

`BENCH_TARGET_ARCH` and the `report_cpu_features` check from §4 landed here
rather than in phase 1, where they were never implemented. `arch_check` runs
once, after the app contract resolves and before any node hours are spent, and
refuses an over-built binary unless `BENCH_ALLOW_ARCH_MISMATCH=1`. Its limit is
stated in the file: `report_cpu_features` can see AVX-512 and SVE use, so a
binary built `-march=x86-64-v3` and run on a v2 host would pass unnoticed. That
is the narrow guarantee, and it is the class that has actually bitten this
project.

Two things this phase did *not* do. `libexec/wrap_apptainer.sh` still names
`/glade` and `/local_scratch` itself: it is an interactive convenience wrapper
on the factory side that runs `make <image>.sif` and never sources a profile,
so folding it in is a separate change with its own risk and no phase-4 mandate.
And the nine-line search for the profile is still repeated in four PBS scripts.
It cannot be factored out without something to find the factoring — the file
that would hold it is itself located by that search — so what is shared is the
policy, in the profile, and what is duplicated is only the walk.

7. **A job claims the whole node unless told otherwise.** `bench/submit` used
   to derive `ncpus` and `mpiprocs` from the site's core count unconditionally,
   which is right for a benchmark — a co-tenant's work on the same node lands in
   your timings as noise you cannot see, cannot subtract and will not know is
   there, so paying for idle cores is the cheaper mistake. It is wrong on a
   machine whose nodes are shared by design. `defaults.exclusive: false` now
   asks for exactly what the cells use; `jobfile.select_size` decides, and
   `bench/validate` says out loud that such a run is not a source of comparable
   numbers. The two are deliberately not `max()`ed together: exclusive is a
   different claim, not a larger one.

**Casper describes one node type, and is still unverified.** Its hardware table
lists at least six core counts across four processor generations — 36-core
Skylake and Cascade Lake, 48- and 64-core EPYC, 128-core Milan on the A100
nodes, 62 usable of 64 on the EPYC 9554P nodes. `sites/casper.yaml` therefore
describes the **high-throughput Cascade Lake nodes** (`crhtc<nn>`, 2 × Xeon Gold
6240, 36 cores) and says so in its own header rather than pretending to cover
the machine. Its `node:` block is measured — `probe_topology.sh` on `crhtc55` —
and the probe's first run on non-AMD hardware turned up something the Derecho
sweep depends on and this hardware does not have: `cores_per_l3` and
`cores_per_numa` are both 18, because an Intel die shares one cache across the
socket. A cache-aligned and a NUMA-aligned placement are the same arrangement
there, so `casper-hpcg.yaml` is pure MPI and nothing else.

The HOST side has now passed there in full: `bench/validate casper-hpcg` on a
Casper login node (2026-09-02) exits 0 with every one of its six checks green.
It resolved the site profile through `$BENCH_SITE_CONF`, agreed that the
generated block was current, read 36 cores back out of it, found all three
images on disk, and — with `apptainer` loaded — looked inside each one and
confirmed `/container/app.d/hpcg/app.yaml`. It also ran on a login node with no
`jsonschema` installed, which is the case `benchlib/schema.py`'s fallback
validator exists for.

That last check earned its place immediately. The first run reported the
contract MISSING in all three images, because they predated phase 2 and carried
the HPCG binary with nothing telling the runner how to drive it. Three jobs
would have queued, resolved a launcher, probed the topology and then found
nothing to benchmark. `make check-images` was extended to cover the `-hpcg` app
images at the same time, since it checked only the base set and the `.sif` rule
is a timestamp rule -- an image built before the app layer existed looks current
to `make` and is not.

The first SUBMISSION exposed a real defect, which is what a first run is for.
Three jobs reached their nodes, printed their node lists and died sourcing
`make_apptainer_launcher.sh` with "no site profile has been sourced" -- while the
profile plainly had been sourced. Both entry points source it and then `exec`
the runner, and **exported variables cross an `exec` but shell functions do
not**. So `NCAR_HPC_ROOT` arrived and `bench_site_mpi_overlay` did not. Phase 4
introduced that hazard by moving the module maps and overlay lookups from literals
in the shell into generated functions, and no test crossed an exec boundary.

`runner.sh` now re-sources the profile when the functions are absent, naming
`$BENCH_SITE_CONF` -- which both entry points export for the purpose -- so a job
recovers the same profile it was submitted with rather than searching again from
a different directory. Re-sourcing rather than `export -f`: exported functions
travel as mangled environment entries, are not portable across shells, and would
make the profile's contents depend on how a job was started. `test_bench.sh` now
sources and `exec`s for real, and that test was confirmed to fail without the
fix.

**The harness now runs on Casper.** Three jobs, nine runs, 2026-09-03. The
module bootstrap came up; the host Open MPI displaced the container's for all
three compilers, with Lmod rebuilding it against each (`gcc/14.3.0`,
`nvhpc/25.9`, `intel-oneapi-compilers/2025.3.2`); the binds were sufficient;
`/proc` plus `UCX_POSIX_USE_PROC_LINK=n` was enough for UCX inside the
container; the contract resolved; the placement checker, `results.jsonl` and
`bench/collect` all worked. `sites/casper.yaml` is now `verified: true`, which
refers to that and to nothing about the numbers.

Three things it turned up.

**The node type was not ours to choose.** The request said `ncpus=8` and named
no processor, and landed on AMD EPYC 9554 nodes -- 64 cores, one socket, 8 cores
per L3, one NUMA domain -- rather than the 36-core two-socket Cascade Lake nodes
the file described. The `crhtc` prefix names the high-throughput *pool*, not a
node type, and both live in it. `sites/casper.yaml` now describes the EPYC nodes,
measured from that run, and records the Cascade Lake measurement beside it.

**The wrong `node:` block did no harm, which is the point.** Every threshold came
from `probe_topology.sh` reading the real machine, so the run was correct while
its fallback was wrong. §4 argued for probing rather than hardcoding; this is that
argument demonstrated rather than asserted.

**`target_arch` agreed for the wrong reason.** `x86-64-v4` was declared for
Cascade Lake, and Genoa reported `x86-64-v4` too, because both have AVX-512. The
check passed without checking anything, which is worth knowing when reading a
`cpu` line.

Also recorded, as caveats rather than faults: the host Open MPI version is not
uniform across compilers on Casper (5.0.8 for gcc14 and nvhpc, 5.0.9 for
oneapi), so a comparison across those images is also a comparison across two MPI
versions; and asking for eight CPUs of a shared SMT node gets eight *logical*
CPUs, so every rank was pinned to a single SMT sibling and the placement checker
warned on all nine runs -- correctly, and as the price of `exclusive: false`.

Everything that is not the node geometry is still inferred from
`PBS/OSU_casper.pbs`, so `verified: false` stands and `bench/validate`,
`bench/sitegen` and the generated profile all say so. It lists no `mpich`
family, because Casper has no Cray PALS and no ABI shim, so neither Derecho
recipe applies; an absent family makes the runner refuse such an image by name,
which is the right answer until somebody has tried it.

**Sub-clusters are the next thing this needs, and were deliberately not built.**
One `node:` block cannot describe Casper, and Derecho will have the same problem
once its GPU nodes are in scope. The encouraging finding is how little varies:
the bind list, the module bootstrap, the scheduler, the queue and the host-MPI
recipe are the same across every Casper node type, so only `node:` and
`target_arch` differ. That makes the eventual change additive — a `subclusters:`
map whose entries override `node:`, and an experiment naming which one it wants
— rather than a rewrite, which is why doing it after the first verified run is
cheaper than doing it before. Building it now would also have meant guessing at
PBS resource attribute names from a documentation table, which is exactly how
the first draft of this file ended up claiming a node type that does not exist.

### Phase 4.5, proposed: site, cluster, sub-cluster

**The criticism.** What this document calls a *site* is a cluster. NCAR is the
site; Derecho and Casper are two clusters within it; each cluster has several
node types. Three levels are being described with two names, and the middle one
has taken the name of the outer.

**The evidence is already in the files.** Sixteen values are identical between
`sites/derecho.yaml` and `sites/casper.yaml`, and they are not identical by
coincidence — they are NCAR conventions rather than Derecho facts:

```
modules.compiler_map.oneapi     intel          the NCAR module set names it `intel`
modules.compiler_map.gcc14      gcc/14.3.0
modules.bootstrap               module load ncarenv/25.10
container.runtime               apptainer
container.bind_map./usr/lib64   /host_lib64
scheduler.kind / .submit        pbspro / qsub
```

Both also bind `/glade`, which is one filesystem mounted on both machines. Every
one of those is edited twice today and will eventually be edited once, in a way
that leaves the other copy behind — which is the same failure this phase removed
from five PBS scripts.

**The three levels, by what actually varies.**

| level | what belongs to it | evidence today |
|---|---|---|
| **site** — NCAR | module naming conventions, the `ncarenv` bootstrap, GLADE, the container runtime, the scheduler dialect | the sixteen identical values above |
| **cluster** — Derecho, Casper | queue, walltime limit, which MPI families can be hosted and by which overlay recipe, the cluster-specific binds and library paths | the Cray paths, the whole `mpi:` block, `scheduler.queue` |
| **sub-cluster** — node type | `node:` in full, including `target_arch`, **and how to ask the scheduler for it** | §11.6, and the first Casper run, which asked for no processor type and got a different one than the file described |

**A sub-cluster is not only a description.** The first Casper run corrects the
design sketched in §11.6, which said only `node:` and `target_arch` vary. A third
thing does: the scheduler request. That job asked for `ncpus=8` with no processor
selector and was given EPYC 9554 nodes where the file described Cascade Lake
ones, because both sit in the same `crhtc` pool. A sub-cluster that says what
hardware it is but not how to obtain it describes something you cannot ask for,
which is worse than useless — it looks authoritative and is not. So each entry
needs its scheduler selector alongside its geometry, something like

```yaml
subclusters:
  htc-genoa:      {select: "cpu_type=genoa",      node: {cores: 64, ...}}
  htc-cascadelake:{select: "cpu_type=cascadelake", node: {cores: 36, ...}}
```

with `bench/submit` folding that into the `select=` directive.

**`node.select` landed early, in phase 4.** Not as scope creep but because the
first Casper run made the gap concrete: a description that says what the
hardware is and not how to obtain it produces jobs that measure whatever the
pool had free. `sites/<site>.yaml` now takes `node.select` beside the geometry it
belongs to, `sitegen` emits `BENCH_NODE_SELECT`, and `jobfile` appends it to the
select chunk rather than passing a separate `-l` — a resource that chooses a
node belongs to the chunk being described. Casper carries `cpu_type=genoa` and
its jobs now read

    #PBS -l select=2:ncpus=64:mpiprocs=64:ompthreads=1:cpu_type=genoa

That is forward-compatible rather than temporary: a `subclusters:` entry carries
its own `node:` block, and `select` is already inside it. `bench/validate` says
`NO PROCESSOR SELECTOR` where one is absent, which is the state Derecho is in
and is correct there — it has one CPU node type today.

**The attribute is `cpu_type`, confirmed from `pbsnodes` on 2026-09-03**, and it
is populated on every Casper node. Counting by `cpu_type` and NCAR's
site-defined `Qlist` resource, which tags the queues a node may serve:

| `cpu_type` | high-throughput | other pools |
|---|---|---|
| `genoa` | 64 | 6 vis, 6 largemem |
| `cascadelake` | 50 | 12 jhublogin, 4 nvgpu, 4 gdex/rda, 2 largemem |
| `skylake` | 4 | 7 vis, 4 nvgpu, 4 jhublogin, 2 plain |
| `milan` | — | 8 nvgpu (the A100 nodes) |
| `sapphirerapids` | — | 2 nvgpu (the H100 nodes) |
| `turin` | — | 4 gdex/rda |
| `mi300a` | — | 2 amdgpu |

That table explains the surprise: the high-throughput pool is 64 Genoa against
50 Cascade Lake, so a request naming no processor was always most likely to land
on Genoa.

`Qlist` is worth a note of its own, and a correction. Every node carries the
value `system` except the eight `gdex,rda` ones, which are the Research Data
Archive nodes the documentation describes as reserved, so `system` marks general
availability and selects nothing. The other tags — `htc`, `vis`, `nvgpu`,
`largemem`, `jhublogin`, `gdex`, `amdgpu` — name **execution queues**, and on
Casper you submit to the `casper` routing queue, which assigns one. So `Qlist`
is for *reading* the machine, not for steering it: putting it in a select clause
would fight the router rather than direct it. A sub-cluster's `select:` should
carry `cpu_type` alone, which is verified to work there.

Two of those rows are not in `sites/CasperDoc.md` at all: `turin` and `mi300a`.
The hardware table also says four RDA nodes where the scheduler reports eight.
So the documentation is behind the machine, which is a second reason this phase
must be designed against `pbsnodes` rather than against a table.

**This is one change with sub-clusters, not two.** Adding `subclusters:` beneath
a level that is misnamed would fix the bottom of the hierarchy while cementing
the confusion in the middle. Both are the same edit to the same schema, the same
generator and the same vocabulary, so doing them separately means two format
bumps and two passes over every file. §11.6 is therefore folded into this phase.

**What it does not cost.** The runtime contract does not change at all.
`bench/sitegen` already flattens a description into one block of plain shell
variables and functions; it would merge site, cluster and sub-cluster host-side
and emit exactly the same flat block. Nothing a compute node sources changes
shape, `make_apptainer_launcher.sh` and `probe_topology.sh` are untouched, and
`libexec/test_site.sh` — which runs against a synthetic profile rather than
against Derecho's values — keeps passing unchanged. This is a change to how a
machine is *described*, not to what a job *reads*, and that is what makes it
tractable.

**What it does cost.** `schema: 1` becomes `schema: 2` in both formats. An
experiment's `site:` key becomes `cluster:` and gains an optional `subcluster:`.
`BENCH_SITE` splits into `BENCH_SITE` (`ncar`) and `BENCH_CLUSTER` (`derecho`),
with both recorded in every `results.jsonl` row — a results-format change worth
making at the same time rather than twice. `sites/` becomes a two-level tree,
and `bench/validate` gains a rule that a cluster names a site that exists. The
profile search grows a level, which is worth care: the fix that made a
`~/.config` copy answer only for the site it names has to become "only for the
cluster it names".

**The build side, and the one genuinely expensive part.**
`containers/deploy/ncar-hpc/` is already named for the site and is roughly
right. The image repository is not:
`ghcr.io/kedziora-csg/hpcdev-derecho-x86_64`, built with `-march=znver3` in
`derecho-images-ghcr.yaml`. That flag targets Derecho's **CPU nodes** — a node
type — and the first Casper run will consume those images on Cascade Lake
hardware, where Zen 3 code runs correctly but is not what anyone would have
chosen. So the repository name states a cluster, the content promises a
microarchitecture, and the consumer is a third machine.

Phase 5 is where an app image is built for a named machine, so that is where the
question must be answered: does a tuned image belong to a cluster or to a
microarchitecture? Renaming a published GHCR repository is the one part of this
that is externally visible and not cheap to undo — every existing digest pin and
every `Deffile` names it — so it is a decision to take deliberately, possibly by
publishing under a new name and leaving the old one in place, rather than a
rename to carry out as part of a refactor.

**Why before phase 5.** Phase 5 carries `app_march_flags` through as a per-app
build-arg and is described as the point where an app image is built for a *named
machine* rather than for everyone. Naming that machine correctly is a
prerequisite for that, not a follow-up to it.

### Phase 4.6, proposed: a second scheduler

TACC is the reason this becomes concrete, and it is worth noticing that TACC is
a second **site** in phase 4.5's sense — Frontera, Stampede and Vista are its
clusters — so the two changes reinforce each other rather than compete. It also
runs Slurm, which nothing here has ever run against.

**What is already scheduler-shaped**, from phases 3 and 4, mostly by accident of
having done the work once carefully:

| already there | what it does |
|---|---|
| `scheduler.kind: pbspro \| slurm` | an enum, so a typo is refused rather than silently accepted |
| `scheduler.submit` | `qsub` or `sbatch`, read from the profile |
| `sites/job.<kind>.tmpl` | the template lookup is already per-scheduler, so a Slurm site is one new file and not one per machine |
| `mpi_launch_flags` | already has an `srun` arm beside `pals` and `openmpi` |
| `bench_site_mpi_launcher` | the site says which dialect a family uses, so nothing infers it |

**What is genuinely PBS-specific**, and each needs a decision rather than a
translation:

| where | what | Slurm |
|---|---|---|
| `sites/job.pbspro.tmpl` | the `#PBS` directive block, `select=`/`place=` | `#SBATCH`, `--nodes`, `--ntasks-per-node`, `--cpus-per-task`, `--exclusive`, `--constraint` |
| `benchlib/jobfile.select_size` | one chunk description carrying nodes, cores and ranks together | three separate flags; the `exclusive` distinction stops being a core count and becomes a flag |
| `node.select` | `cpu_type=genoa` inside the chunk | `--constraint=...`, which is a job-wide flag, so it stops being a select clause |
| `scheduler.place` | `-l place=scatter:excl` | partly `--exclusive`, partly `--distribution`, partly the default |
| `runner.sh` | `$PBS_NODEFILE` for the node list | `$SLURM_JOB_NODELIST`, which is a *range expression* and needs `scontrol show hostnames` to expand |
| `provenance.sh` | `qstat -f` for the job's real `place` and `select` | `scontrol show job`, different keys, and "was this node shared" is asked differently |
| `bench/submit` | `qsub` returning a job id on stdout | `sbatch` prints `Submitted batch job N` |
| `experiment.defaults.queue` | a PBS queue | a Slurm *partition*, which is the same idea under another name |

**The shape this suggests.** The directive block is already behind a
per-scheduler template, and `mpi_launch_flags` already dispatches on a dialect
the site names. What is missing is the same treatment for the three places that
still assume PBS in code: the select-versus-flags rendering in `jobfile`, the
node list in `runner.sh`, and the job-resource query in `provenance.sh`. Each is
small on its own; the risk is that a Slurm arm written from documentation would
be wrong in ways nobody notices, exactly as the Casper node type was.

**So this is designed now and implemented when there is an account to test it
against.** That is not caution for its own sake: this project has now twice
produced a confidently wrong description by reasoning from a hardware table or a
manual rather than from `pbsnodes` and a job that ran. A Slurm arm with no Slurm
to run it on would be a third. The useful preparation in the meantime is to keep
the PBS assumptions *named* — which is what the table above is for — so that
when access exists the work is a list rather than a search.

One thing worth doing before then, because it costs nothing and is true either
way: `pbs_place` and `pbs_select` in `run.meta` are PBS-shaped key names for a
scheduler-independent question, namely "did this job have the node to itself and
how were its chunks spread". Renaming them at the same time as the phase 4.5
results-format change would avoid a second format bump.

### Phase 4.5, as built so far

The rename landed 2026-09-05; sub-clusters have not. They were planned as two
commits on one branch for a reason that held up: the first is a rename with no
behaviour change and is mechanically checkable, the second is new capability.

**The layout, in full.** Directories nest and the profile is renamed, which was
the more disruptive of the two options considered and was chosen deliberately:

```
sites/
  job.pbspro.tmpl            per SCHEDULER, not per machine
  ncar.yaml                  the SITE
  ncar/
    derecho.yaml             a CLUSTER
    casper.yaml
    derecho/cluster.sh       the operator's paths + the generated block
    casper/cluster.sh
```

`sites/ncar.yaml` now holds the sixteen values that were identical between the
two cluster files, and each cluster states only what differs. Derecho's own file
is down to its Cray paths, its queue, its geometry and its MPI recipes; Casper's
to its queue, its Genoa geometry, `/proc` and Open MPI.

**One schema, checked twice.** `schema/site.json` became `schema/cluster.json`
and describes the complete thing. Each FILE is checked against it for shape --
which catches a typo in the file it was made in -- and the MERGED result is
checked for completeness in `benchlib/sitefile.py`, because neither half could
satisfy that alone. Nothing in the schema says `required` any more.

**The merge rules are three lines and they matter.** Scalars take the cluster's
value; lists take the site's entries then the cluster's, deduplicated; maps
merge key by key. So `container.binds` reads as "what NCAR mounts, then what this
machine adds", which is exactly how somebody would say it aloud. There is
deliberately no way to REMOVE an inherited value: a site value some cluster must
not have was never a site value, and moving it down is the honest fix.

**`mpi:` is not inherited, on purpose.** It is the least shared and most
consequential part of a description -- Casper has no Cray PALS and therefore no
mpich at all -- and a family inherited by accident would be a cluster claiming
to run an image it cannot. Three duplicated lines are the price of stating
availability once per cluster, explicitly.

**Vocabulary, everywhere it was wrong.** An experiment says `cluster:` not
`site:`. `BENCH_SITE` is now `ncar` and `BENCH_CLUSTER` is the machine, both
exported and both recorded, so results can be grouped either way without a
reader having to know that `derecho` implies NCAR. `benchlib/site.py` became
`benchlib/cluster.py`, `exp.site` became `exp.cluster`,
`libexec/test_site.sh` became `test_cluster.sh`, and `--site` became
`--cluster`.

**The results format went to schema 2**, because `site` used to hold what is now
the cluster. A reader seeing schema 1 should treat that row's `site` as its
cluster; the rows already on disk are not rewritten.

**The profile search grew a level and lost none of its guarantees.** It globs
`sites/*/<cluster>/cluster.sh`, because an experiment names only its cluster and
repeating the site in every experiment would be one more thing to keep in step.
Two sites owning a cluster of the same name is refused by name rather than
resolved by guessing. A `~/.config/hpcdev/site.sh` from before the rename is
still honoured, since no rename here can reach a copy in somebody's home
directory.

**What is left.** *(Done 2026-09-29; see "sub-clusters as built" below.)*
`subclusters:` is declared in the schema so a file can be
written against it, and nothing reads it yet. That is the second commit: each
entry overriding `node:` -- including the `select` this project learned the hard
way is not optional -- and an experiment key naming which one it wants. Casper's
Cascade Lake and Genoa entries are the first two, and its file already records
both measurements in its header waiting for them.

All 182 checks pass across the five suites, and a dry-run submission from an
unrelated directory produces the same job script it did before the rename.

**The first run on the new layout found one defect, and it was in the rename
itself.** Derecho, 2026-09-24: eighteen cells, fifty-four runs, every placement
`ok`, and figures agreeing with the two previous sweeps to within 0.2% at
`pureMPI`. The cluster profile was found at its new path, merged from two files,
and `BENCH_CLUSTER` came out right. `BENCH_SITE` did not: every row says
`site: derecho` where it should say `ncar`.

The cause was `bench/submit` writing it, and the first diagnosis was wrong.

It looked like an inherited environment variable: the generated block honours a
value already set, which is what makes `BENCH_QUEUE=main bench/submit ...` work,
and the rename changed what `BENCH_SITE` MEANS -- from the machine to the
organisation -- so a shell still exporting last week's correct value would have
produced exactly this. That reading was plausible, and wrong. Re-running with a
clean environment produced the same wrong label.

The real cause is one line in `benchlib/jobfile.py`. `job.env` carried
`BENCH_SITE=<cluster name>`, and the rename's mechanical pass changed
`exp.site.name` to `exp.cluster.name` on the right-hand side while leaving the
variable it was written into called `BENCH_SITE`. So the file stated the cluster
name under the site's name. `runner.sh` sources `job.env` AFTER the profile, so
it overrode what the profile had just asserted -- which is why asserting harder
in the profile changed nothing.

Two fixes, and the second is the one that mattered.

**Identity is asserted, not offered.** `BENCH_SITE` and `BENCH_CLUSTER` are
plain assignments in the generated block; every other setting keeps its
override. They are not settings -- they are what the file says it describes.
This is sound on its own and it is not what was broken here.

**`job.env` states no identity at all.** Not a corrected value: none. The
profile is where identity comes from, and a second file repeating it -- sourced
later, and never read by an operator -- is the same duplication this phase
exists to remove, with the added property that one silently wins. `job.json`
records both names for the reader; only the profile sets them. The test for it
sources the two files in the order a job does, because the values were never the
problem and the ordering always was.

Worth noting what the failure was not. The run was correct in every respect that
affects a number -- the right machine, the right geometry, the right binds, the
right MPI, a clean placement verdict on all eighteen cells. Only the label was
wrong, and it was wrong in a field that exists precisely so results can be
grouped by organisation. That is a good argument for having added the field.

### Phase 4.5, sub-clusters as built (2026-09-29)

The second commit, on the branch `phase-4.5-subclusters`, written at the
paths phase 4.7 left.

**The description.** `subclusters:` maps a name to a node type, and each entry
states its `node:` **in full**. Nothing is inherited from another entry or from
a cluster-wide block, and a cluster with sub-clusters has no top-level `node:`.
Casper's two node types share almost nothing: one socket against two, 8 cores
per L3 against 18, one NUMA domain against two. So a key one entry forgot
would otherwise be taken silently from the other, which is the failure the
three-level model exists to remove. `default_subcluster:` names the entry used
when an experiment names none. It is required, because which hardware a job
lands on is a decision.

**What a job sources is still flat.** `sitegen` emits one `case` arm per entry
into `cluster.sh`, chosen by `HPCRUN_SUBCLUSTER` when the profile is sourced.
The chosen arm **assigns** its geometry and unsets what it does not state. It
does not offer it, the way other settings honour the environment: the
sub-cluster is itself the override, and a value left in a shell that sourced
the file for the other node type would describe the wrong hardware. An unknown
name leaves no geometry at all, which the host tools and `runner.sh` refuse by
name. A cluster of one node type generates the same block as before, so
Derecho's profile did not change.

**Hardware cores and schedulable CPUs are two numbers** (§11 item 9). This is
`node.ncpus`, taken from `resources_available.ncpus` on 2026-09-29: Casper's
htc Genoa nodes offer 62 of 64 cores, and its Cascade Lake nodes 34 of 36. The
geometry check still reasons in hardware cores. An exclusive job asks for
`ncpus`, and `validate` refuses (exit 4) any request above it, so it no longer
queues forever. That closes the whole-node Casper sweep's failure: 64 ranks on
a node that offers 62 is refused before submission, with the reason.

**Choosing one.** The experiment format goes to **schema 2**: `images.from_make`
becomes `images.set` (4.7c deferred the rename to this change), and
`subcluster:` is new. `submit` and `validate` take `--subcluster`. A version-1
file is refused with the two-line fix. The generated `job.pbs` exports
`HPCRUN_SUBCLUSTER` before it sources the profile, or unsets it. The host side
sources the profile with the variable set to the experiment's choice or
removed. So a leftover in the operator's shell never chooses, which a check
confirms. `job.json`, `run.meta` and every results row record the sub-cluster.
Rows from a one-node-type cluster carry `null`.

**Casper's two.** `htc-genoa` is the default and holds the nodes every Casper
job has used. `htc-cascadelake` was measured by a one-CPU `probe_topology` job
on crhtc53: 2 x 18 cores, SMT 2, stride 36, 18 cores per L3 and per NUMA
domain. It was then confirmed by the first HPCG job there. Derecho has one CPU
node type and no sub-clusters.

**Checked.** 219 checks, 21 of them new: the description rules, choosing by
file, by flag and by default, the shell-leftover case, the `ncpus` refusals,
what `job.pbs` and the sourced profile contain, and the version-1 refusal. On
Casper the same experiment ran on both node types at harness `2b4ee0e` with a
clean tree. Job 6083942 ran on `htc-cascadelake` (crhtc53, crhtc62), and job
6083944 on `htc-genoa` (crhtc69, crhtc80). Each job's own probe matched its
sub-cluster's description, `select` carried the matching `cpu_type`, and all six
runs exited 0 with the expected shared-node `placement=warn`. Results are in
`/glade/derecho/scratch/kedziora/hpcrun-subclusters-casper`.

**Found on the way, and fixed.** `run.meta`'s `pbs_select` read
`cpu_type=cascadela`. `qstat -f` wraps a long value at 80 columns onto a
tab-led line, and `provenance.sh` turned that tab into a space, which ended the
value. Derecho's shorter select line never reached the wrap.

**Not done here.** Per-sub-cluster build flags (F2 in the addendum) belong to
phase 5. `Placement_derecho.pbs` and the legacy scripts hard-code their own
`#PBS -l select`, so a sub-cluster reaches them only through
`qsub -v HPCRUN_SUBCLUSTER=...` for the geometry, not for the request. Neither
runs on a cluster that has sub-clusters today.

### Adding a cluster, made routine (2026-10-13, branch `cluster-onboarding`)

Done ahead of TACC, because describing Casper took three tries and the
next machine should not.

- **`cluster.sh` is wholly generated for a new cluster.** About ten
  hand-written lines at the bottom of every profile found the clone, the
  images, the results root and scratch. They were identical everywhere and
  missing from a new cluster's file, so a fresh profile never found its
  clone. Those lines now end the generated block. The results root comes
  from the scheduler's own variable (`PBS_O_WORKDIR`, `SLURM_SUBMIT_DIR`),
  and scratch from a new `paths:` block in the site file. For a cluster
  with no `cluster.sh` yet, `sitegen` also writes the operator's four
  overrides, all blank. A test generates a Slurm cluster in a throwaway
  clone and sources its profile under `set -u`.
- **`hpcrun/clusterinit draft <site>/<cluster>`** writes the cluster's
  YAML from what a login node can answer:
  - node types and grantable CPUs (`pbsnodes`/`sinfo`);
  - the distro, mapped to a base-image OS;
  - compiler and MPI modules, and the MPI's prefix variable (Lmod);
  - MKL as a host library;
  - the container runtime.

  The draft is `verified: false`. Everything it cannot answer is a
  commented-out TODO, so `sitegen` refuses the draft by name until a person
  supplies it.
- **`clusterinit probe-job`** writes a one-CPU job that prints a `node:`
  block to paste, measured by `probe_topology`. Run on Casper, both node
  types' blocks matched `casper.yaml` exactly. Casper's draft, with the
  probe's block and two TODOs filled in (queue and binds), loads as a
  complete description.
- **[sites/README.md](../../sites/README.md)** is the guide: the five steps,
  and what a Slurm site still needs from phase 4.6. That is the job
  template, the node list, and a host-MPI overlay for Intel MPI or
  MVAPICH.

### Per-sub-cluster app targets (phase 5b), proposed 2026-10-13

**The problem.** Casper's two node types run Derecho's builds, at two levels:
- **The base images** are `hpcdev-derecho-x86_64:leap-...`: named for
  Derecho, with libraries compiled `-march=znver3`. That permits AMD-only
  instructions, so they are not guaranteed to run on Cascade Lake, and the
  start-of-job check inspects only the app's binary. The factory's move fixes
  this: its base images are portable and named for OS, compiler and MPI
  only (`ImagePublishingPlan.md` §5).
- **The app images** are built for `znver3`, because the target is stated
  once per cluster, in `images.target`. Genoa and Cascade Lake both have
  AVX-512, and the seam study measured what that is worth to
  arithmetic-bound code: DGEMM ran 1.1x faster on Zen 4 and 1.7x on Cascade
  Lake. A library that dispatches at run time reaches that from a portable
  build. An app's OWN compute-bound loops reach it only when the app is
  built for the node type. This step is what fixes that.

The study's conclusion, which this keeps, is that the base stays portable.
Tuning goes in the app layer, and run-time dispatch in the base's libraries
covers the rest. A sub-cluster chooses its app target, not its base image.

**The description.** A sub-cluster may carry `images.target` and
`images.march`, overriding its cluster's. The OS, compilers, MPI families
and apps stay cluster-wide: they follow the host's modules, which do not
vary by node type.

```yaml
# sites/ncar/casper.yaml
images: {os: leap, compilers: [oneapi, gcc14, nvhpc], mpi: [openmpi], apps: [hpcg]}
subclusters:
  htc-genoa:
    images: {target: znver4, march: {default: -march=znver4, nvhpc: -tp=zen4}}
    node: {...}
  htc-cascadelake:
    images: {target: cascadelake, march: {default: -march=cascadelake, nvhpc: TODO}}
    node: {...}
```

nvhpc's `-tp` spelling for Cascade Lake is to be read from the NVHPC
documentation, not guessed. `sitegen --check`'s rule that two clusters
naming one target must spell it identically extends to sub-clusters across
the whole site.

**Names.** One tag still means one build. The target is in the tag and the
`.sif` name -- `leap-gcc14-openmpi-hpcg-znver4.sif`, `...-cascadelake.sif`
-- and `images.mk` gains them. A set keeps its cluster's name
(`casper-hpcg`), and resolves to the images of the sub-cluster the
experiment runs on. So `casper-hpcg --subcluster htc-cascadelake` runs
Cascade Lake builds, with no change to the experiment.

**Checks.**
- `validate` refuses an image whose `hpcdev.target` label (or name) is not
  the node type's.
- `apps/matrix.py <cluster>` lists each distinct target across a cluster's
  sub-clusters once, so one dispatch builds them all, and images shared
  between clusters are still built once.
- Test: the sets for each sub-cluster, the override, the refusal, and the
  matrix.

**When.** With the factory switch (`ImagePublishingPlan.md` §5, step 3),
before its rebuild, so each node type's app images are built once and on
the portable base. Not before: a Cascade Lake build on today's Zen 3-tuned
base would keep the AMD-instruction risk underneath it.

**Acceptance.** `casper-hpcg` on both node types after the rebuild.
- `run.meta` records `image_target znver4` on Genoa and `cascadelake` on
  Cascade Lake.
- The architecture check passes.
- `report_cpu_features` shows the binary using AVX-512.
- HPCG is bound by memory bandwidth, so its figure need not move.

What an app's own arithmetic gains is measured with the first
compute-bound app the project adds, not with HPCG.

*Progress, 2026-10-29.* Done: implemented, dispatched from the branch
`phase5b-subcluster-targets`, built with `make casper-hpcg`, and accepted.
- **Description.** `subclusters.<name>.images: {target, march}` in
  `schema/cluster.json`. Casper's cluster-wide `znver3` is gone: only targets
  some node type uses are built, and `sitegen` refuses a cluster target that
  every node type replaces. Genoa is `znver4` (`-tp=zen4`), Cascade Lake
  `cascadelake` (`-tp=cascadelake`). Both nvhpc spellings were read from
  `nvc -help -tp` in the base image (nvhpc 26.5), and `-tp=zen4` was checked
  to emit zmm code.
- **Sets and builds.** `sitefile.image_sets(sf, subcluster)` resolves
  `casper-hpcg` to the node type's images; with no sub-cluster it is every
  target's, which `images.mk` and `make casper-hpcg` build.
  `app_builds` lists each target once, so `matrix.py casper` is 18 images.
  `target_conflicts` compares node types as well as clusters.
- **Refusal.** `checks.images` reports `wrong` for an app image whose
  `hpcdev.target` label -- or, unlabelled, the fifth word of its name -- is not
  the node type's. `validate` and `submit` exit 5 on it. A portable image
  passes anywhere.
- **Seam experiments.** `casper-blas` and `casper-simd` list the Genoa build.
  A Cascade Lake run names its own with `--images`.
- **CI smoke test.** GitHub's runners are often Zen 3, with no AVX-512, and a
  `znver4` or `cascadelake` binary would SIGILL there. `apps/smoke.sh` runs
  `arch_check` first. When the binary needs what the host lacks, it prints
  `run skipped: host lacks the target's ISA` and exits 0, after the contract
  has been resolved and its prepare and launch hooks run. The workflow raises a
  warning for it. Smoke tests on NCAR's CIRRUS runners, with the right CPUs,
  are a later option.
- **The factory** needed no change. Its contract already promises portable
  bases (nvhpc at `-tp=x86-64-v3`), run-time-dispatching OpenBLAS and FFTW,
  and the `AVX-512 required:` line.
- **Acceptance**, `casper-hpcg` on both node types, 2026-10-29
  (`runs/hpcg-casper-2026-10-29/`): every `run.meta` records the node type's
  `image_target`, the architecture check is `ok` for all six images, and
  `report_cpu_features` says each binary requires AVX-512.
- **Its GFLOPS are not comparable.** All six jobs were shared (`exclusive:
  false`, 8 ranks a node) and ran at once. The three Cascade Lake jobs landed
  on the same two nodes, crhtc38 and crhtc59. gcc14 had a socket to itself on
  both and reached 19.4. oneapi and nvhpc shared the other socket and reached
  14.7 and 10.7; nvhpc's third repeat rose to 12.4 when oneapi's job ended. On
  Genoa the order follows the most ranks one job put in one 8-core CCD: 5
  (gcc14, 16.9), 7 (oneapi, 15.5), 8 (nvhpc, 13.3). Each job's repeats agree
  within about 1%, so the spread is where each job landed, not noise, and the
  compiler is confounded with it.

### Phase 4.7, proposed: lay the repository out by concern

The full proposal, with line references and the move list, is in
`BenchRunnerPlanAddendum.md`. This is its summary.

**Why `ncar-hpc/` sits beside `sites/`.** History, not design. Upstream
created `containers/deploy/ncar-hpc/` as a folder of NCAR job scripts and
image recipes. Phases 0-2 grew the harness inside it, phase 3 added `bench/`
beside it, and phase 4 added `sites/` beside that. Each phase avoided renames
on purpose, and no phase owned the layout as a whole.

**Five concerns, not three.** The three tiers of §3 -- factory, site image
builder, runner -- plus **delivery** (turning an image into a pinned `.sif` at
the site, which is generic logic run in a site's environment) and **machine
descriptions**, which the builder, delivery and the runner all read. The
ownership rule of §3 gains one sentence: *a fact about a machine is stated once,
in the machine's description, and every other concern reads it.* The runner has
worked that way since phase 4; the build side does not yet.

**What the current layout gets wrong**, most consequential first:

1. **App recipes ride inside the base image.** `containers/devenv/Makefile`
   ships all of `scripts/` into every image the factory Dockerfile builds --
   the portable images and the Zen 3 prerequisites alike -- and
   `containers/apps/hpcg/Dockerfile` builds HPCG from that copy rather than
   from its own build context. A fix to HPCG's build script or extractor
   reaches an app image only after the base images are rebuilt. This is a
   working defect, not a naming problem.
2. **Machine-targeting facts are copied four times on the build side** --
   `derecho-images-ghcr.yaml`, `hpcg-smoketest-ghcr.yaml`, `libexec/Makefile`
   and the cluster files -- and one copy is already wrong about which images
   Casper's benchmarks use. App images from portable and Zen 3 bases share one
   tag, the collision §3 fixed for base images.
3. **The runner's libraries live under a site's name.** Nine of the fifteen
   scripts in `ncar-hpc/libexec/` mention no site, and the runner reaches them
   through `NCAR_HPC_ROOT` (52 references in code). A few site names are also
   written into site-neutral code, notably `NCAR_ROOT_OPENMPI` in the
   `host-openmpi` recipe.
4. **The runner reaches into the delivery directory** to learn a cluster's
   image set (`make echo-*`), uses the SIF `Makefile` as its test driver, and
   builds `.sif` files inside the source tree by default.
5. **The runner infers an image's MPI family from its file name**, and so
   which host MPI to inject, while a label written for the purpose goes unread.

**The target layout.** At the root: `apps/<app>/` for what the image builder
adds, `sif/` for delivery, `hpcrun/` for the runner (with `lib/`, `tests/` and
`templates/`), and `sites/` for machine descriptions, with each cluster's entry
points and legacy scripts under `sites/ncar/`. The runner is named for running
applications on HPC clusters, not for benchmarking, which is one kind of run
(§11, question 10); the `BENCH_` variable prefix stays, because app hooks
inside published images use it. `containers/` and `scripts/` are not
rearranged: they leave, as the factory, for `NCAR/hpc-dev-container-factory`
(`ImagePublishingPlan.md`). A contract lives beside the build script that
installs its binary, so HPCG's moves to `apps/hpcg/` and OSU's goes with the
factory, which builds OSU.

**The steps**, each ending with all 184 off-cluster checks passing:

| Step | What | Operator impact |
|---|---|---|
| **4.7a** | every move, the path edits the moves force, and `NCAR_HPC_ROOT` removed | once: move the `.sif` files to `sif/` (or set `BENCH_IMAGE_DIR`), and set `BENCH_ROOT` in any `~/.config` copy of a profile |
| **4.7b** | site names out of site-neutral code: `NCAR_HOST` fallbacks, a stale message, the label key | none |
| **4.7c** | cluster files state their image set and host-MPI root; `sitegen` writes `images.mk`; lands with the sub-cluster schema change | an experiment names an image set by a new key |

Then the sub-cluster half of 4.5, at the final paths, and then phase 5, which
absorbs `apps/`, the fix for item 1, build flags read from the machine
description, target-named app repositories, and label-based image identity.
Phase 4.6 still waits for an account.

**Decisions**, numbered after the four in §12. Answered 2026-09-29: 5, move
upstream's nine files (yes -- upstream is no longer a constraint); 6, OSU's
contract lives with the factory; 7, the directories are `apps/`, `sif/`,
`hpcrun/` and `sites/`. Open, with recommendations: 8, order (before
sub-clusters); 9, `NCAR_HPC_ROOT` removed with no fallback; 10, planning
documents to `docs/` (not now).

**What it leaves alone:** what a compute node reads, apart from path values;
the results format; every published image name and digest pin; and the
factory's files, which move separately and as a whole.

### Idle cores per node, as built (2026-12-16, branch `blas-blis`)

**Why.** The DGEMM ceiling of a Derecho CPU node (`derecho-dgemm`,
GpuNodesPlan.md) is set by its clock under load, 2.1-2.3 GHz with all 128
cores busy, and the next question was whether a node does more with some
cores idle. Every launcher's depth binding packs ranks from core 0, so 112
ranks leave the last 16 cores idle, all on the second socket; that is why
`allow_undersubscribed` is off by default, and why only divisors of 128 could
be spread with `cores_per_rank`.

**What.** A placement says `idle_cores_per_node: N`.
- **Held to the busy cores:** `ranks_per_node x cores_per_rank` must equal
  `cores_per_node - N`. Each socket's busy cores must divide by
  `cores_per_rank`, or a rank would cross sockets; the job must be exclusive.
  `validate` refuses the rest (`benchlib/experiment.py`, `idle_problem`).
- **Spread by the runner** (`lib/idle_cores.sh`), from the probed topology:
  over the sockets as evenly as the count divides, then over each socket's L3
  groups, the highest-numbered cores of a group first. 16 idle on Derecho is
  the last core of every CCD; 15 is 8 and 7.
- **Pinned by the launcher, not by mpiexec.** mpiexec binds nothing
  (`mpi_launch_flags ... listed`); the runner exports `HPCRUN_CPU_SETS`, one
  CPU list a local rank, and the generated launcher pins its own shell with
  `taskset` before `gpu_bind` and the exec. One mechanism for PALS, Open MPI
  and srun, the same place the GPU is chosen, and no launcher's list syntax
  to get wrong.
- **Recorded and checked:** the placement report's header and each result
  row carry `placement.idle_cores`; a new rule, `idle_unbalanced` (warn),
  fires when the sockets' busy cores differ by more than one, unless cores are
  oversubscribed, which `oversubscription` already reports.

---

## 11. Open questions

All four DECISIONs are answered — see §12. What remains open:

0. **What microarchitecture should the BASE images target?** §3 gives apps an
   override and gives results a place to record what was used, but says nothing
   about the default the base images are built at — because that is a policy
   question about who consumes them, not a technical one. Today it is `x86-64-v3`
   for nvhpc (added to stop `SIGILL`, not to go faster) and the compiler default —
   baseline `x86-64`, no AVX2 — for everyone else. Raising it to `x86-64-v3`
   across the board would suit both NCAR machines and cost portability to
   pre-Haswell hardware. Deliberately left open; the app-level override in §3 is
   what makes it *not urgent*.

   ~~A second, narrower thing to check: the nvhpc stage sets
   `CFLAGS="-fPIC ${MARCH_FLAGS}"` with no `-O`, and `AC_PROG_CC` only supplies
   its default `-g -O2` when `CFLAGS` is **unset**, so the autotools libraries in
   the nvhpc images may be built below `-O2`.~~ **Closed 2026-09-03: not a
   problem.** The NVIDIA compilers optimise by default, so an absent `-O` does
   not leave them unoptimised the way it would leave gcc at `-O0`. The concern
   was reasoning about autoconf's behaviour without the compiler's own default in
   view. `apptainer exec <img> h5cc -showconfig` would confirm it from the image
   for anyone who wants it in writing, but nothing depends on that.

1. **Repo boundary.** This plan keeps everything in one repo and makes the boundary visible
   through directories (`bench/`, `sites/`, `containers/apps/`), which is what
   `SeparationAnalysis.md` recommends. Does `bench/` belong under `containers/deploy/` at
   all? It is not a container and not a deployment. `benchmark/` at the repo root may be
   the more honest location, and a cleaner thing to move out later.

   **Answer, phase 4.7:** no, it does not belong there. It moves to the
   repository root as `hpcrun/` -- neither `bench/` nor `benchmark/`, because
   benchmarking is one kind of run (question 10) -- with `sites/` beside it and
   the runner's libraries inside it as `hpcrun/lib/`. See §10 and
   `BenchRunnerPlanAddendum.md`.
2. **Where do results live?** Per-job directories under `results/` are fine for one user.
   If these become a shared record, they need a naming convention that includes site, date,
   and harness git SHA — and a decision about whether they are committed, published as
   workflow artifacts, or pushed somewhere.
3. **GPU placement.** `report_placement` is CPU-only. Benchpark separates
   `affinity.mpi` from `affinity.cuda`/`affinity.rocm`, and `hello_jobstep`/`gpu_check`
   report per-rank GPU visibility. Casper and any GPU app will need this. Add it to the
   contract now as an optional field, or defer?
4. **Multi-node scaling.** `nodes` is currently a single value per job. Weak/strong scaling
   studies need it as a swept axis, which changes what "the same problem" means across
   cells — an app concern (`BENCH_SCALE`) as much as a runner one.
5. ~~**Does the HPCG OpenMP reduction patch survive phase 2?**~~ **Answered: kept, on its
   own merits rather than as a defence.** It was carried as insurance against an assertion
   later traced to an oneAPI 2026.0.0 codegen bug, which it did not in fact fix. But the
   change stands independently: replacing an unnamed `#pragma omp critical` with
   `reduction(+:...)` is semantically identical for a sum and removes a serialization point
   that every row of the local problem passes through during problem generation — roughly
   1.1M entries per rank at the 104³ default. Phase 1's measurements show setup is a real
   cost (19–23 s of an 83 s threaded cell), so this is not a hypothetical.

   Removing it would be a change with no evidence behind it and a six-image rebuild plus
   re-run to verify, so it stays. The build already fails loudly if upstream moves the code
   out from under the patch, which is the risk worth guarding. If anyone wants it settled:
   build one image with and without, and compare HPCG's own `Benchmark Time Summary` setup
   figures at 8 and 16 threads.

6. **Sub-clusters.** ~~Open.~~ **Folded into phase 4.5** (§10), because the
   level below a cluster and the level above it are the same edit: the schema,
   the generator and the vocabulary all change once. What follows is why it is
   needed; the plan for doing it is in that phase.

   A cluster is currently one `node:` block, and neither NCAR
   machine is one kind of node. Casper spans at least six core counts and four
   processor generations; Derecho's GPU partition differs from its CPU nodes.
   The shape of the answer looks clear — a `subclusters:` map whose entries
   override `node:` and `target_arch`, since nothing else varies within a site,
   plus an experiment key naming which one it wants — but two things are not
   known without the machine: which PBS resource attribute selects a node type
   there, and whether the right unit is the node type, the queue, or something
   else the scheduler exposes. Deferred until one Casper job has run, so that
   the abstraction is added on top of something verified rather than on top of
   another guess.

   This also decides where `target_arch` belongs. Casper's Cascade Lake nodes
   have AVX-512 and its Milan nodes do not, so a binary built for one cannot run
   on the other — the exact failure `arch_check` exists to catch, and a case
   where a single per-site value is not merely imprecise but wrong.

7. **What does the container cost?** The Derecho sweep of 2026-09-04 answers
   part of this for the first time, and the answer is not small. Wall time minus
   the app's own reported time is about **156 s at 128 ranks/node**, against 25 s
   at 16 and 21 s at 8 — and it is steady across all three repeats, so it is not
   the cold `.sif` read the runner already warns about. The launcher starts one
   `apptainer exec` per rank, so 2 nodes x 128 ranks is 256 container startups
   per run.

   Two things follow. First, it validates a design decision rather than
   undermining one: `bench/collect` ranks on the app's own figure of merit and
   not on wall time, and here those two would have chosen different winners —
   `pureMPI` has the best GFLOP/s and the worst wall time in the same table.
   Second, "what does running in a container cost" is arguably a question this
   whole project exists to answer, and the harness can now measure it: the same
   image run natively at the same geometry would isolate the startup cost from
   everything else.

   Whether it is worth *reducing* is a separate question — `apptainer instance`,
   or staging the `.sif` on node-local NVMe — and nothing needs it yet, since it
   does not touch the figure of merit.

9. **Hardware cores are not schedulable cores.** The whole-node Casper sweep was
   written, submitted and never ran. It asked for `ncpus=64`, because
   `probe_topology` reads `lscpu` and an EPYC 9554 has 64 physical cores; the
   documentation says two of them are reserved for the operating system, so PBS
   appears to advertise 62. A request no node can satisfy does not fail — it
   queues indefinitely, which is a worse failure than a rejection because
   nothing anywhere says why.

   The harness has no notion of this distinction. `node.cores` feeds two
   different things: the geometry check, which asks "is this a legal rank/thread
   product for the hardware", and the `select=` directive, which asks "what may
   I request". Those are the same number on Derecho and differ by two on
   Casper's Genoa nodes, and probably differ elsewhere.

   The fix belongs with sub-clusters, since it is a property of a node type: an
   entry needs its schedulable CPU count beside its hardware geometry, taken
   from `resources_available.ncpus` rather than from `lscpu`. `bench/validate`
   could then refuse a whole-node request that exceeds it, before the queue
   swallows it. Until then, Casper stays on partial-node plumbing checks, which
   is all that cluster has ever been used for.

10. **Kinds of run.** Raised 2026-09-29, and the reason the runner's directory
    becomes `hpcrun/` rather than `bench/` in phase 4.7. The same machinery
    could serve three kinds of run on a cluster: a **performance benchmark**
    (what it does today), **code validation** (did this build of the app give
    the right answer?), and a **production** application workflow. Each kind
    should be named what it is -- `bench` would not be reused to mean
    validation -- for example as `kind: benchmark | validation | production` in
    an experiment file.

    Most of what exists is already general: the app contract, experiments,
    cluster profiles, the launcher, provenance and the results record. What is
    specific to benchmarking is ranking on a figure of merit (`primary_fom`,
    `better:`, `collect --best`), repeats summarised by their median, the rule
    that a run with a failed placement never wins, and requesting whole nodes
    by default. Validation would add reference outputs and a pass/fail
    comparison with a tolerance -- a small extension of `success_criteria` and
    of the `valid=` line `extract` already prints. Production is the larger
    step: one long configuration rather than a sweep, restarts, and staging of
    inputs and outputs. Workflow managers for multi-step production runs
    already exist, so the runner would more likely hand work to one than become
    one; `profiles:` and `--profile` (§6) are where it would start.

    Not now. Two things are decided in the meantime: the directory name, which
    no longer says "benchmark", and the `BENCH_` variable prefix, which stays,
    because 23 of its uses are in app hooks installed inside published images
    and renaming it would break those images' contracts until they are
    rebuilt.

11. **Where the seam between base images and app images should lie.**
    Raised 2026-09-30. For now: **portable base images, and a tuned app
    layer**, which is what phase 5 built. Eventually: **base images made for
    clusters, and app images a subset of them.** This item is the study that
    gets from one to the other.

    *Why clusters.* Everything that decides whether an image suits a node is
    already a property of its sub-cluster or its cluster:

    | What an image must match | Where the description states it |
    |---|---|
    | the distro, close to the host's Linux | `images.os` (cluster) |
    | the microarchitecture | `node.target_arch` (sub-cluster); `images.target` (cluster, today) |
    | the compilers the host has modules for | `modules.compiler_map` (site) |
    | the MPI families the host can put in place of the container's | `mpi:` (cluster) |

    So each sub-cluster implies a **build key** -- distro, microarchitecture,
    compiler, MPI family -- and the base images to build are the distinct keys
    across every described sub-cluster. Many sub-clusters share a key; that is
    what naming targets after the microarchitecture already buys. App images
    are then, per key, the apps its clusters run.

    *The mismatch this removes.* Casper runs Derecho's `znver3` builds today. On
    `htc-genoa` (Zen 4) that forgoes AVX-512. On `htc-cascadelake` (Intel) it is
    also a correctness risk. `-march=znver3` allows AMD-only instructions --
    `CLZERO`, and on that Intel generation also `VAES`, `VPCLMULQDQ`, `SHA`,
    `RDPID`, `WBNOINVD`. The start-of-job check compares ISA levels only (the
    binary needs v3, the node offers v4), so it would not refuse such a binary.
    One gcc14 image has run cleanly there (job 6083942). That shows the
    compiler emitted none of them for that binary, and nothing more.

    *Three places the seam could lie.*
    1. **Portable base, tuned app layer** (today). Few base images. The base
       libraries are never tuned.
    2. **A base image per build key, app images a subset** (the direction).
       Everything is tuned for its target. The base-image count multiplies by
       the number of targets, and an nvhpc base is about 8 GB.
    3. **A split base.** The toolchain and MPI layers stay portable, and only
       the microarchitecture-sensitive libraries -- HDF5, NetCDF, PnetCDF,
       FFTW, HeFFTe -- are rebuilt per key. The factory's stage DAG already
       separates them (`<mpi> ▶ iolibs ▶ mpi-iolibs ▶ fftlibs`). This costs
       naming and CI complexity rather than registry space.

    *What decides it.*
    - Which base libraries each app actually links. HPCG and OSU link only MPI
      and the compiler runtime (`ImagePublishingPlan.md` §7), and the host's
      MPI replaces the container's at run time, so for them a tuned base
      changes nothing. WRF, MPAS or an FFT-heavy code would differ.
    - The measurement `ImagePublishingPlan.md` §7 already names: one such app,
      built with the same app flags on a portable base and on a tuned one.
    - CI minutes, registry space and runner disk per build key.
    - How the factory's `CONTRACT.md` states a tuned base: the tag gains the
      target, as app images already do (`ImagePublishingPlan.md` §2).
    - Whether the distro really varies by cluster. Derecho's host is SLE 15
      SP6, which leap 15 matches. Casper's should be read from
      `/etc/os-release` on a compute node, not assumed.

    *Two steps that do not wait for the study.*
    - A sub-cluster may carry its own `images.target`, overriding the
      cluster's, so Casper's two node types can get native app images
      (`znver4`, `cascadelake`). That is the per-sub-cluster build block the
      addendum's F2 sketched and phase 5 set aside, because both node types
      ran one set. **Scheduled 2026-10-13 as phase 5b**, with the factory
      switch: see "Per-sub-cluster app targets".
    - The start-of-job architecture check also scans for vendor-specific
      instructions, so a `znver3` binary on an Intel node is refused in one
      line rather than failing mid-run.

    *Who decides.* This project, in the new factory repository
    (`ImagePublishingPlan.md` §4, §7): base images are ours to design there.

    *Progress, 2026-10-05* (branch `seam-study`).

    - **Casper's distro is leap.** A one-CPU job on each htc node type
      (crhtc69, Genoa; crhtc53, Cascade Lake) read `openSUSE Leap 15.6`,
      kernel 6.4.0-150600, glibc 2.38, exactly the userspace the leap base
      images carry. Derecho's is SLE 15 SP6, built from the same sources. So
      for NCAR the distro does not vary by cluster, and a build key there is
      only microarchitecture x compiler x MPI.
    - **Build keys and their cost.** The clusters as described need 6 base
      images today: leap x {oneapi, gcc14, nvhpc} x {mpich, openmpi}, shared
      by Derecho and Casper. One per native target instead -- `znver3` for
      Derecho, `znver4` for `htc-genoa`, `cascadelake` for `htc-cascadelake`,
      with Casper's openmpi only -- is 6 + 3 + 3 = 12. Sizes from GHCR
      (compressed): oneapi 2.6 GB, gcc14 1.0 GB, nvhpc 8.1 GB. So the
      registry and every download go from about 23 GB to about 47 GB.
    - **Today a tuned base shares nothing with a portable one.** Layer by
      layer, `hpcdev-x86_64` and `hpcdev-derecho-x86_64` share only the 44 MB
      OS layer from Docker Hub. The 423 MB of OS packages and nvhpc's 3.7 GB
      compiler layer are stored twice, though their content cannot depend on
      the target, because each build is a separate, non-reproducible run. So
      option 2's cost is the full image per key. Option 3 would change that
      only if a tuned image is built FROM the published portable image's
      lower stages. The final stage's `chown` (`ImagePublishingPlan.md` §4,
      trim 1) duplicates every file into the top layer -- 3.8 GB of an nvhpc
      image -- so that trim comes first whichever seam wins.
    - **The base's FFTW is configured without SIMD.** `fftlibs` runs FFTW's
      `configure` with no `--enable-sse2`/`--enable-avx`/`--enable-avx2`/
      `--enable-avx512`, so its codelets are scalar on both bases. In the
      gcc14-openmpi images, `libfftw3.so` contains no AVX codelets in either
      base. It has 128 `%ymm` instructions in the tuned base, all from gcc's
      own vectorisation, and none in the portable one. FFTW
      chooses SIMD codelets at run time from CPUID, so enabling them is safe
      in a PORTABLE base. That is likely worth more than any `-march`, and
      it shows the study's real question is not portable versus tuned. Some
      libraries dispatch at run time and only need configuring well. Others
      -- HeFFTe's `stock` backend, the netCDF/HDF5 filters -- vectorise only
      for the target they were compiled for.
    - **The probe app.** `apps/heffte/` builds HeFFTe's `speed3d` benchmarks
      against the base's own libheffte and libfftw3. It does not build its own
      HeFFTe, so its time is spent in base libraries. The contract has a
      `fftw` and a `stock` backend, and `extract` reports `valid=false` when
      speed3d's max error exceeds its own tolerance. `build.sh` and
      `smoke.sh` pass under apptainer on the gcc14 tuned and portable bases,
      oneapi-mpich and nvhpc-openmpi. Derecho's `images.apps` gains
      `heffte`, so `derecho-heffte` is a set.
    - **Telling the two builds apart.** The portable-base builds must not take
      the regular tag. The app workflow gains a `tag_suffix` input
      (`apps/matrix.py --tag-suffix`), so they publish as
      `...-heffte-znver3-pbase`. `sif/Makefile` pulls an image outside every
      set with `EXTRA_APP_IMAGES=`.
    - **The measurement.** `hpcrun/experiments/derecho-seam.yaml` runs gcc14
      and oneapi mpich images, tuned and portable base, under both backends,
      at 512^3 on one node, 128 ranks. That is 8 one-node jobs.

    *Result, 2026-10-05: tuning the base made no difference.* `derecho-seam`
    ran on Derecho, one node, 128 ranks, 512^3 double-precision r2c, three
    repeats per cell. All on harness `ecf0cd5`; results in
    `/glade/derecho/scratch/kedziora/hpcrun-seam`.

    | gcc14, mpich | backend | time per FFT, median | tuned vs portable |
    |---|---|---|---|
    | tuned base | fftw  | 0.2076 s | |
    | portable base | fftw  | 0.2070 s | -0.3% |
    | tuned base | stock | 0.2187 s | |
    | portable base | stock | 0.2185 s | -0.1% |

    The tuned oneAPI image ran at 0.2082 s (fftw) and 0.2189 s (stock), the
    same as gcc14. Its portable twin was refused by the job's architecture
    check (below), so the oneAPI pair is unmeasured. Every run validated
    against speed3d's own tolerance.

    The code under test really does differ: the tuned base's `libheffte.so`
    has 5,718 AVX2 (`%ymm`) instructions and its `libfftw3.so` 641, the
    portable base's none. They change nothing, because the transform is not
    arithmetic-bound. 87 GFLOP/s over 128 cores is about 0.7 GFLOP/s a core,
    a small fraction of what a Zen 3 core computes. A distributed FFT spends
    its time packing, exchanging and streaming data.

    *What it means for the seam.*
    - **For this kind of code, a portable base costs nothing,** and
      per-cluster base images would double the registry (about 23 to 47 GB)
      for no measured gain. That supports the decision taken: portable base,
      tuned app layer.
    - **It does not close the question.** One app, one size, one node. A code
      with much more arithmetic per byte -- dense kernels, small FFTs that fit
      in cache -- could differ, and should be measured the same way before
      cluster-specific base images are built for it.
    - **The cheaper win is configuration, not tuning.** FFTW's SIMD codelets
      (`--enable-avx2`, `--enable-avx512`) are chosen at run time and so are
      safe in a portable base. Enabling them in the factory's `fftlibs` stage
      is the next measurement: the same `derecho-seam` pair, after a rebuild.

    *Found on the way: the architecture check refused a binary that runs.* The
    oneAPI portable-base `speed3d` holds one AVX-512 instruction, in
    `__svml_cos2_z0`: Intel's short-vector math library carries an AVX-512
    copy of each routine and picks one from CPUID at start-up, so that copy
    never runs on Derecho. `report_cpu_features` answers only "is any `%zmm`
    named", so `check_arch.sh` refused the job. It now asks which functions
    hold AVX-512 when the host lacks it, and lets a binary through when they
    are all Intel's run-time-dispatched routines (`__svml_*`, `__intel_*`,
    `_intel_fast_*`, `__libm_*`). AVX-512 anywhere else, or anywhere it
    cannot place, still refuses. Checked against both real oneAPI images
    under a no-AVX-512 host report, and by three new off-cluster checks.

    *The seam, stated as a design rule (2026-10-05).* The aim is a system that
    runs any HPC code a user chooses, so codes that gain from AVX-512 must be
    served without a base image per node type. The rule follows from what a
    library does at run time:

    | A library that... | Examples | Belongs in |
    |---|---|---|
    | picks its kernels from CPUID at run time | MKL/oneMKL, OpenBLAS `DYNAMIC_ARCH`, BLIS, FFTW with its SIMD codelets enabled, glibc's string functions | the **portable base** -- one build, fast on every node, AVX-512 only where it exists |
    | is fixed when compiled | HeFFTe's `stock` FFTs, most Fortran science libraries, the app's own code | the **app layer**, built for the target, whenever it is hot for that app |

    So the base stays portable but is built to dispatch wherever a library
    can, and an app image builds -- for its target -- both itself and any
    hot library that cannot dispatch. Tests 1 and 2 measure the first row on
    nodes with AVX-512.

    - *Test 1, FFTW's dispatched SIMD codelets.* `apps/heffte` now builds two
      more FFTWs beside the driver: up to AVX2, and up to AVX-512, both
      chosen at run time. Three binaries share the base's libheffte, picked
      by `HEFFTE_FFTW=base|avx2|avx512`. `casper-simd.yaml` runs them on
      either htc node type, and `derecho-simd.yaml` on Zen 3, where the
      avx512 build must fall back to AVX2 and match the avx2 one.
    - *Test 2, BLAS3 and BLAS2.* `apps/blas` is a DGEMM and DGEMV probe on
      OpenBLAS 0.3.30 built `DYNAMIC_ARCH`. It checks its answers, and
      reports the kernel set that actually ran. `OPENBLAS_CORETYPE` forces
      AVX2 (Haswell, Zen) or AVX-512 (SkylakeX) kernels on the same node.
      `casper-blas.yaml` and `derecho-blas.yaml` run it. The expectation to
      test is that DGEMM gains from AVX-512, more on Intel than on Zen 4,
      which runs AVX-512 as two 256-bit halves, and that DGEMV, which is
      bound by memory bandwidth, gains little.
    - Both libraries are built with the system gcc and no `-march`, whatever
      the image's compiler: the dispatching library is the portable
      artefact. OpenBLAS also needs the system gfortran named, because it
      probes FC even with `NOFORTRAN=1`, and the image's nvfortran or ifx
      rejects the flags it tries.

    *First results, tests 1 and 2 (run 2026-10-05 to 10-12; results in
    `hpcrun-avx512/` in the checkout).* Medians of three repeats; harness on
    `seam-study`. Casper rows are on shared nodes, each job on a different
    node, so differences under about 5% are noise.

    | Test | Node | Kernels | Result (median) |
    |---|---|---|---|
    | FFT, 512^3, 128 ranks | Derecho, Zen 3 | base FFTW (scalar) / AVX2 / AVX-512 build | 0.2082 / 0.2088 / 0.2085 s |
    | FFT, 256^3, 16 ranks | Casper Genoa, Zen 4 | base / AVX2 / AVX-512 | 0.0355 / 0.0344 / 0.0345 s |
    | DGEMM, per rank, all ranks busy | Derecho, Zen 3 | auto (Zen) / Haswell / Zen | 27.4 / 27.6 / 27.4 GFLOP/s |
    | DGEMM | Casper Genoa | auto (Cooperlake) / Haswell (AVX2) / SkylakeX (AVX-512) | 55.8 / 50.9 / 55.8 GFLOP/s |
    | DGEMM | Casper Cascade Lake | SkylakeX (AVX-512) | 84.6 GFLOP/s; AVX2 run lost, see below |
    | DGEMV, per rank | Derecho | all three | 2.37 GB/s |
    | DGEMV | Casper Genoa | auto / Haswell / SkylakeX | 11.3 / 11.5 / 15.4 GB/s |

    What it shows so far:
    - **Run-time dispatch works, and is safe.** On an AVX-512 host, the
      avx512 FFTW's planner chose AVX-512 codelets (`fftw_print_plan` under
      `FFTW_ESTIMATE`). On Derecho the same library fell back to AVX2 and
      ran exactly as fast as the AVX2 build. OpenBLAS picked Zen kernels on
      Derecho and Cooperlake (AVX-512) on Genoa unaided, matching the best
      forced choice each time. Every run validated.
    - **For the distributed FFT, SIMD of any width is worth at most a few
      percent** -- 3% on Genoa, inside the noise; nothing on Derecho. It is
      bound by data movement, as `derecho-seam` found.
    - **For DGEMM, AVX-512 is worth about 10% on Zen 4**, which executes
      AVX-512 as two 256-bit halves. On Cascade Lake, AVX-512 DGEMM ran at
      84.6 GFLOP/s a core, the highest per-core figure measured. The AVX2
      run that would say how much of that is AVX-512 was lost.
    - **DGEMV on Genoa ran 34% faster with AVX-512 kernels.** That is not
      what a bandwidth-bound kernel should do. The three jobs ran on three
      different shared nodes. Treat it as unexplained until a repeat on one
      node confirms it.

    *Lost runs, and the fix.* Five of six Cascade Lake jobs failed before
    running. Open MPI refused to map 16 ranks x 2 CPUs ("bound to CPUs in
    more than one package"): on the two-socket node, PBS's 32 CPUs left
    some rank's pair straddling the sockets. The 16 x 2 placement was meant
    to stop two ranks sharing a core. The Genoa placement reports show it
    was unnecessary: PBS hands a shared job distinct physical cores, never
    SMT siblings. Both Casper experiments now use 16 x 1, with five repeats.

    *Still needed.*
    - Rerun both Casper experiments on Cascade Lake, for the AVX2 against
      AVX-512 DGEMM figure and the FFT row. Rerun on Genoa too, at 16 x 1,
      so the two node types compare like for like.
    - A way to compare kernel sets on the SAME node. An experiment's
      `apps:` axis cannot vary inside a job, so each kernel set lands on its
      own shared node, and node-to-node noise is as large as some of the
      effects. **Built, 2026-10-12: the `variants:` axis** (below).

    *The `variants:` axis.* An experiment may list `variants: [{name, env:
    {NAME: value}}]`, crossed like any axis and -- unlike `apps:` -- allowed
    in `per_job`, so one job runs every variant on one node.
    - `submit` writes each cell's variant name and settings into `job.env`,
      one `NAME=value` per line, so a value may hold spaces.
    - `runner.sh` exports a cell's settings for that cell alone and unsets
      the previous cell's, as it already does for the OMP settings.
    - Every row records `variant.name` and `variant.env`, and `collect`
      groups and labels cells by variant. Rows from experiments without
      variants are unchanged.
    - Settings the harness or the placement own (`HPCRUN_*`,
      `OMP_NUM_THREADS`, `OMP_PROC_BIND`, `OMP_PLACES`) are refused.
    - It also fixed a latent bug: with `placements` or `omp_variants`
      crossed but kept out of `per_job`, every job ran the axis's first
      entry. A cell now takes a job-level axis from its job.
    - The four seam experiments now run their kernel sets as variants: one
      job each, three cells on one node.

    *Results on one node, Casper, 2026-10-12.* Each experiment is one job
    with three cells on one node, five repeats per cell, 16 ranks x 1, on
    harness `570da48`. Results are in
    `/glade/derecho/scratch/kedziora/hpcrun-avx512/{genoa-2,cascadelake-2}`.

    | Node | DGEMM, GFLOP/s a core: AVX2 / AVX-512 / auto | AVX-512 gain | DGEMV, GB/s a core: AVX2 / AVX-512 |
    |---|---|---|---|
    | `htc-genoa`, Zen 4 (crhtc69) | 50.5 / 55.4 / 55.3 | **+10%** | 8.70 / 8.79 |
    | `htc-cascadelake` (crhtc53) | 37.9 / 65.9 / 65.8 | **+74%** | 7.04 / 7.10 |

    | Node | FFT 256^3, s per transform: base FFTW / AVX2 / AVX-512 build |
    |---|---|
    | `htc-genoa` | 0.0487 / 0.0500 / 0.0491 |
    | `htc-cascadelake` | 0.0761 / 0.0757 / 0.0761 |

    - **Arithmetic-bound code gains from AVX-512, a lot on Intel.** DGEMM
      runs 1.74x faster on Cascade Lake, and 1.10x on Zen 4, which executes
      AVX-512 as two 256-bit halves.
    - **A portable library delivers it.** OpenBLAS left to choose (`auto`)
      picked SkylakeX on Cascade Lake and Cooperlake on Genoa, matching the
      best forced kernel set to within 0.2%. On Derecho the same library
      picks Zen.
    - **Bandwidth-bound code does not gain.** DGEMV improved 1% on both
      node types. The first run's 34% DGEMV difference on Genoa came from
      three different nodes, and on one node it is gone. That is the
      `variants:` axis earning its place.
    - **The distributed FFT does not gain either.** No SIMD build, of any
      width, is faster than the scalar base on either node type; the spread
      between the three is within the spread of their repeats.
    - One run of 45 -- Genoa, AVX-512 FFTW, repeat 4 -- exited 139
      (segmentation fault) after printing its complete, valid result, so
      during shutdown. It did not recur in the other four repeats or on
      Cascade Lake. `collect` excludes it. Watch for it.

    *What this means for the design.* A system that runs any code can reach
    AVX-512 where it pays without a base image per node type, if the base
    carries libraries that choose their kernels at run time: a
    `DYNAMIC_ARCH` OpenBLAS (or MKL), and FFTW built with its SIMD codelets.
    Today's base images carry no BLAS at all, and an FFTW with no SIMD.
    Both are factory changes, to make in the new factory. What dispatch
    cannot reach is an app's OWN arithmetic-bound loops. For those the
    per-sub-cluster `images.target` step (phase 5b) is the remaining piece: an
    app built `-march=cascadelake` for Casper's Intel nodes, from the same
    portable base.

    `collect` now prints a text metric -- the kernel set that ran, the
    backend -- when every repeat agrees, rather than `-`.

    *Derecho, one node (dec0902, dec2442), same harness.* DGEMM runs at 27.4
    GFLOP/s a core under every kernel set: auto (Zen), Haswell and Zen all
    match. DGEMV runs at 2.37 GB/s a core with all 128 cores streaming. The
    FFT takes 0.2079 / 0.2086 / 0.2087 s with the base / AVX2 / AVX-512
    FFTW. The AVX-512 build fell back to AVX2 here and ran exactly as fast,
    which is the safety the design needs.

    *MKL against OpenBLAS, from the host (2026-10-12).* A second way to get a
    tuned library into a portable image: use the site's own, as the runner
    already does for MPI. `casper-blas` gains two variants. Each preloads
    Casper's oneMKL (the `mkl/2025.2.0` module's `libmkl_rt.so.2`, under the
    already bound `/glade`) through `APPTAINERENV_LD_PRELOAD`, which sets
    `LD_PRELOAD` inside the container only:
    - `mkl-auto`: MKL's own choice;
    - `mkl-avx2`: held to AVX2 by `MKL_ENABLE_INSTRUCTIONS=AVX2`.

    MKL's CBLAS then answers the probe's calls. The probe no longer assumes
    which library ran. It asks the dynamic linker which file defines
    `cblas_dgemm`, and reports `blas_lib`. For MKL it also reports its
    version, its CNR branch, and the per-ISA kernel library it loaded, read
    from `/proc/self/maps`: `avx512`, `avx2`, ... or `def`, the generic one.
    On an AMD Zen 5 login node, MKL 2025.2 loaded `def` even when told
    `MKL_ENABLE_INSTRUCTIONS=AVX512`, and reported its branch as `AUTO`. One
    rank there ran DGEMM at 59 GFLOP/s under MKL against 109 under
    OpenBLAS: a hint, to be measured properly on Genoa and Cascade Lake. If
    it holds, a portable base for AMD and Intel machines should carry a
    dispatching OpenBLAS rather than rely on MKL. The `variants:` env is
    enough to measure that now; a declared "host math library" in the
    cluster description, beside the host-MPI recipe, would be the lasting
    form.

    *MKL against OpenBLAS: results, 2026-10-12.* `casper-blas`, five
    variants on one node, five repeats, harness `fde3bd7`, `blas` image
    `sha256:8d6aa07d...`. Results are in `hpcrun-avx512/{genoa-mkl,cascadelake-mkl}`.
    Medians, per core, all 16 ranks busy:

    | Node | Library and code path | DGEMM GFLOP/s | DGEMV GB/s |
    |---|---|---|---|
    | Cascade Lake (crhtc53) | OpenBLAS auto: SkylakeX (AVX-512) | **65.9** | 7.10 |
    | | OpenBLAS forced Haswell (AVX2) | 37.9 | 7.11 |
    | | MKL auto: `avx512` kernels, branch AVX512_E1 | 64.6 | 7.22 |
    | | MKL capped at AVX2: `avx2` kernels | 37.9 | 7.25 |
    | Genoa (crhtc85) | OpenBLAS auto: Cooperlake (AVX-512) | **55.4** | 8.83 |
    | | OpenBLAS forced Haswell (AVX2) | 50.8 | 8.75 |
    | | MKL auto: `def` kernels, branch AUTO | 51.8 | **9.88** |
    | | MKL capped at AVX2: `def` kernels | 51.7 | 9.89 |

    - **On Intel, the two libraries are level.** MKL chose its AVX-512
      kernels and came within 2% of OpenBLAS at DGEMM. Capped at AVX2, they
      match exactly, and AVX-512 is worth 1.7x to both.
    - **On AMD, MKL does not use AVX-512.** It loads its generic `def`
      kernels whatever it is allowed, and runs DGEMM at AVX2-class speed. That
      is 2% above OpenBLAS held to AVX2, and 7% below OpenBLAS left to choose.
    - **MKL streams better on Genoa:** DGEMV runs 12% faster. That is the one
      place MKL wins, and the measurement on one node makes it credible.
    - **For the design:** a `DYNAMIC_ARCH` OpenBLAS in the portable base is
      the right default. It matches MKL on Intel and gets AVX-512 on AMD where
      MKL does not. The site's own MKL stays reachable per experiment by
      preload, with nothing in the image, for codes that want it. This test
      covered BLAS1-3 kernels only, not LAPACK, MKL's FFTs or its vector math,
      which would need their own probes.

    One run of 25 -- Genoa, `mkl-auto`, repeat 1 -- exited 139 after printing
    a complete, valid result. It is the second such shutdown crash, and
    both were on Genoa (crhtc72 before, crhtc85 now) under the host Open
    MPI. Two in about 70 Genoa runs is a pattern worth chasing separately:
    a core file, or the host MPI's finalize under UCX.

    *Host libraries, declared (2026-10-12, branch `host-libraries`).* The
    lasting form of the MKL preload. A cluster file may declare
    `host_libraries:`, by name, each with the files to preload and the
    env to set. Derecho and Casper both declare `mkl`: their own
    `mkl/2025.2.0` installs, with `MKL_THREADING_LAYER: SEQUENTIAL`. A
    variant names one with `host_library: mkl`, so an experiment names the
    library and never a path, and `casper-blas` and `derecho-blas` use the
    same name. Moving the path into the cluster file is what makes that
    possible.
    - `sitegen` emits `HPCRUN_HOST_LIBRARIES` and two lookups,
      `bench_site_host_library_preload` and `_env`, into `cluster.sh`.
    - `validate` refuses a library the cluster does not declare, or a
      variant that also sets a preload in its own env.
    - The runner resolves every cell's library before the first cell runs,
      and refuses the job if a file is missing. A missing `LD_PRELOAD` is
      only a warning to the dynamic linker, so the cell would quietly run
      the image's own library.
    - For a cell, the runner exports the preload under the runtime's
      inside-the-container name (`APPTAINERENV_LD_PRELOAD`), so `mpiexec`
      and the runtime itself never load it. Then it sets the library's env,
      then the variant's, so an experiment can override the cluster.
    - Rows record `variant.host_library` and the resolved preload path.

    Checked in a real job on 2026-10-12: `casper-blas` on Genoa, harness
    `7b678bb`, results in `hpcrun-avx512/genoa-hostlib`. The runner
    resolved `mkl` before the first cell. Both MKL cells recorded
    `blas_lib=mkl`, `mkl_kernels=def`, the library's name and its resolved
    path. MKL ran at 50.8 GFLOP/s against OpenBLAS's 55.2, the same picture
    as the hand-written preload.

---

## 12. Decision log

Answered 2026-08-19.

| # | Question | Answer |
|---|---|---|
| 1 | Thin runner, or adopt ReFrame up front? | **Thin runner**, built on the container infrastructure we already have, borrowing Ramble/ReFrame vocabulary. Correspondence table in §2; revisit at ≥2 sites × ≥3 apps. |
| 2 | App contract in the image or on the host? | **In the image**, `BENCH_APP_DIR` as the development override. The app image is genuinely another build layer, so the contract travels with the content — see the layers discussion in §3. |
| 3 | YAML, or JSON-only stdlib? | **YAML.** Human readability is a requirement. JSON remains the fallback if PyYAML is missing. A future local-LLM agent reinforces this choice and adds schema + `validate` at phase 3; it does not argue for a different architecture. |
| 4 | Replace `matrix-smoketest-applications.yaml`? | **Yes, replace it**, with benkirk's consent. Phase 5 deletes it after enumerating its coverage. |

Decisions 5-10 come from phase 4.7. Decisions 5-7 were **answered on
2026-09-29** (upstream no longer a constraint; OSU's contract with the factory;
`hpcrun/`); 8-10 are **open**. All six are in `BenchRunnerPlanAddendum.md` §10.
Who builds the base images was decided the same day: option D of
`ImagePublishingPlan.md`.

Two findings surfaced while answering these, both folded into the phases above:

- The SIF-to-image **provenance gap** (§3): today's Deffiles bootstrap from a mutable
  `-latest` tag and record no digest, so `image.digest` in §7 is unfillable until phase 1
  stamps it into `%labels`.
- **`sweep.per_job` has no equivalent** in either Ramble or ReFrame (§2), so it is a real
  cost to weigh at the phase-6 decision rather than a free abstraction.

---

## Sources

- [Ramble](https://github.com/GoogleCloudPlatform/ramble) ·
  [docs](https://ramble.readthedocs.io/en/latest/) ·
  [SC'23 paper](https://dl.acm.org/doi/fullHtml/10.1145/3624062.3624132)
- [Benchpark](https://github.com/LLNL/benchpark) ·
  [modifiers](https://software.llnl.gov/benchpark/modifiers.html) ·
  [adding an experiment](https://software.llnl.gov/benchpark/add-an-experiment.html)
- [JUBE](https://github.com/FZJ-JSC/JUBE) ·
  [docs](https://apps.fz-juelich.de/jsc/jube/docu/index.html)
- [ReFrame](https://github.com/reframe-hpc/reframe) ·
  [docs](https://reframe-hpc.readthedocs.io/)
- [xthi (ARCHER2)](https://github.com/ARCHER2-HPC/xthi) ·
  [hello_jobstep](https://github.com/PawseySC/hello_jobstep) ·
  [NERSC process and thread affinity](https://docs.nersc.gov/jobs/affinity/) ·
  [LUMI binding training](https://lumi-supercomputer.github.io/LUMI-training-materials/2day-20240502/07_Binding/)
- [Caliper](https://github.com/LLNL/Caliper) · [Thicket](https://github.com/LLNL/thicket)
