#!/bin/bash
#-------------------------------------------------------------------------------
# runner.sh -- the sweep, with no cluster and no application in it.
#
# Sourced by nothing; RUN, either by a generated job script (hpcrun/submit) or
# by the hand-qsub entry point (sites/ncar/derecho/App_benchmarker_derecho.pbs).
# Both do
# the same three things first -- source the cluster profile, bring up the modules,
# hand over -- so both get the same sweep.
#
# WHAT IT EXPECTS TO ALREADY BE TRUE
#
#   the cluster profile is sourced    HPCRUN_ROOT, HPCRUN_IMAGE_DIR,
#                                     HPCRUN_RESULTS_ROOT, HPCRUN_SITE and
#                                     HPCRUN_CLUSTER are set
#   the module environment is up      bench_site_modules has run
#
# WHERE THE SWEEP COMES FROM
#
#   $HPCRUN_JOB_ENV, or $RESULTS_DIR/job.env    the expanded configuration
#                                              hpcrun/submit wrote
#   nothing                                    a default three-cell sweep,
#                                              DERIVED from the probed topology
#
# The job never parses YAML.  job.env is flat `KEY='value'` lines because the
# expansion happened on the host, where there is a Python and a schema; here
# there is bash, and the only sane thing for bash to read is what it can source.
#
# THE CELLS
#
#   HPCRUN_CELL_COUNT                   how many
#   HPCRUN_CELL_<i>_NAME                the label its artifacts are named with
#   HPCRUN_CELL_<i>_RANKS_PER_NODE      the decomposition
#   HPCRUN_CELL_<i>_THREADS
#   HPCRUN_CELL_<i>_OMP                 the OMP variant's name
#   HPCRUN_CELL_<i>_OMP_PROC_BIND       and its settings
#   HPCRUN_CELL_<i>_OMP_PLACES
#   HPCRUN_CELL_<i>_VARIANT             the variant's name (experiment `variants:`)
#   HPCRUN_CELL_<i>_ENV_COUNT           how many NAME=value settings it has
#   HPCRUN_CELL_<i>_ENV_<j>             each one, exported for this cell only
#   HPCRUN_CELL_<i>_HOST_LIBRARY        a host library to preload, by name
#
# A cell states only what it ASKS for.  What it should GET -- L3, NUMA and
# socket footprint, threads per core -- follows from the topology probed at the
# top of this job, so there is no expectation field for the checker to assert
# against.  That is what makes the verdict derived rather than declared, and it
# is why adding a cell needs no matching edit anywhere else.
#
# WHAT IT LEAVES BEHIND
#
# RESULTS_DIR is self-contained: reading it never requires this script, the
# experiment file, the job log, or knowing what was submitted.
#
#     results.jsonl            one JSON object per measured run
#     run.meta                 the job-level `# key value` header
#     job.env / job.json       what this job was asked to do (generated jobs)
#     topology.json            the node topology this job probed
#     labels.txt               the image's labels (commit, base, target, march);
#                              absent for an image with none
#     app.yaml                 the image's app contract, with built_with_march,
#                              built_with_flags and any built_findings
#     modules.txt env.txt      the environment the run actually had
#     launcher.sh              the generated Apptainer launcher, verbatim
#     ldd_*_host.txt           linkage through the launcher, after the host
#                              libraries displace the container's
#     placement_<cell>.out     report_placement output, provenance header first
#     gpu_bind_<cell>.txt      on a GPU node type: each rank's GPU and NUMA domain
#     gpus_<cell>.out          and report_gpus from inside the container
#     run_<cell>[_r<n>]/       the app's own cwd: inputs, app.out, metrics.kv
#
# Stdout carries only the narrative: each cell's geometry and placement verdict,
# its figure of merit, and anything that aborted it.  HPCRUN_VERBOSE=1 also echoes
# the captured files as they are written -- for bringing up a new site or a new
# app, where you are watching the job rather than reading it afterwards.  It
# changes what is displayed, never what is recorded.
#-------------------------------------------------------------------------------

#-------------------------------------------------------------------------------
# 1. The cluster profile must already be sourced.  This script does not look for
#    one: which profile is in force is a decision that belongs to whoever
#    submitted the job, and a runner that quietly found a different one would
#    produce results in a directory nobody is watching.
#-------------------------------------------------------------------------------
[ -n "${HPCRUN_CLUSTER:-}" ] && [ -x "${HPCRUN_ROOT:-}/runner.sh" ] || {
    echo "runner.sh: no cluster profile has been sourced." >&2
    echo "  HPCRUN_CLUSTER=${HPCRUN_CLUSTER:-<unset>}  HPCRUN_ROOT=${HPCRUN_ROOT:-<unset>}" >&2
    echo "  Run this through a generated job script (hpcrun/submit) or through a" >&2
    echo "  cluster's own entry point under sites/<site>/<cluster>/; both source the" >&2
    echo "  cluster profile, sites/<site>/<cluster>/cluster.sh, first.  It is not" >&2
    echo "  meant to be qsub'd directly." >&2
    exit 1
}

# The profile again, because its FUNCTIONS did not survive getting here.
#
# job.tmpl and the hand-qsub script both source the profile and then `exec` this
# script.  Exported VARIABLES cross an exec; shell FUNCTIONS do not.  So
# HPCRUN_ROOT arrives and bench_site_mpi_overlay does not, and the first thing
# to notice is make_apptainer_launcher.sh refusing to load with "no cluster
# profile has been sourced" -- after the queue wait, in a job that had already printed
# its node list.  That is what the first Casper submission hit.
#
# Re-sourcing rather than `export -f` in the generated block: exported functions
# travel as environment entries with mangled names, are not portable across
# shells, and would make the profile's contents depend on how a job was started.
# Sourcing the file again is idempotent -- every assignment in it honours a value
# already set -- and it costs one read of a small file.
#
# Which file: HPCRUN_SITE_CONF when the caller exported it, which both entry
# points now do, so the job is driven by the same profile it was submitted with.
# Otherwise derived from the two variables that DID survive, which keeps
# runner.sh runnable by hand for debugging.
if ! command -v bench_site_mpi_overlay >/dev/null 2>&1; then
    _conf="${HPCRUN_SITE_CONF:-}"
    [ -n "${_conf}" ] || _conf="$(echo "${HPCRUN_ROOT}"/../sites/*/"${HPCRUN_CLUSTER:-}"/cluster.sh)"
    if [ -f "${_conf}" ]; then
        . "${_conf}" || { echo "runner.sh: cannot source ${_conf}" >&2; exit 1; }
    fi
    command -v bench_site_mpi_overlay >/dev/null 2>&1 || {
        echo "runner.sh: the cluster profile defines no bench_site_* functions." >&2
        echo "  tried: ${_conf}" >&2
        echo "  That block is generated -- run: hpcrun/sitegen ${HPCRUN_CLUSTER:-<cluster>} --write" >&2
        exit 1
    }
fi

# A cluster of several node types describes the one HPCRUN_SUBCLUSTER names,
# and an unknown name leaves the profile with no node at all.  Said here, by
# name, rather than as a topology fallback of one core three steps later.
if [ -n "${HPCRUN_SUBCLUSTERS:-}" ] && [ -z "${HPCRUN_CORES_PER_NODE:-}" ]; then
    echo "runner.sh: cluster ${HPCRUN_CLUSTER} has no sub-cluster '${HPCRUN_SUBCLUSTER:-}'." >&2
    echo "  its sub-clusters: ${HPCRUN_SUBCLUSTERS}" >&2
    exit 1
fi

#-------------------------------------------------------------------------------
# 2. This job's expanded configuration.
#-------------------------------------------------------------------------------
job_env="${HPCRUN_JOB_ENV:-}"
[ -n "${job_env}" ] || [ -z "${RESULTS_DIR:-}" ] || job_env="${RESULTS_DIR}/job.env"
if [ -n "${job_env}" ] && [ -f "${job_env}" ]; then
    . "${job_env}" || { echo "cannot source ${job_env}" >&2; exit 1; }
fi

APP="${APP:-}"
APP_ARGS="${APP_ARGS:-}"
HPCRUN_SCALE="${HPCRUN_SCALE:-node}"
HPCRUN_TARGET_SECONDS="${HPCRUN_TARGET_SECONDS:-60}"
HPCRUN_REPEATS="${HPCRUN_REPEATS:-1}"
RESULTS_DIR="${RESULTS_DIR:-${HPCRUN_RESULTS_ROOT}}"

# The nodefile is the authority on what the scheduler actually gave us, which is
# not necessarily what was asked for.
if [ -n "${PBS_NODEFILE:-}" ] && [ -f "${PBS_NODEFILE}" ]; then
    NNODES="$(sort -u "${PBS_NODEFILE}" | wc -l | tr -d '[:space:]')"
    nodes_list="$(sort -u "${PBS_NODEFILE}" | tr '\n' ' ' | sed 's/ *$//')"
else
    NNODES="${HPCRUN_NODES:-1}"
    nodes_list="$(hostname -s 2>/dev/null)"
fi

echo
[ -n "${APP}" ] || echo "app       <none: placement verification only>"
echo "nodes     ${NNODES}  (${nodes_list//.hpc.ucar.edu/})"
echo "results   ${RESULTS_DIR}"
[ -n "${HPCRUN_EXPERIMENT:-}" ] && \
    echo "job       ${HPCRUN_EXPERIMENT} / ${HPCRUN_JOB_KEY:-?}${HPCRUN_PROFILE:+ (profile ${HPCRUN_PROFILE})}"

# Create the output directory before generating helper scripts: the launcher
# lives there too, and this script later cd's into it.
mkdir -p "${RESULTS_DIR}" \
    || { echo "cannot create RESULTS_DIR=${RESULTS_DIR}"; exit 1; }

#-------------------------------------------------------------------------------
# 3. Libraries, all up front, before anything calls into them.
#
#   make_apptainer_launcher.sh  the host-MPI launcher and the mpiexec dialects
#   check_placement.sh          placement_summary / _verdict / _rules_fired
#   check_arch.sh               arch_check: the app binary against this CPU
#   results.sh                  the results.jsonl record; pulls in provenance.sh
#                               for emit_provenance, capture_run_context, the
#                               sub-second clock and the HPCRUN_VERBOSE helpers
#   app_contract.sh             app.yaml + the prepare/launch/extract hooks
#   gpu_bind.sh                 gpu_bind_summary: what GPU each rank got
#   idle_cores.sh               idle_core_sets: a placement's idle cores, spread
#-------------------------------------------------------------------------------
for lib in make_apptainer_launcher.sh check_placement.sh check_arch.sh results.sh app_contract.sh gpu_bind.sh idle_cores.sh; do
    . "${HPCRUN_ROOT}/lib/${lib}" \
        || { echo "cannot source ${HPCRUN_ROOT}/lib/${lib}" >&2; exit 1; }
done

# leap because openSUSE Leap 15 is built from the same SLE 15 SP6 sources as
# Derecho's host OS; oneapi because intel is the site default compiler family.
export container_img="${container_img:-${HPCRUN_IMAGE_DIR}/leap-oneapi-mpich.sif}"

comp_family="$(_launcher_sniff_compiler "${container_img}")"
mpi_family="${container_mpi:-$(_launcher_sniff_family "${container_img}")}"
img_tag="$(basename "${container_img}" .sif)"
img_os="$(_launcher_label "${container_img}" hpcdev.os)"
[ -n "${img_os}" ] || img_os="${img_tag%%-*}"
# The microarchitecture an app image was built for, from its label; empty for a
# portable image or one built before the labels existed.
img_target="$(_launcher_label "${container_img}" hpcdev.target)"
echo "image     ${img_tag}.sif  (os=${img_os} compiler=${comp_family} mpi=${mpi_family})"
load_host_modules "${comp_family}" "${mpi_family}" || exit 1

launcher="${RESULTS_DIR}/apptainer-launch-${HPCRUN_CLUSTER}-${mpi_family}.sh"
make_apptainer_launcher "${launcher}" "${container_img}" "${mpi_family}" || exit 1

# Host software the app requires, which the launcher bound: name, version and
# the directory it came from, for run.meta.  With it, the image digest no longer
# says everything that ran, so the binary's sha256 is recorded below too.
host_software=""
for _hs in ${LAUNCHER_HOST_SOFTWARE:-}; do
    _ver="$(bench_site_host_software_version "${_hs%%=*}" 2>/dev/null)"
    host_software="${host_software:+${host_software}; }${_hs%%=*} ${_ver:-unversioned} ${_hs#*=}"
    echo "host sw   ${_hs%%=*} ${_ver:-unversioned}: ${_hs#*=}"
done
[ "${HPCRUN_REQUIRES_GPU_AWARE_MPI:-false}" = true ] && \
    echo "gpu mpi   the app passes device buffers to MPI (requires.gpu_aware_mpi)"

REPORT_EXE="${REPORT_EXE:-/container/bin/report_placement}"

cd "${RESULTS_DIR}" || { echo "cannot use RESULTS_DIR=${RESULTS_DIR}"; exit 1; }

#-------------------------------------------------------------------------------
# 4. Topology.  Every threshold the placement rules use -- threads per core, the
#    minimum L3 / NUMA / socket groups a rank of N cores can occupy -- is derived
#    from this file, and the checker picks it up from the directory each report
#    lives in.  It is also the only record of what the run actually ran on.
#-------------------------------------------------------------------------------
probe_topology "${RESULTS_DIR}/topology.json" \
    || echo "topology probe failed; falling back to the cluster profile's node geometry"
# Explicitly, here, rather than as a side effect of the first placement check.
# check_placement.sh calls load_topology itself when it reads a report, so the
# TOPO_* variables used to appear only once the first cell had run -- and
# app_export_geometry, which hands an app its cache and NUMA geometry, is
# downstream of that.  Loading it up front removes the ordering dependency.
load_topology "${RESULTS_DIR}/topology.json"
[ "${TOPO_CORES_PER_NODE:-0}" -ge 1 ] 2>/dev/null || TOPO_CORES_PER_NODE=1
[ "${TOPO_SMT:-0}" -ge 1 ]            2>/dev/null || TOPO_SMT=1
vshow "${RESULTS_DIR}/topology.json" "node topology"
echo "topology  $(topology_line)"

capture_run_context "${RESULTS_DIR}" "${launcher}"

# Full linkage on disk; one line on stdout.  `_host` because this is the linkage
# seen THROUGH the launcher, after the host libraries displace the container's.
# If libmpi still resolves inside /container, every rank singleton-initialises
# and the job is N serial programs that look like a running job.
#
# The MPI library itself, `libmpi.so.N => path`: not any line naming libmpi.
# On a GPU node a preloaded libmpi_gtl_cuda.so.0 is listed first, from the
# host, and would pass this check whichever libmpi.so.12 had loaded.
${launcher} ldd "${REPORT_EXE}" > ldd_report_placement_host.txt 2>&1
host_mpi="$(grep -E 'libmpi\.so[.0-9]* =>' ldd_report_placement_host.txt | head -1 | sed 's/^[[:space:]]*//')"
if [ -n "${host_mpi}" ] && [ "${host_mpi#*=> /container/}" = "${host_mpi}" ]; then
    echo "host MPI  ${host_mpi}"
else
    echo "*** still linking the container's MPI -- see ldd_report_placement_host.txt ***"
    sed 's/^/    /' ldd_report_placement_host.txt
    exit 1
fi
vshow ldd_report_placement_host.txt "ldd ${REPORT_EXE}"

# The digest the .sif was built from.  Empty for an image built before
# sif/Makefile started stamping it, which is recorded as null rather than
# guessed at.
img_digest="$(sif_digest "${container_img}")"
[ -n "${img_digest}" ] && echo "digest    ${img_digest}"
# And the factory base it was built on, when the image says.
img_base_digest="$(sif_base_digest "${container_img}")"
img_base_name="$(sif_base_name "${container_img}")"
[ -n "${img_base_digest}" ] && echo "base      ${img_base_name:-?} @ ${img_base_digest}"

# All of the image's labels, beside the results: the commit it was built from,
# its base, target and march.  With app.yaml's built_with_* lines, that says
# how the binary was built after the .sif is gone.  None to keep, no file.
sif_labels "${container_img}" > "${RESULTS_DIR}/labels.txt" 2>/dev/null
[ -s "${RESULTS_DIR}/labels.txt" ] || rm -f "${RESULTS_DIR}/labels.txt"
vshow "${RESULTS_DIR}/labels.txt" "image labels"

# A node type with GPUs.  The launcher gives each rank one (lib/gpu_bind.sh);
# report_gpus, which a -cuda image carries by the factory's contract, says from
# inside the container whether a kernel then runs there.  An image without it
# -- a CPU image on a GPU node -- is still bound, and only the host side of the
# binding is checked.
gpu_report="" gpu_driver="" img_cuda=""
if [ "${HPCRUN_GPUS_PER_NODE:-0}" -gt 0 ] 2>/dev/null; then
    gpu_driver="$(sed -n 's/^NVRM version:.*  \([0-9][0-9.]*\)  .*/\1/p' /proc/driver/nvidia/version 2>/dev/null)"
    img_cuda="$(${launcher} printenv CUDA_VERSION 2>/dev/null | tail -1)"
    ${launcher} test -x /container/bin/report_gpus 2>/dev/null && gpu_report=/container/bin/report_gpus
    echo "gpus      ${HPCRUN_GPUS_PER_NODE} x ${HPCRUN_GPU_MODEL:-${HPCRUN_GPU_VENDOR}} a node  (driver ${gpu_driver:-unknown}, image CUDA ${img_cuda:-none}${gpu_report:+, report_gpus})"
fi

#-------------------------------------------------------------------------------
# 5. The cells.
#
# From job.env when there is one.  Otherwise a default sweep DERIVED from the
# topology just probed rather than hardcoded: one rank per core, one rank per
# L3, one rank per NUMA domain.  On Derecho that is exactly 128x1, 16x8 and
# 8x16; on any other node it is the same three ideas, correctly sized.
#-------------------------------------------------------------------------------
cell_name=() cell_ppn=() cell_threads=() cell_span=() cell_omp=() cell_bind=() cell_places=()
cell_variant=() cell_hostlib=() cell_idle=()

if [ "${HPCRUN_CELL_COUNT:-0}" -gt 0 ] 2>/dev/null; then
    i=0
    while [ "${i}" -lt "${HPCRUN_CELL_COUNT}" ]; do
        eval "cell_name+=(\"\${HPCRUN_CELL_${i}_NAME}\")"
        eval "cell_ppn+=(\"\${HPCRUN_CELL_${i}_RANKS_PER_NODE}\")"
        eval "cell_threads+=(\"\${HPCRUN_CELL_${i}_THREADS}\")"
        # The cores a rank is bound to; its threads unless the placement
        # spreads fewer threads over more cores.  Older job.env files lack it.
        eval "cell_span+=(\"\${HPCRUN_CELL_${i}_CORES_PER_RANK:-\${HPCRUN_CELL_${i}_THREADS}}\")"
        # Cores the placement leaves idle a node, spread by the runner
        # (lib/idle_cores.sh); 0 in older job.env files and full placements.
        eval "cell_idle+=(\"\${HPCRUN_CELL_${i}_IDLE_CORES:-0}\")"
        eval "cell_omp+=(\"\${HPCRUN_CELL_${i}_OMP:-}\")"
        eval "cell_bind+=(\"\${HPCRUN_CELL_${i}_OMP_PROC_BIND:-}\")"
        eval "cell_places+=(\"\${HPCRUN_CELL_${i}_OMP_PLACES:-}\")"
        eval "cell_variant+=(\"\${HPCRUN_CELL_${i}_VARIANT:-}\")"
        eval "cell_hostlib+=(\"\${HPCRUN_CELL_${i}_HOST_LIBRARY:-}\")"
        i=$(( i + 1 ))
    done
else
    for spec in "pureMPI:1" "ccd:${TOPO_CORES_PER_L3}" "numa:${TOPO_CORES_PER_NUMA}"; do
        nm="${spec%%:*}" depth="${spec##*:}"
        [ "${depth:-0}" -ge 1 ] 2>/dev/null || continue
        cell_name+=("${nm}")
        cell_ppn+=($(( TOPO_CORES_PER_NODE / depth )))
        cell_threads+=("${depth}")
        cell_span+=("${depth}")
        cell_omp+=("${OMP_VARIANT:-default}")
        cell_bind+=("${OMP_PROC_BIND:-close}")
        cell_places+=("${OMP_PLACES:-cores}")
        cell_variant+=("")
        cell_hostlib+=("")
    done
fi
[ "${#cell_name[@]}" -gt 0 ] || { echo "no cells to run"; exit 1; }

#-------------------------------------------------------------------------------
# Host libraries a variant preloads (the cluster description's host_libraries:).
# Resolved and checked for EVERY cell before the first one runs: a path that
# moved with a system update should cost one line now, not a job whose MKL
# cells silently ran OpenBLAS -- LD_PRELOAD of a missing file is a warning,
# not an error, and the run goes on with the image's own library.
#-------------------------------------------------------------------------------
# host_library_resolve <name> -- its preload list, colon separated, ${NAME}
# expanded; prints why and returns 1 if any file is missing.
host_library_resolve () {
    local name="$1" entry var out=""
    command -v bench_site_host_library_preload >/dev/null 2>&1 || {
        echo "host library '${name}': cluster ${HPCRUN_CLUSTER} declares no host_libraries" >&2
        return 1; }
    for entry in $(bench_site_host_library_preload "${name}"); do
        case "${entry}" in
            '${'*'}'*)
                var="${entry#\$\{}"; var="${var%%\}*}"
                entry="${!var:-}${entry#*\}}" ;;
        esac
        [ -f "${entry}" ] || {
            echo "host library '${name}': ${entry} does not exist" >&2
            echo "  update host_libraries.${name}.preload in the cluster's YAML and" >&2
            echo "  run hpcrun/sitegen --write" >&2
            return 1; }
        out="${out:+${out}:}${entry}"
    done
    [ -n "${out}" ] || { echo "host library '${name}' is not declared for ${HPCRUN_CLUSTER}" >&2; return 1; }
    echo "${out}"
}
for _lib in $(printf '%s\n' "${cell_hostlib[@]}" | sort -u); do
    [ -n "${_lib}" ] || continue
    _path="$(host_library_resolve "${_lib}")" || exit 1
    echo "host lib  ${_lib}: ${_path}"
done

#-------------------------------------------------------------------------------
# 6. The application's contract.  Everything this script knows about the app
#    comes from here; there is no branch on its name anywhere below.
#-------------------------------------------------------------------------------
app_name="" app_version="" app_override=false
if [ -n "${APP}" ]; then
    app_resolve "${APP}" "${launcher}" "${RESULTS_DIR}" || exit 1
    app_name="${APP_NAME}" app_version="${APP_VERSION}" app_override="${APP_DIR_OVERRIDE}"

    if ! ${launcher} test -x "${APP_BINARY}" 2>/dev/null; then
        echo "app       ${app_name}: ${APP_BINARY} is not executable in this image"
        echo "          build or pull an image that carries it (cd sif && make ${HPCRUN_CLUSTER}-${app_name}),"
        echo "          or point HPCRUN_APP_DIR at a contract on a bound filesystem."
        echo "          An app that runs host software (requires.host_software) gets it"
        echo "          bound only through hpcrun/submit, which reads that from the image."
        exit 1
    fi
    # What actually ran, when the image digest alone cannot say: a binary from
    # host software is not in the image at all.  This is the contract's
    # `binary`; each cell hashes the one its argv starts, which a launch hook
    # may have changed, into its record.
    app_sha256="$(${launcher} sha256sum "${APP_BINARY}" 2>/dev/null | awk 'NR == 1 { print $1 }')"

    # The contract's declared binary.  What actually runs may differ -- a launch
    # hook can pick a different executable and add flags -- so this is labelled
    # as the contract rather than the command, and each cell records its real
    # argv in its provenance header.
    echo "app       ${app_name}${app_version:+ ${app_version}}  (contract: ${APP_BINARY})"
    [ "${app_override}" = true ] && \
        echo "          contract from ${APP_DIR} (override -- results are marked as such)"
    vshow "${RESULTS_DIR}/app.yaml" "app.yaml"

    # The app's own linkage, once per job rather than once per cell -- it cannot
    # change between cells, and the full ldd is a file, not forty lines of log.
    ${launcher} ldd "${APP_BINARY}" > "ldd_$(basename ${APP_BINARY})_host.txt" 2>&1 \
        || echo "note: cannot ldd ${APP_BINARY} (static, or not present)"
    vshow "ldd_$(basename ${APP_BINARY})_host.txt" "ldd ${APP_BINARY}"

    # Does this binary fit this CPU?  Once, here, before any node hours are
    # spent: an over-built binary otherwise reaches the first cell and dies with
    # SIGILL on every rank, which looks like an operating-system fault rather
    # than a build that targeted the wrong machine.  See lib/check_arch.sh
    # for what this can and cannot see.
    arch_check "${launcher}" "${APP_BINARY}" "${RESULTS_DIR}/cpu_features.txt" || exit 1
fi

# Job-level provenance.  Per-cell facts go into each placement_<cell>.out header.
emit_provenance run.meta \
    experiment   "${HPCRUN_EXPERIMENT:-none}" \
    job_key      "${HPCRUN_JOB_KEY:-none}" \
    nodes        "${NNODES}" \
    image        "${container_img}" \
    image_digest "${img_digest:-unknown}" \
    image_base   "${img_base_name:-unknown}" \
    image_base_digest "${img_base_digest:-unknown}" \
    image_os     "${img_os}" \
    image_target "${img_target:-none}" \
    compiler     "${comp_family}" \
    mpi_family   "${mpi_family}" \
    topology     "$(topology_line)" \
    app          "${app_name:-none}" \
    app_path     "${APP:-none}" \
    app_args     "${APP_ARGS:-none}" \
    app_scale    "${HPCRUN_SCALE}" \
    target_arch  "${HPCRUN_TARGET_ARCH:-unset}" \
    gpus         "${HPCRUN_GPUS_PER_NODE:+${HPCRUN_GPUS_PER_NODE} x ${HPCRUN_GPU_MODEL:-${HPCRUN_GPU_VENDOR}}}" \
    gpu_driver   "${gpu_driver}" \
    image_cuda   "${img_cuda}" \
    host_software "${host_software}" \
    binary       "${APP_BINARY:-}" \
    binary_sha256 "${app_sha256:-}" \
    gpu_aware_mpi "${HPCRUN_REQUIRES_GPU_AWARE_MPI:-false}" \
    arch_verdict "${ARCH_VERDICT:-unchecked}" \
    repeats      "${HPCRUN_REPEATS}" \
    launcher     "${launcher}" \
    report_exe   "${REPORT_EXE}"
vshow run.meta "run.meta"

#-------------------------------------------------------------------------------
# 7. The sweep.
#
# The first run of a job pays the cold read of the .sif off GPFS and the first
# per-rank Apptainer startup.  That cost lands on whichever run happens to go
# first, so record it rather than let it silently penalise one configuration.
#-------------------------------------------------------------------------------
warm=false
summary=()

# The primary figure of merit, from the copy of app.yaml app_resolve left here.
# Nothing in this script knows what it means; it decides only which number goes
# on the summary line.
fom="$(sed -n 's/^primary_fom:[[:space:]]*//p' app.yaml 2>/dev/null | head -1)"

# min and median of a list of numbers.  Median, not mean: one cell that hit a
# noisy neighbour should not move the number the comparison is made on.
stats () {
    printf '%s\n' "$@" | sort -g | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) { print "- -"; exit }
            m = (NR % 2) ? v[(NR+1)/2] : (v[NR/2] + v[NR/2+1]) / 2
            printf "%s %g\n", v[1], m
        }'
}

# A record's fields that do not change between runs.  Written once here rather
# than repeated at both the skip and the measured path, where they would drift.
record_common () {
    result_reset
    result_set  site           "${HPCRUN_SITE}"
    result_set  cluster        "${HPCRUN_CLUSTER}"
    result_set  subcluster     "${HPCRUN_SUBCLUSTER:-}"
    result_set  job_id         "${PBS_JOBID:-none}"
    result_set  nodes          "${NNODES}"
    result_str  experiment     "${HPCRUN_EXPERIMENT:-}"
    result_str  job_key        "${HPCRUN_JOB_KEY:-}"
    result_str  image.sif      "${img_tag}.sif"
    result_set  image.digest   "${img_digest}"
    result_set  image.base     "${img_base_name}"
    result_set  image.base_digest "${img_base_digest}"
    result_str  image.os       "${img_os}"
    result_set  image.compiler "${comp_family}"
    result_set  image.mpi      "${mpi_family}"
    result_set  image.target   "${img_target}"
    result_set  app.name       "${app_name}"
    result_str  app.version    "${app_version}"
    result_str  app.scale      "${HPCRUN_SCALE}"
    result_set  app.app_dir_override "${app_override}"
    result_str  placement.name           "$1"
    result_set  placement.ranks_per_node "$2"
    result_set  placement.threads        "$3"
    result_set  placement.cores_per_rank "${span:-$3}"
    if [ "${idle:-0}" -gt 0 ]; then
        result_set  placement.idle_cores_per_node "${idle}"
        result_str  placement.idle_cores          "${idle_list}"
    fi
    result_str  placement.omp_variant    "$4"
    # The variant and exactly what it set, so a row says what it ran under
    # without anyone reading the experiment file.  Not for the implicit one an
    # experiment without `variants:` gets: its rows stay as they always were.
    if [ -n "${variant_name}" ] && \
       { [ "${variant_name}" != default ] || [ "${#variant_env[@]}" -gt 0 ]; }; then
        result_str  variant.name "${variant_name}"
        if [ -n "${variant_hostlib}" ]; then
            result_str variant.host_library         "${variant_hostlib}"
            result_str variant.host_library_preload "${variant_preload}"
        fi
        local kv
        for kv in "${variant_env[@]}"; do
            result_str "variant.env.${kv%%=*}" "${kv#*=}"
        done
    fi
}

# record_geometry -- what app_export_geometry told the app's hooks, into the
# record.  Only after that call: before it, these name the previous cell.
record_geometry () {
    result_set  geometry.ranks           "${HPCRUN_RANKS:-}"
    result_set  geometry.cores_per_node  "${HPCRUN_CORES_PER_NODE:-}"
    result_set  geometry.cores_per_l3    "${HPCRUN_CORES_PER_L3:-}"
    result_set  geometry.cores_per_numa  "${HPCRUN_CORES_PER_NUMA:-}"
    result_set  geometry.mem_per_node_mb "${HPCRUN_MEM_PER_NODE_MB:-}"
    result_set  geometry.gpus_per_node   "${HPCRUN_GPUS_PER_NODE:-0}"
    result_set  geometry.gpus_per_rank   "${HPCRUN_GPUS_PER_RANK:-0}"
    result_set  geometry.gpu_mem_mb      "${HPCRUN_GPU_MEM_MB:-}"
}

# variant_apply <cell index> -- unset the previous cell's variant settings,
# export this cell's.  Set or UNSET, never inherited, for the same reason as
# the OMP settings below: a value carried over from the previous cell would
# label the row with a setting it did not run under.
variant_name="" variant_env=() variant_hostlib="" variant_preload=""
variant_apply () {
    local i="$1" n j kv
    for kv in "${variant_env[@]}"; do unset "${kv%%=*}"; done
    variant_env=()
    variant_name="${cell_variant[$i]}"
    variant_hostlib="${cell_hostlib[$i]:-}" variant_preload=""

    # The host library first: its preload, as the container runtime spells an
    # environment variable meant for INSIDE the container only (apptainer:
    # APPTAINERENV_LD_PRELOAD), so mpiexec and the runtime on the host never
    # load it; then its own env.  The variant's env comes after, so an
    # experiment can override what the cluster set.  All of it lands in
    # variant_env, so the next cell unsets it and the row records it.
    if [ -n "${variant_hostlib}" ]; then
        variant_preload="$(host_library_resolve "${variant_hostlib}")" || return 1
        kv="$(printf '%s' "${HPCRUN_CONTAINER_RUNTIME:-apptainer}" | tr '[:lower:]' '[:upper:]')ENV_LD_PRELOAD=${variant_preload}"
        variant_env+=("${kv}")
        export "${kv%%=*}=${kv#*=}"
        for kv in $(bench_site_host_library_env "${variant_hostlib}"); do
            variant_env+=("${kv}")
            export "${kv%%=*}=${kv#*=}"
        done
    fi
    eval "n=\"\${HPCRUN_CELL_${i}_ENV_COUNT:-0}\""
    j=0
    while [ "${j}" -lt "${n}" ] 2>/dev/null; do
        eval "kv=\"\${HPCRUN_CELL_${i}_ENV_${j}}\""
        variant_env+=("${kv}")
        export "${kv%%=*}=${kv#*=}"
        j=$(( j + 1 ))
    done
}

idx=0
while [ "${idx}" -lt "${#cell_name[@]}" ]; do
    name="${cell_name[$idx]}"
    ppn="${cell_ppn[$idx]}"
    nthreads="${cell_threads[$idx]}"
    span="${cell_span[$idx]}"
    idle="${cell_idle[$idx]:-0}"
    omp_name="${cell_omp[$idx]}"
    omp_bind="${cell_bind[$idx]}"
    omp_places="${cell_places[$idx]}"
    variant_apply "${idx}" || exit 1
    idx=$(( idx + 1 ))
    nranks=$(( NNODES * ppn ))

    # Set or UNSET, never inherited: a variant that leaves one of these blank
    # means "the implementation default", and silently carrying the previous
    # cell's value would label the row with a setting it did not run under.
    export OMP_NUM_THREADS="${nthreads}"
    if [ -n "${omp_bind}" ];   then export OMP_PROC_BIND="${omp_bind}"; else unset OMP_PROC_BIND; fi
    if [ -n "${omp_places}" ]; then export OMP_PLACES="${omp_places}";  else unset OMP_PLACES;  fi

    echo
    echo "=== ${name}: ${ppn} ranks/node x ${nthreads} threads$([ "${span}" != "${nthreads}" ] && echo " on ${span} cores")$([ "${idle}" -gt 0 ] && echo ", ${idle} cores idle") (${nranks} ranks)${omp_name:+, omp=${omp_name}}${variant_name:+, variant=${variant_name}} ==="
    [ -n "${variant_hostlib}" ] && echo "    host library: ${variant_hostlib}"
    [ "${#variant_env[@]}" -gt 0 ] && echo "    env: ${variant_env[*]}"

    #---------------------------------------------------------------------------
    # Geometry, against the topology this node actually has.  hpcrun/submit
    # already refused an illegal product on the host, using the site's declared
    # node -- but a job can also arrive here by hand, or land on a node unlike
    # the one the profile describes, and --cpu-bind depth packing from core 0
    # makes a wrong product look like a valid data point rather than an error.
    #---------------------------------------------------------------------------
    product=$(( ppn * span ))
    legal_smt=$(( TOPO_CORES_PER_NODE * TOPO_SMT ))
    # A placement with idle cores is held to the busy cores, and the runner
    # chooses which cores those are, spread over sockets and L3 groups.
    unset HPCRUN_CPU_SETS
    idle_list=""
    if [ "${idle}" -gt 0 ]; then
        busy=$(( TOPO_CORES_PER_NODE - idle ))
        why=""
        if [ "${product}" -ne "${busy}" ]; then
            why="ranks x cores a rank = ${product}, not the ${busy} busy cores of ${TOPO_CORES_PER_NODE} with ${idle} idle"
        elif ! layout="$(idle_core_sets "${idle}" "${span}" 2>&1)"; then
            why="${layout#idle cores: }"
        fi
        if [ -n "${why}" ]; then
            echo "    skipped: ${why}"
            record_common "${name}" "${ppn}" "${nthreads}" "${omp_name}"
            result_set  skipped true
            result_str  skip_reason "${why}"
            result_emit results.jsonl
            continue
        fi
        export HPCRUN_CPU_SETS="$(printf '%s\n' "${layout}" | sed -n 's/^sets=//p')"
        idle_list="$(printf '%s\n' "${layout}" | sed -n 's/^idle=//p')"
        echo "    idle cores: ${idle_list}"
    elif [ "${product}" -ne "${TOPO_CORES_PER_NODE}" ] && \
       [ "${product}" -ne "${legal_smt}" ] && \
       [ "${HPCRUN_ALLOW_UNDERSUBSCRIBED:-false}" != true ]; then
        echo "    skipped: ${ppn} x ${span} = ${product} on a ${TOPO_CORES_PER_NODE}-core node"
        echo "             (legal products: ${TOPO_CORES_PER_NODE}, or ${legal_smt} with SMT)"
        record_common "${name}" "${ppn}" "${nthreads}" "${omp_name}"
        result_set  skipped true
        result_str  skip_reason "ranks x cores a rank = ${product}, not ${TOPO_CORES_PER_NODE} or ${legal_smt}"
        result_emit results.jsonl
        continue
    fi

    # Translate ranks/node + depth into this run's MPI dialect: Cray PALS
    # (mpich/mpich3) spells it -ppn N --cpu-bind core -d D; Open MPI has no
    # -ppn at all and spells the same request --map-by ppr:N:node:pe=D
    # --bind-to core.  See mpi_launch_flags in lib/make_apptainer_launcher.sh.
    # With idle cores the launcher binds nothing and the generated launcher
    # pins each rank to its set (mode=listed).
    if [ "${idle}" -gt 0 ]; then
        bound_flags="$(mpi_launch_flags "${mpi_family}" ${ppn} ${span} listed)"
    else
        bound_flags="$(mpi_launch_flags "${mpi_family}" ${ppn} ${span} bound)"
    fi

    #---------------------------------------------------------------------------
    # Placement first, always, and once per cell: it cannot change between
    # repeats of the same cell.  emit_provenance writes the header; the run
    # appends to it, so the .out explains itself without this script.
    #---------------------------------------------------------------------------
    out="placement_${name}.out"
    emit_provenance "${out}" \
        nodes          "${NNODES}" \
        image          "${container_img}" \
        image_digest   "${img_digest:-unknown}" \
        compiler       "${comp_family}" \
        mpi_family     "${mpi_family}" \
        config         "${name}" \
        omp_variant    "${omp_name:-none}" \
        variant        "${variant_name:-none}${variant_env[*]:+ (${variant_env[*]})}" \
        ranks          "${nranks}" \
        ranks_per_node "${ppn}" \
        threads        "${nthreads}" \
        cores_per_rank "${span}" \
        idle_cores     "${idle_list:-none}" \
        omp            "OMP_PROC_BIND=${OMP_PROC_BIND:-unset} OMP_PLACES=${OMP_PLACES:-unset}" \
        launcher       "${launcher}" \
        mpiexec        "mpiexec -n ${nranks} ${bound_flags} ${launcher} ${REPORT_EXE}"

    # On a GPU node type each rank also logs the GPU the launcher gave it.
    gpu_log=""
    # -gt 0, not -n: app_export_geometry states 0 on a node without GPUs.
    if [ "${HPCRUN_GPUS_PER_NODE:-0}" -gt 0 ] 2>/dev/null; then
        gpu_log="${RESULTS_DIR}/gpu_bind_${name}.txt"
        : > "${gpu_log}"
    fi
    HPCRUN_GPU_BIND_LOG="${gpu_log}" mpiexec -n ${nranks} ${bound_flags} \
        ${launcher} ${REPORT_EXE} >> "${out}" 2>&1

    placement_summary "${out}"
    place="$(placement_verdict "${out}")"

    GPU_FAR=0 GPU_NO_KERNEL=0
    if [ -n "${gpu_log}" ]; then
        [ -n "${gpu_report}" ] && mpiexec -n ${nranks} ${bound_flags} \
            ${launcher} ${gpu_report} > "gpus_${name}.out" 2>&1
        gpu_bind_summary "${gpu_log}" "${gpu_report:+gpus_${name}.out}"
        echo "    gpus: ${GPU_SUMMARY}"
        # A rank whose GPU runs no kernel would measure nothing, under the
        # name of a GPU run.  Refused like a geometry the app declines.
        if [ "${GPU_NO_KERNEL}" -gt 0 ] && [ -n "${APP}" ]; then
            echo "    skipped: no kernel ran on ${GPU_NO_KERNEL} rank(s) -- see gpus_${name}.out"
            record_common "${name}" "${ppn}" "${nthreads}" "${omp_name}"
            result_set  placement.verdict "${place}"
            result_set  skipped true
            result_str  skip_reason "report_gpus: no kernel ran on ${GPU_NO_KERNEL} of ${GPU_RANKS} rank(s)"
            result_emit results.jsonl
            continue
        fi
    fi

    [ -n "${APP}" ] || { warm=true; continue; }

    #---------------------------------------------------------------------------
    # The timed runs.  repeats:, because a single sample of a shared machine is
    # not a measurement.  Each gets its own private, empty directory: an app may
    # read and write relative to the cwd, so sharing one across runs would have
    # them overwrite each other.  That directory is $HPCRUN_RUNDIR, and it is the
    # only place a hook may write.
    #---------------------------------------------------------------------------
    scores=() walls=()
    repeat=1
    while [ "${repeat}" -le "${HPCRUN_REPEATS}" ]; do
        if [ "${HPCRUN_REPEATS}" -gt 1 ]; then rundir="run_${name}_r${repeat}"
        else                                  rundir="run_${name}"; fi
        rm -rf "${rundir}" && mkdir -p "${rundir}" || exit 1

        app_export_geometry "$(cd "${rundir}" && pwd)" \
            "${name}" "${NNODES}" "${nranks}" "${ppn}" "${nthreads}"

        # The app may DECLINE a geometry it cannot run -- eight ranks when it
        # needs a square number, say.  That is recorded and skipped, not fatal:
        # one refused cell must not cost the other cells their node hours.
        if ! app_prepare "${HPCRUN_RUNDIR}"; then
            skip="$(tail -3 "${rundir}/prepare.log" 2>/dev/null | tr '\n' ' ')"
            echo "    skipped: ${app_name} declined this geometry${skip:+ -- ${skip}}"
            record_common "${name}" "${ppn}" "${nthreads}" "${omp_name}"
            record_geometry
            result_set  placement.verdict "${place}"
            result_set  repeat "${repeat}"
            result_set  skipped true
            result_str  skip_reason "${skip:-prepare declined this geometry}"
            result_emit results.jsonl
            break
        fi

        argv="$(app_argv)"
        # Append the resolved command to this cell's placement report, so the
        # .out says what ran rather than what the contract defaults to.  And
        # the executable it starts, with its hash: a launch hook may pick
        # another than the contract's `binary` (OSU runs osu_bw or osu_latency
        # where the contract names osu_alltoall), and run.meta hashes only
        # that one.  An argv that does not start with an absolute path -- a
        # command found on PATH -- is recorded without a hash.
        if [ "${repeat}" -eq 1 ]; then
            printf '# %-16s %s\n' app_argv "${argv} ${APP_ARGS}" >> "${out}"
            cell_binary="${argv%% *}" cell_sha256=""
            if [ "${cell_binary}" = "${APP_BINARY}" ]; then
                cell_sha256="${app_sha256:-}"
            else
                case "${cell_binary}" in
                    /*) cell_sha256="$(${launcher} sha256sum "${cell_binary}" 2>/dev/null \
                                       | awk 'NR == 1 { print $1 }')" ;;
                esac
            fi
            printf '# %-16s %s\n' app_sha256 "${cell_sha256:-unknown}" >> "${out}"
        fi

        cd "${rundir}" || exit 1

        # date +%s.%N, not ${SECONDS}: one-second granularity quantises every
        # comparison between short cells.  wall_s is launch-to-exit and INCLUDES
        # per-rank Apptainer startup and the app's own setup phase, which for
        # some apps dwarfs the measured part -- prefer a figure of merit the app
        # reports itself, and treat this as the fallback.
        #
        # defaults.run_timeout bounds one run, so a hung run (Open MPI with
        # NCCL across A100 nodes, GpuNodesPlan.md) costs itself, not the rest
        # of the job: timeout sends mpiexec SIGTERM, which it passes to the
        # ranks, then SIGKILL 30 s later.  124 is timeout's "it ran out";
        # 137 after the full limit is the SIGKILL that followed.
        t0="$(wall_now)"
        run_limit=()
        [ -n "${HPCRUN_RUN_TIMEOUT:-}" ] && \
            run_limit=(timeout --signal=TERM --kill-after=30 "${HPCRUN_RUN_TIMEOUT}")
        "${run_limit[@]}" mpiexec -n ${nranks} ${bound_flags} \
            ${launcher} ${argv} ${APP_ARGS} > app.out 2>&1
        rc=$?
        wall="$(wall_elapsed "${t0}")"
        timed_out=false
        if [ "${#run_limit[@]}" -gt 0 ]; then
            case "${rc}" in
                124) timed_out=true ;;
                137) awk -v w="${wall}" -v t="${HPCRUN_RUN_TIMEOUT}" \
                         'BEGIN { exit !(w >= t) }' && timed_out=true ;;
            esac
            [ "${timed_out}" = true ] && \
                echo "    TIMED OUT after ${HPCRUN_RUN_TIMEOUT}s (defaults.run_timeout); killed"
        fi

        # A failed run is the one case where the log must show the output,
        # because there is nothing else to say about it.
        if [ "${rc}" -ne 0 ]; then
            echo "    exit ${rc} -- last 20 lines of ${rundir}/app.out:"
            tail -20 app.out | sed 's/^/      /'
        fi
        vshow app.out "${rundir}/app.out"
        cd .. || exit 1

        # Figures of merit, as `key=value`, from the app's own extractor.  This
        # script does not know what any of them mean.
        app_extract "${HPCRUN_RUNDIR}" "${rundir}/metrics.kv"
        vshow "${rundir}/metrics.kv" "${rundir}/metrics.kv"

        #-----------------------------------------------------------------------
        # The record.  One line, appended -- a job killed at walltime keeps
        # every completed run and loses only the one that was going.
        #-----------------------------------------------------------------------
        record_common "${name}" "${ppn}" "${nthreads}" "${omp_name}"
        record_geometry
        result_str  app.binary               "${cell_binary}"
        result_set  app.binary_sha256        "${cell_sha256}"
        result_str  placement.mpiexec_flags  "${bound_flags}"
        result_set  placement.verdict        "${place}"
        result_set  placement.omp.OMP_PROC_BIND "${OMP_PROC_BIND:-}"
        result_set  placement.omp.OMP_PLACES    "${OMP_PLACES:-}"
        for fired in $(placement_rules_fired "${out}"); do result_rule "${fired}"; done
        [ "${GPU_FAR}" -gt 0 ] && result_rule gpu_far
        result_set  repeat "${repeat}"
        result_set  repeats "${HPCRUN_REPEATS}"
        result_set  wall_s "${wall}"
        result_set  exit   "${rc}"
        [ "${timed_out}" = true ] && result_set timed_out true
        result_set  warm   "${warm}"
        result_metrics_from_file "${rundir}/metrics.kv"
        result_emit results.jsonl

        score=""
        [ -n "${fom}" ] && \
            score="$(sed -n "s/^${fom}=//p" "${rundir}/metrics.kv" | tail -1)"
        [ -n "${score}" ] && scores+=("${score}")
        walls+=("${wall}")
        echo "    run ${repeat}/${HPCRUN_REPEATS}  wall=${wall}s  exit=${rc}${score:+  ${fom}=${score}}  placement=${place}"

        warm=true
        repeat=$(( repeat + 1 ))
    done

    # One summary line per cell: min and median of whichever number the app
    # declared as its figure of merit, else of the runner's own clock.
    if [ "${#scores[@]}" -gt 0 ]; then
        read -r lo mid <<< "$(stats "${scores[@]}")"
        summary+=("${name}|${ppn}x${nthreads}|${omp_name}|${fom}|${lo}|${mid}|${place}")
    elif [ "${#walls[@]}" -gt 0 ]; then
        read -r lo mid <<< "$(stats "${walls[@]}")"
        summary+=("${name}|${ppn}x${nthreads}|${omp_name}|wall_s|${lo}|${mid}|${place}")
    fi
done

#-------------------------------------------------------------------------------
# 8. The narrative summary.  The full record is results.jsonl; this is what a
#    person reads in the job log, and it is built from what the sweep just did
#    rather than from a flat file kept in parallel with it.
#-------------------------------------------------------------------------------
if [ "${#summary[@]}" -gt 0 ]; then
    echo
    echo "======================================================================="
    echo "SUMMARY  ${app_name:-${APP}}  on ${img_tag}  (${HPCRUN_REPEATS} repeat(s))"
    echo "======================================================================="
    printf "  %-10s %-9s %-8s %-10s %10s %10s %9s\n" \
        cell geometry omp metric min median placement
    for row in "${summary[@]}"; do
        IFS='|' read -r c g o m lo mid p <<< "${row}"
        printf "  %-10s %-9s %-8s %-10s %10s %10s %9s\n" \
            "${c}" "${g}" "${o:--}" "${m:--}" "${lo:--}" "${mid:--}" "${p:--}"
    done
    echo
    echo "  Median, not mean: one run that hit a noisy neighbour should not move"
    echo "  the number a comparison is made on.  The app's own figure of merit"
    echo "  decides, not wall time -- wall_s includes container startup and the"
    echo "  app's setup phase, which for some apps is most of it.  placement=fail"
    echo "  rows never win either way: a mis-bound run measures its binding, not"
    echo "  the code.  placement=warn is comparable -- the binding is suboptimal"
    echo "  but it is the binding that was measured, and the rule that fired is"
    echo "  named above."
fi

echo
echo "  results.jsonl written to ${RESULTS_DIR}"
_collect="${HPCRUN_HARNESS:-${HPCRUN_ROOT:-<checkout>/hpcrun}}/collect"
if [ -n "${HPCRUN_EXPERIMENT:-}" ]; then
    # One job of a sweep: the useful table is the whole experiment, which is the
    # directory above this one.
    echo "  tabulate the whole sweep with:  ${_collect} $(dirname "${RESULTS_DIR}") --best"
else
    echo "  tabulate with:  ${_collect} ${RESULTS_DIR} --best"
fi
echo
echo "Done at $(date)"
