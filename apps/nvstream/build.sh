#!/bin/bash
#-------------------------------------------------------------------------------
# apps/nvstream/build.sh -- install the nvstream contract.  Nothing to build.
#
# NVIDIA-STREAM is the site's install of NVIDIA HPC-Benchmarks, bound into the
# container at run time (host_software: nvidia_hpc_benchmarks; GpuNodesPlan.md,
# D8): its license forbids putting it in an image.  So this image carries only
# app.d/, which names the binary at its mount, /opt/nvidia-hpc-benchmarks.
# apps/nvstream/contract-only says so to the image naming: no CPU or GPU
# target in the tag, since nothing here is compiled for one.
#-------------------------------------------------------------------------------
set -e
SCRIPTDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# build_common.cfg is the base image's (its contract: INSTALL_ROOT).
source /container/extras/build_common.cfg \
    || { echo "cannot locate the base image's build_common.cfg!!"; exit 1; }

app_src="${SCRIPTDIR}/app.d"
[ -f "${app_src}/app.yaml" ] \
    || { echo "no app contract at ${app_src} -- refusing to build an undrivable image"; exit 1; }
app_dst="${INSTALL_ROOT}/app.d/nvstream"
rm -rf "${app_dst}" && mkdir -p "${app_dst}"
cp -R "${app_src}/." "${app_dst}/"
chmod +x "${app_dst}/prepare" "${app_dst}/launch" "${app_dst}/extract" "${app_dst}/rank_run"
echo "installed app contract: ${app_dst}"
