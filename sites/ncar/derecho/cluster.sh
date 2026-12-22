#!/bin/bash
#===============================================================================
# sites/ncar/derecho/cluster.sh -- what a job needs to know about Derecho.
#
# Sourced by every PBS script here, before anything else.  It has two halves,
# and the split is the point:
#
#   THE PART YOU EDIT is four paths -- where the checkout is, where the images
#   are, where results go, which scratch.  Those are properties of the OPERATOR,
#   and all four are optional: left blank, each is worked out at the end of
#   the generated block.
#
#   THE GENERATED PART, between the markers below, is everything that is a
#   property of the MACHINE: the scheduler dialect, the module bootstrap, the
#   node geometry, the container bind list and the host-MPI recipe.  It is
#   written by hpcrun/sitegen from TWO files -- ../../ncar.yaml, which holds
#   what every NCAR cluster shares, and ../derecho.yaml, which holds what
#   makes Derecho itself -- and hpcrun/tests/test_bench.sh fails while it is stale.
#   Edit the YAML, not the block.
#
# HOW TO USE IT
#
#   Working inside the checkout?  Nothing to do.  A job submitted from anywhere
#   under the repository finds this file by walking up, and works out the paths
#   from where this file itself lives.
#
#   Want to submit from anywhere on the machine?  Export HPCRUN_ROOT as your
#   clone's hpcrun/ and pass it to the job, `qsub -v HPCRUN_ROOT,...`.  The job
#   then finds this file inside that clone, and the other clusters' files the
#   same way, so one setting serves every machine that shares your home
#   directory.  $HPCRUN_SITE_CONF overrides that, and is refused if it names a
#   profile for a different cluster.
#
#   A copy of this file in ~/.config/hpcrun/cluster.sh also works, for this
#   cluster only; set HPCRUN_ROOT below in the copy.  It goes stale silently --
#   sitegen --check only sees the one in the repository.
#
#   Want a one-off change?  Every generated setting honours an existing value,
#   so `HPCRUN_QUEUE=develop hpcrun/submit ...` wins over the file, and an EMPTY
#   value switches an optional setting off: `HPCRUN_PLACE= hpcrun/submit ...`.
#===============================================================================


#-------------------------------------------------------------------------------
# SETTINGS -- this is the part you edit.
#-------------------------------------------------------------------------------

# The runner: the hpcrun/ directory of your clone.
#
# Leave blank when this file is inside the checkout -- it is then worked out from
# this file's own location, which is always right and survives cloning the
# repository somewhere new.  Set it when the file lives outside a checkout
# (~/.config/hpcrun/cluster.sh), because there is then nothing to work it out
# from.
HPCRUN_ROOT="${HPCRUN_ROOT:-}"
#HPCRUN_ROOT=/glade/derecho/scratch/${USER}/hpc-dev-app-runners/hpcrun

# Where the .sif images live.  Separate from the harness because images are big
# and often kept on a different filesystem from the code.  Blank means the
# clone's sif/, where `make` builds them.
HPCRUN_IMAGE_DIR="${HPCRUN_IMAGE_DIR:-}"

# Where results directories are created.  Blank means "the directory the job was
# submitted from", so you submit where you want the output.  Point it at scratch
# to collect every run in one place instead:
#HPCRUN_RESULTS_ROOT=${SCRATCH}/hpcdev-bench
HPCRUN_RESULTS_ROOT="${HPCRUN_RESULTS_ROOT:-}"

# Big, fast, purgeable space, for apps that stage large input trees.  Blank
# means the site's: paths.scratch in ../../ncar.yaml.
HPCRUN_SCRATCH="${HPCRUN_SCRATCH:-}"


#-------------------------------------------------------------------------------
# THE MACHINE -- generated.  Nothing between the markers is hand-maintained;
# ../../ncar.yaml and ../derecho.yaml are where these values are decided.
#-------------------------------------------------------------------------------
# >>> BEGIN GENERATED -- hpcrun/sitegen
#
# Written from sites/ncar.yaml + sites/ncar/derecho.yaml.  Do not edit between the markers: the next
# `hpcrun/sitegen derecho --write` overwrites it, and hpcrun/tests/test_bench.sh
# fails while it is stale.  Change the YAML instead.
#
# Every SETTING below honours a value already in the environment, so a
# one-off `HPCRUN_QUEUE=develop hpcrun/submit ...` wins over the file.
# An EMPTY value counts: `HPCRUN_PLACE= hpcrun/submit ...` switches an
# optional setting off, which is not the same as leaving it unset.
#
# The two IDENTITY variables are the exception: they are assigned, not
# offered, because they are what this file says it describes rather
# than something to propose.
#
# NCAR Derecho: HPE Cray EX with Slingshot 11; AMD EPYC 7763 (Milan) CPU nodes and NVIDIA A100 GPU nodes

#-- identity -------------------------------------------------------------
HPCRUN_SITE='ncar'
HPCRUN_CLUSTER='derecho'

#-- scheduler ------------------------------------------------------------
[ -n "${HPCRUN_SCHEDULER+set}" ] || HPCRUN_SCHEDULER='pbspro'
[ -n "${HPCRUN_SUBMIT+set}" ] || HPCRUN_SUBMIT='qsub'
[ -n "${HPCRUN_QUEUE+set}" ] || HPCRUN_QUEUE='main'
[ -n "${HPCRUN_WALLTIME_MAX+set}" ] || HPCRUN_WALLTIME_MAX='12:00:00'

#-- node geometry: fallbacks, never measurements --------------------------
# The job probes lscpu and topology.json carries THAT answer.  These
# are what can be known before there is a node to ask, which is when
# an illegal ranks x threads is still cheap to reject.
#
# One arm per sub-cluster, chosen by HPCRUN_SUBCLUSTER when this file is
# sourced.  The chosen arm ASSIGNS its geometry rather than offering it:
# the sub-cluster is the override, and a value inherited from a shell
# that sourced this file for a different node type would describe the
# wrong hardware.  Keys an arm does not state are unset, for the same
# reason.  An unknown name leaves no geometry at all, which every
# consumer refuses by name.
HPCRUN_SUBCLUSTERS='a100 cpu'
[ -n "${HPCRUN_SUBCLUSTER:-}" ] || HPCRUN_SUBCLUSTER='cpu'
case "${HPCRUN_SUBCLUSTER}" in
    a100)
        # 1 x AMD EPYC 7763 (Milan), 64 cores, 4 x NVIDIA A100-SXM4-40GB
        # UNVERIFIED: no job has run on this node type yet.
        HPCRUN_CORES_PER_NODE='64'
        HPCRUN_SMT='2'
        HPCRUN_SOCKETS='1'
        HPCRUN_SMT_STRIDE='64'
        HPCRUN_CORES_PER_L3='8'
        HPCRUN_CORES_PER_NUMA='16'
        HPCRUN_TOPOLOGY_MODE='probe'
        HPCRUN_NODE_SELECT='mem=480GB'
        HPCRUN_TARGET_ARCH='x86-64-v3'
        HPCRUN_GPUS_PER_NODE='4'
        HPCRUN_GPU_VENDOR='nvidia'
        HPCRUN_GPU_MODEL='a100_40gb'
        HPCRUN_SUBCLUSTER_VERIFIED='0'
        unset HPCRUN_NCPUS
        ;;
    cpu)
        # 2 x AMD EPYC 7763 (Milan), 128 cores, SMT on
        HPCRUN_CORES_PER_NODE='128'
        HPCRUN_SMT='2'
        HPCRUN_SOCKETS='2'
        HPCRUN_SMT_STRIDE='128'
        HPCRUN_CORES_PER_L3='8'
        HPCRUN_CORES_PER_NUMA='16'
        HPCRUN_TOPOLOGY_MODE='probe'
        HPCRUN_NODE_SELECT='mem=230GB'
        HPCRUN_TARGET_ARCH='x86-64-v3'
        HPCRUN_SUBCLUSTER_VERIFIED='1'
        unset HPCRUN_NCPUS HPCRUN_GPUS_PER_NODE HPCRUN_GPU_VENDOR HPCRUN_GPU_MODEL
        ;;
    *)
        unset HPCRUN_CORES_PER_NODE HPCRUN_SMT HPCRUN_SOCKETS HPCRUN_SMT_STRIDE HPCRUN_CORES_PER_L3 HPCRUN_CORES_PER_NUMA HPCRUN_NCPUS HPCRUN_TOPOLOGY_MODE HPCRUN_NODE_SELECT HPCRUN_TARGET_ARCH HPCRUN_GPUS_PER_NODE HPCRUN_GPU_VENDOR HPCRUN_GPU_MODEL HPCRUN_SUBCLUSTER_VERIFIED
        ;;
esac

#-- each node type's own environment -------------------------------------
# NAME=VALUE, space separated, for every job on this node type
# (subclusters.<name>.env).  The launcher sets each per rank, as a
# default a variant's own setting overrides.
bench_site_node_env () {
    case "$1" in
        a100    ) echo 'MPICH_OFI_NIC_POLICY=GPU NCCL_NET_GDR_LEVEL=PHB NCCL_NET_PLUGIN=/glade/derecho/scratch/bneuman/spack-tests/derecho/26.10/envs/build/apps/__spack_path_placeholder__/__spack_path_placeholder__/_/aws-ofi-nccl/1.19.0/gcc/12.5.0/maqg/lib/libnccl-net-ofi.so' ;;
        *       ) echo '' ;;
    esac
}

#-- the container --------------------------------------------------------
[ -n "${HPCRUN_CONTAINER_RUNTIME+set}" ] || HPCRUN_CONTAINER_RUNTIME='apptainer'
[ -n "${HPCRUN_BINDS+set}" ] || HPCRUN_BINDS='/glade /local_scratch /run /var/run /opt/cray /etc/cray'
# Bound only where the directory exists: apptainer treats a missing bind
# SOURCE as fatal, so an unconditional bind of a filesystem this machine
# may lack turns 'that mount is absent' into 'the job will not start'.
[ -n "${HPCRUN_BINDS_IF_PRESENT+set}" ] || HPCRUN_BINDS_IF_PRESENT='/usr/lpp/mmfs /opt/xpmem'
# host:container pairs, for a directory that must NOT land on top of the
# container's own tree.
[ -n "${HPCRUN_BIND_MAP+set}" ] || HPCRUN_BIND_MAP='/usr/lib64:/host_lib64'
# LD_LIBRARY_PATH inside the container, in order, after whatever the MPI
# overlay prepends.  A * entry is a glob and takes its newest match.
[ -n "${HPCRUN_LIB_DIRS+set}" ] || HPCRUN_LIB_DIRS='/opt/cray/pe/lib64 /opt/cray/pals/*/lib ${NCAR_ROOT_LIBFABRIC}/lib64 /opt/cray/libfabric/*/lib64 /usr/lpp/mmfs/lib /usr/lib64'

#-- host modules ---------------------------------------------------------
# Container compiler tag to host module.  The host MPI that
# displaces the container's must be built with a compatible
# compiler, and the tag in the image name is what names which.
bench_site_compiler_module () {
    case "$1" in
        aocc    ) echo 'gcc/14.4.0' ;;
        clang   ) echo 'clang' ;;
        gcc     ) echo 'gcc' ;;
        gcc14   ) echo 'gcc/14.4.0' ;;
        gcc16   ) echo 'gcc/14.4.0' ;;
        nvhpc   ) echo 'nvhpc/26.9' ;;
        oneapi  ) echo 'intel' ;;
        *       ) echo '' ;;
    esac
}

# Container MPI family to host module.  Empty means the host MPI is
# already in the default environment and there is nothing to load.
bench_site_mpi_module () {
    case "$1" in
        mpich   ) echo '' ;;
        mpich3  ) echo '' ;;
        openmpi ) echo 'openmpi' ;;
        *       ) echo '' ;;
    esac
}

# Modules to drop first, because one left loaded by a previous image
# would put its own mpiexec and libraries ahead of this family's.
bench_site_mpi_unload () {
    case "$1" in
        mpich   ) echo 'openmpi' ;;
        mpich3  ) echo 'openmpi' ;;
        *       ) echo '' ;;
    esac
}

#-- the host-MPI recipe, per container MPI family -------------------------
# Which mpiexec dialect emits this family's placement flags.
bench_site_mpi_launcher () {
    case "$1" in
        mpich   ) echo 'pals' ;;
        mpich3  ) echo 'pals' ;;
        openmpi ) echo 'openmpi' ;;
        *       ) echo '' ;;
    esac
}

# Which recipe in hpcrun/lib/make_apptainer_launcher.sh swaps the host
# MPI in.  A name, not a description: the recipe body encodes
# reasoning, and reasoning does not belong in a data file.
bench_site_mpi_overlay () {
    case "$1" in
        mpich   ) echo 'cray-mpich-abi' ;;
        mpich3  ) echo 'cray-mpich-abi' ;;
        openmpi ) echo 'host-openmpi' ;;
        *       ) echo '' ;;
    esac
}

# Where the host MPI is installed, for an overlay that binds its whole
# tree.  Literal text: a ${NAME} in it is expanded by the recipe, once
# the MPI module that sets NAME has been loaded.
bench_site_mpi_root () {
    case "$1" in
        openmpi ) echo '${NCAR_ROOT_OPENMPI}' ;;
        *       ) echo '' ;;
    esac
}

# NAME=VALUE, space separated, set inside the container for this
# family.  Where a workaround specific to this machine goes.
bench_site_mpi_env () {
    case "$1" in
        mpich   ) echo 'MPICH_VERSION_DISPLAY=1' ;;
        mpich3  ) echo 'MPICH_VERSION_DISPLAY=1' ;;
        openmpi ) echo 'OMPI_MCA_btl_vader_single_copy_mechanism=none UCX_POSIX_USE_PROC_LINK=n' ;;
        *       ) echo '' ;;
    esac
}

# Host libraries the host MPI needs and an image's app is not linked
# with, preloaded inside the container for every image of this
# family.  Literal text: a ${NAME} is expanded by the launcher.
bench_site_mpi_preload () {
    case "$1" in
        mpich   ) echo '/opt/xpmem/lib64/libxpmem.so.0' ;;
        mpich3  ) echo '/opt/xpmem/lib64/libxpmem.so.0' ;;
        *       ) echo '' ;;
    esac
}

#-- host libraries an experiment may preload -----------------------------
# By name, from a variant's host_library:.  The runner preloads the files
# inside the container (LD_PRELOAD) for that variant's cells and sets the
# env, the way the MPI recipe puts the host's MPI in.  Literal text: a
# ${NAME} is expanded by the runner.
HPCRUN_HOST_LIBRARIES='libsci mkl'
bench_site_host_library_preload () {
    case "$1" in
        libsci  ) echo '/opt/cray/pe/libsci/25.03.0/GNU/12.3/x86_64/lib/libsci_gnu.so.6' ;;
        mkl     ) echo '/glade/u/apps/derecho/25.10/spack/opt/spack/intel-oneapi-mkl/2025.2.0/intel-oneapi-compilers/2025.2.1/fj2q/mkl/2025.2/lib/libmkl_rt.so.2' ;;
        *       ) echo '' ;;
    esac
}
bench_site_host_library_env () {
    case "$1" in
        libsci  ) echo '' ;;
        mkl     ) echo 'MKL_THREADING_LAYER=SEQUENTIAL' ;;
        *       ) echo '' ;;
    esac
}

#-- host software an app may require -------------------------------------
# By name, from an app's requires.host_software.  The launcher binds the
# path at the mount (or at itself) and puts lib_dirs, under the mount, on
# LD_LIBRARY_PATH.  Literal text: ${mpi} is the image's MPI family and
# any other ${NAME} is expanded by the launcher, after the host modules.
HPCRUN_HOST_SOFTWARE='nvidia_hpc_benchmarks'
bench_site_host_software_path () {
    case "$1" in
        nvidia_hpc_benchmarks) echo '/glade/work/kedziora/nvidia-hpc-benchmarks/nvidia_hpc_benchmarks_${mpi}-linux-x86_64-26.02.04-archive/cuda12' ;;
        *       ) echo '' ;;
    esac
}
bench_site_host_software_mount () {
    case "$1" in
        nvidia_hpc_benchmarks) echo '/opt/nvidia-hpc-benchmarks' ;;
        *       ) echo '' ;;
    esac
}
bench_site_host_software_lib_dirs () {
    case "$1" in
        *       ) echo '' ;;
    esac
}
bench_site_host_software_version () {
    case "$1" in
        nvidia_hpc_benchmarks) echo '26.02.04' ;;
        *       ) echo '' ;;
    esac
}

#-- the module environment every job starts from --------------------------
# Order is the content, so this is a list rather than one command.
# Silenced because Lmod narrates every step; a failure still comes back
# through the return status, and modules.txt records the result anyway.
# Without set -u: the job runs under it, and a site script that reads an
# unset variable (the 26.10 test stack's use_modules reads HPC_SYSTEM)
# would otherwise kill the job here, silently.  local - restores it.
bench_site_modules () {
    local -
    set +u
    {
        source /glade/derecho/scratch/bneuman/spack-tests/derecho/26.10/envs/build/bin/use_modules && \
        module load ncarenv/26.10 && \
        module reset && \
        module load apptainer
    } >/dev/null 2>&1
}

export HPCRUN_SITE HPCRUN_CLUSTER HPCRUN_SCHEDULER HPCRUN_SUBMIT HPCRUN_QUEUE
export HPCRUN_CORES_PER_NODE HPCRUN_SMT HPCRUN_TOPOLOGY_MODE
export HPCRUN_CONTAINER_RUNTIME HPCRUN_BINDS HPCRUN_BINDS_IF_PRESENT
export HPCRUN_BIND_MAP HPCRUN_LIB_DIRS
export HPCRUN_SUBCLUSTERS HPCRUN_SUBCLUSTER HPCRUN_SUBCLUSTER_VERIFIED
export HPCRUN_HOST_LIBRARIES
export HPCRUN_HOST_SOFTWARE
export HPCRUN_WALLTIME_MAX HPCRUN_SOCKETS HPCRUN_SMT_STRIDE HPCRUN_CORES_PER_L3 HPCRUN_CORES_PER_NUMA HPCRUN_TARGET_ARCH HPCRUN_NODE_SELECT HPCRUN_GPUS_PER_NODE HPCRUN_GPU_VENDOR HPCRUN_GPU_MODEL

#-- paths the top of this file left blank ---------------------------------
# sites/<site>/<cluster>/ is three levels below the repository root, where
# hpcrun/ and sif/ are, so a profile inside a checkout finds both from its
# own location.  A copy outside one (~/.config/hpcrun/cluster.sh) must set
# HPCRUN_ROOT at the top instead.
_CLUSTER_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -z "${HPCRUN_ROOT:-}" ] && [ -x "${_CLUSTER_HERE}/../../../hpcrun/runner.sh" ]; then
    HPCRUN_ROOT="$(cd "${_CLUSTER_HERE}/../../../hpcrun" && pwd)"
fi
if [ -z "${HPCRUN_IMAGE_DIR:-}" ] && [ -d "${HPCRUN_ROOT:-}/../sif" ]; then
    HPCRUN_IMAGE_DIR="$(cd "${HPCRUN_ROOT}/../sif" && pwd)"
fi
# Results go where the job was submitted from, unless the top says otherwise.
: "${HPCRUN_RESULTS_ROOT:=${PBS_O_WORKDIR:-$(pwd)}}"
# Scratch: paths.scratch, then paths.scratch_fallback.
[ -n "${HPCRUN_SCRATCH:-}" ] || HPCRUN_SCRATCH="${SCRATCH:-}"
[ -n "${HPCRUN_SCRATCH:-}" ] || HPCRUN_SCRATCH="/glade/derecho/scratch/${USER:-}"
export HPCRUN_ROOT HPCRUN_IMAGE_DIR HPCRUN_RESULTS_ROOT HPCRUN_SCRATCH
# <<< END GENERATED
