#!/bin/bash
#-------------------------------------------------------------------------------
# install_nvidia_hpc_benchmarks.sh -- the site install of NVIDIA HPC-Benchmarks
# that sites/ncar/derecho.yaml names as host_software: nvidia_hpc_benchmarks.
#
#     sites/ncar/install_nvidia_hpc_benchmarks.sh <prefix> [<dir with the archives>]
#
# NVIDIA's license grants internal use and forbids redistribution, so the
# binaries enter no image and no repository (GpuNodesPlan.md, D8).  This script
# holds only NVIDIA's URLs and the archives' sha256: it downloads each archive
# (or takes it from a directory that already has it), refuses one whose
# checksum differs, and unpacks it under <prefix>, one directory per MPI
# family, as the description's path expects:
#
#     <prefix>/nvidia_hpc_benchmarks_<mpi>-linux-x86_64-<version>-archive/cuda12/...
#
# Installed 2026-12-10 at /glade/work/kedziora/nvidia-hpc-benchmarks.  A new
# version is a new VERSION and two new checksums here, and a new path in the
# description; the old tree can stay until no result needs re-running.
#-------------------------------------------------------------------------------
set -euo pipefail

VERSION="26.02.04"
URL_BASE="https://developer.download.nvidia.com/compute/nvidia-hpc-benchmarks/redist"
declare -A SHA256=(
    [mpich]=96833170b5b2d8be562472c026f60a23eff55faceb16a554841106369d9a3fee
    [openmpi]=3b87e7ca8dbb882812b81403d6fce1acac5333bb763cd1bede7a5c4b9c9c3aa4
)

prefix="${1:?usage: $0 <prefix> [<dir with the archives>]}"
from="${2:-}"
mkdir -p "${prefix}"
work="$(mktemp -d "${prefix}/.download.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

for mpi in mpich openmpi; do
    name="nvidia_hpc_benchmarks_${mpi}-linux-x86_64-${VERSION}-archive"
    tarball="${name}.tar.xz"
    if [ -d "${prefix}/${name}" ]; then
        echo "${name}: already installed"
        continue
    fi
    if [ -n "${from}" ] && [ -f "${from}/${tarball}" ]; then
        src="${from}/${tarball}"
    else
        src="${work}/${tarball}"
        echo "${name}: downloading"
        curl --retry 3 --retry-delay 5 -sSfL -o "${src}" \
            "${URL_BASE}/nvidia_hpc_benchmarks_${mpi}/linux-x86_64/${tarball}"
    fi
    echo "${SHA256[${mpi}]}  ${src}" | sha256sum -c --quiet - \
        || { echo "${tarball}: sha256 differs from the one this script pins" >&2; exit 1; }
    tar -xJf "${src}" -C "${work}"
    mv "${work}/${name}" "${prefix}/${name}"
    echo "${name}: installed"
done
