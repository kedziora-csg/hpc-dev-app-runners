#!/usr/bin/env bash

set -e

#-------------------------------------------------------------------------bh-
SCRIPTDIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
source /container/extras/build_common.cfg \
    || { echo "cannot locate the base image's build_common.cfg!!"; exit 1; }
#-------------------------------------------------------------------------eh-

#-------------------------------------------------------------------------------
# stream -- McCalpin's STREAM, the MPI version (stream_mpi.c, revision 1.8,
# the 5.10 kernels), with OpenMP inside each rank.
#
# The CPU half of the node-type comparison in GpuNodesPlan.md, step 4:
# NVIDIA-STREAM is McCalpin's kernels on the GPU, so McCalpin's own code on
# the CPU gives the closer comparison.
#
# Why stream_mpi.c and not stream.c: hpcrun launches every cell under the
# MPI launcher.  stream.c run as N ranks is N unsynchronised copies writing
# into one app.out; stream_mpi.c distributes the arrays across the ranks,
# puts an MPI_Barrier around every kernel, and has rank 0 report one
# aggregate rate.  One rank a node with OMP_NUM_THREADS over every core is
# the run rules' configuration; ranks per NUMA domain or per L3 are the same
# binary under another placement.
#
# The array size is a compile-time define in both, so two sizes are built
# and the contract's launch hook picks one:
#   stream_mpi        STREAM_LARGE elements a array (default 1e9: 8 GiB,
#                     24 GiB for the three), distributed over every rank of
#                     the job.  Four times the L3 of up to 8 Derecho nodes.
#   stream_mpi.smoke  STREAM_SMALL (default 4e6), for HPCRUN_SCALE=smoke.
# The source is McCalpin's, unmodified, fetched and checked by sha256.
#-------------------------------------------------------------------------------
STREAM_VERSION="5.10-mpi1.8"
STREAM_URL="${STREAM_URL:-https://www.cs.virginia.edu/stream/FTP/Code/Versions/stream_mpi.c}"
STREAM_SHA256="${STREAM_SHA256:-2d1e0afd2f0906f510587fa4e297aca8b93cdc7516bd78e2b83f413694c2a9be}"
STREAM_LARGE="${STREAM_LARGE:-1000000000}"
STREAM_SMALL="${STREAM_SMALL:-4000000}"
STREAM_NTIMES="${STREAM_NTIMES:-20}"
PREFIX="${INSTALL_ROOT}/stream/${STREAM_VERSION}"

MPICC="${MPICC:-mpicc}"
command -v ${MPICC} >/dev/null 2>&1 || { echo "no ${MPICC} -- is this an MPI image?"; exit 1; }

# The OpenMP flag by probing, as apps/hpcg/build.sh does: -fopenmp (gcc,
# clang, and nvhpc as an alias), -mp (nvhpc), -qopenmp (Intel).
mkdir -p "${STAGE_DIR}" && cd "${STAGE_DIR}"
openmp_flag=""
cat > stream_ompprobe.c <<'EOF'
#include <omp.h>
int main (void) { return omp_get_max_threads () > 0 ? 0 : 1; }
EOF
for flag in -fopenmp -mp -qopenmp; do
    if ${MPICC} ${flag} -o stream_ompprobe stream_ompprobe.c >/dev/null 2>&1; then
        openmp_flag="${flag}"; break
    fi
done
rm -f stream_ompprobe stream_ompprobe.c
[ -n "${openmp_flag}" ] || { echo "no working OpenMP flag -- STREAM would be one thread a rank, refusing"; exit 1; }

# The app image's target, not the base's (apps/Dockerfile): -march= for most
# compilers, -tp= for nvhpc.
MARCH_FLAGS="${APP_MARCH_FLAGS:-${MARCH_FLAGS}}"
echo "STREAM      : stream_mpi.c ${STREAM_VERSION}, ${STREAM_LARGE} and ${STREAM_SMALL} elements, NTIMES=${STREAM_NTIMES}"
echo "OpenMP flag : ${openmp_flag}"
echo "MARCH_FLAGS : ${MARCH_FLAGS:-<unset, using compiler default>}"

curl --retry 3 --retry-delay 5 -sSfL -o stream_mpi.c "${STREAM_URL}"
echo "${STREAM_SHA256}  stream_mpi.c" | sha256sum -c - \
    || { echo "stream_mpi.c is not the file this recipe was written against"; exit 1; }

mkdir -p "${PREFIX}/bin"
# -O3 and the target only.  No -ffast-math and no streaming-store flags: the
# point is what each compiler makes of the plain kernels.
for size in large small; do
    case ${size} in
        large) n="${STREAM_LARGE}"; exe="${PREFIX}/bin/stream_mpi" ;;
        small) n="${STREAM_SMALL}"; exe="${PREFIX}/bin/stream_mpi.smoke" ;;
    esac
    ${MPICC} -O3 ${MARCH_FLAGS} ${openmp_flag} \
        -DSTREAM_ARRAY_SIZE="${n}" -DNTIMES="${STREAM_NTIMES}" \
        -o "${exe}" stream_mpi.c -lm
    echo "built ${exe}"
done
mkdir -p "${INSTALL_ROOT}/bin"
ln -sf "${PREFIX}/bin/stream_mpi"       "${INSTALL_ROOT}/bin/stream_mpi"
ln -sf "${PREFIX}/bin/stream_mpi.smoke" "${INSTALL_ROOT}/bin/stream_mpi.smoke"

app_src="${SCRIPTDIR}/app.d"
[ -f "${app_src}/app.yaml" ] \
    || { echo "no app contract at ${app_src} -- refusing to build an undrivable image"; exit 1; }
app_dst="${INSTALL_ROOT}/app.d/stream"
rm -rf "${app_dst}" && mkdir -p "${app_dst}"
cp -R "${app_src}/." "${app_dst}/"
sed -i -e "s/@STREAM_VERSION@/${STREAM_VERSION}/g" \
       -e "s/@STREAM_LARGE@/${STREAM_LARGE}/g" \
       -e "s/@STREAM_SMALL@/${STREAM_SMALL}/g" "${app_dst}/app.yaml" "${app_dst}/prepare"
chmod +x "${app_dst}/prepare" "${app_dst}/launch" "${app_dst}/extract"
printf 'built_with_march: "%s"\n' "${MARCH_FLAGS:-compiler default}" >> "${app_dst}/app.yaml"
echo "installed app contract: ${app_dst}"

rm -f "${STAGE_DIR}/stream_mpi.c"
exit 0
