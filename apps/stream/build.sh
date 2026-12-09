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
# Four binaries, two kinds by two sizes; the contract's launch hook picks:
#   stream_mpi           McCalpin's source, unmodified (fetched, sha256-checked)
#   stream_mpi.tuned     the same with -DTUNED and stream_tuned.c's kernels in
#                        place of its stubs: McCalpin's loops with OpenMP's
#                        nontemporal clause, asking for streaming stores.
#                        Whether a compiler honours it is the result: the
#                        non-temporal stores of each kernel are counted into app.yaml
#                        as built_findings.  "Tuned STREAM" results.
#   (each also .smoke)   STREAM_SMALL elements, for HPCRUN_SCALE=smoke
# The array size is a compile-time define: STREAM_LARGE elements an array
# (default 1e9: 8 GiB, 24 GiB for three, spread over every rank of the job;
# four times the L3 of up to 8 Derecho nodes), STREAM_SMALL (4e6) for smoke.
#
# Compile flags: the optimization flags are apps/stream/flags, by
# COMPILER_FAMILY (apps/lib/flags.sh); the target is APP_MARCH_FLAGS, from
# the cluster's images.march; the OpenMP flag is probed.  The installed
# app.yaml records them as built_with_flags, built_with_march and
# built_with_openmp, and each binary's -D defines as built_with_defines.
#-------------------------------------------------------------------------------
source "${SCRIPTDIR}/../lib/flags.sh" \
    || { echo "cannot source apps/lib/flags.sh -- build from the repository's apps/"; exit 1; }
STREAM_VERSION="5.10-mpi1.8"
STREAM_URL="${STREAM_URL:-https://www.cs.virginia.edu/stream/FTP/Code/Versions/stream_mpi.c}"
STREAM_SHA256="${STREAM_SHA256:-2d1e0afd2f0906f510587fa4e297aca8b93cdc7516bd78e2b83f413694c2a9be}"
STREAM_LARGE="${STREAM_LARGE:-1000000000}"
STREAM_SMALL="${STREAM_SMALL:-4000000}"
STREAM_NTIMES="${STREAM_NTIMES:-20}"
PREFIX="${INSTALL_ROOT}/stream/${STREAM_VERSION}"

MPICC="${MPICC:-mpicc}"
command -v ${MPICC} >/dev/null 2>&1 || { echo "no ${MPICC} -- is this an MPI image?"; exit 1; }

# The OpenMP flag by probing, as apps/hpcg/build.sh does: -qopenmp (Intel),
# -fopenmp (gcc, clang, and nvhpc as an alias), -mp (nvhpc).  -qopenmp goes
# first because icx takes -fopenmp too, and compiles the directives
# differently under it.  Both link the same runtime (libiomp5); the
# difference is when the parallel region is outlined.  -fopenmp is clang's
# front end, which outlines it before optimisation (.omp_outlined), so the
# loop's simd clauses never reach Intel's vectorizer; -qopenmp adds
# -fopenmp-late-outline, which keeps the loop in place through Intel's
# optimiser and outlines it afterwards (.extracted).  Under -fopenmp, icx
# 2026.1 ignores the nontemporal clause; under -qopenmp it honours it
# (checked 2026-12-08).  gcc, clang and nvc refuse -qopenmp outright.
mkdir -p "${STAGE_DIR}" && cd "${STAGE_DIR}"
openmp_flag=""
cat > stream_ompprobe.c <<'EOF'
#include <omp.h>
int main (void) { return omp_get_max_threads () > 0 ? 0 : 1; }
EOF
for flag in -qopenmp -fopenmp -mp; do
    if ${MPICC} ${flag} -o stream_ompprobe stream_ompprobe.c >/dev/null 2>&1; then
        openmp_flag="${flag}"; break
    fi
done
rm -f stream_ompprobe stream_ompprobe.c
[ -n "${openmp_flag}" ] || { echo "no working OpenMP flag -- STREAM would be one thread a rank, refusing"; exit 1; }

# The app image's target, not the base's (apps/Dockerfile): -march= for most
# compilers, -tp= for nvhpc.
MARCH_FLAGS="${APP_MARCH_FLAGS:-${MARCH_FLAGS}}"
OPT_FLAGS="$(app_opt_flags "${SCRIPTDIR}/flags")" || exit 1
echo "STREAM      : stream_mpi.c ${STREAM_VERSION}, ${STREAM_LARGE} and ${STREAM_SMALL} elements, NTIMES=${STREAM_NTIMES}"
echo "compiler    : ${COMPILER_FAMILY:-unknown family}"
echo "OPT_FLAGS   : ${OPT_FLAGS:-<none>}"
echo "OpenMP flag : ${openmp_flag}"
echo "MARCH_FLAGS : ${MARCH_FLAGS:-<unset, using compiler default>}"

curl --retry 3 --retry-delay 5 -sSfL -o stream_mpi.c "${STREAM_URL}"
echo "${STREAM_SHA256}  stream_mpi.c" | sha256sum -c - \
    || { echo "stream_mpi.c is not the file this recipe was written against"; exit 1; }

# The tuned source: McCalpin's TUNED hook, with stream_tuned.c in place of
# the stub kernels.  Checked, so an upstream change cannot silently build
# the stubs.
awk -v inc="${SCRIPTDIR}/stream_tuned.c" '
    /\/\* stubs for "tuned" versions of the kernels \*\// { print "#include \"" inc "\""; skip = 1; next }
    /\/\* end of stubs for the "tuned" versions of the kernels \*\// { skip = 0; next }
    !skip' stream_mpi.c > stream_mpi_tuned.c
grep -q 'stream_tuned.c' stream_mpi_tuned.c && ! grep -q 'tuned_STREAM_Copy()$' stream_mpi_tuned.c \
    || { echo "stream_mpi.c's TUNED stubs were not replaced -- did upstream change?"; exit 1; }

# Does the compiler take OpenMP's nontemporal clause?  One that rejects it
# (nvc 26.5) builds the tuned kernels without it, and app.yaml says so: that
# is a finding about the compiler, not a reason to have no image.
tuned_nontemporal=accepted
nt_defs=""
cat > stream_ntprobe.c <<'EOF'
void f (double *restrict d, const double *restrict s, long n)
{
    long j;
#pragma omp parallel for simd nontemporal(d)
    for (j = 0; j < n; j++) d[j] = s[j];
}
EOF
if ! ${MPICC} ${OPT_FLAGS} ${MARCH_FLAGS} ${openmp_flag} -c -o stream_ntprobe.o stream_ntprobe.c; then
    tuned_nontemporal=rejected
    nt_defs="-DSTREAM_NO_NONTEMPORAL"
    echo "the compiler rejects OpenMP's nontemporal clause: tuned kernels built without it"
fi
rm -f stream_ntprobe.c stream_ntprobe.o

mkdir -p "${PREFIX}/bin" "${INSTALL_ROOT}/bin"
defines_record=()
for kind in standard tuned; do
    for size in large small; do
        src=stream_mpi.c; name=stream_mpi; defs=""
        [ ${kind} = tuned ] && { src=stream_mpi_tuned.c; name=stream_mpi.tuned; defs="-DTUNED${nt_defs:+ ${nt_defs}}"; }
        n="${STREAM_LARGE}"
        [ ${size} = small ] && { n="${STREAM_SMALL}"; name="${name}.smoke"; }
        defs="${defs:+${defs} }-DSTREAM_ARRAY_SIZE=${n} -DNTIMES=${STREAM_NTIMES}"
        ${MPICC} ${OPT_FLAGS} ${MARCH_FLAGS} ${openmp_flag} ${defs} \
            -o "${PREFIX}/bin/${name}" "${src}" -lm
        defines_record+=("${name}=${defs}")
        ln -sf "${PREFIX}/bin/${name}" "${INSTALL_ROOT}/bin/${name}"
        echo "built ${PREFIX}/bin/${name}"
    done
done
# What the compiler made of the request: the non-temporal store
# instructions in each tuned kernel, in any form -- vmovntpd, but also
# vmovntps (icx's Copy: a bit copy needs no double type) and movntsd for a
# loop's scalar head and tail -- counted
# counted in the functions named for it -- the compilers outline OpenMP
# regions as tuned_STREAM_Copy.extracted, tuned_STREAM_Copy._omp_fn.0 and
# the like -- and not in the whole binary, where a library memcpy has its
# own (icx's __intel_avx_rep_memcpy does).  Recorded, not enforced: a tuned
# binary with none is the standard kernels under the tuned label, and the
# record is how a result says so.
tuned_nt_stores="unchecked"
if command -v objdump >/dev/null 2>&1; then
    tuned_nt_stores="$(objdump -d "${PREFIX}/bin/stream_mpi.tuned" | awk '
        /^[0-9a-f]+ <.*>:$/ {
            fn = ""
            if (match($0, /tuned_STREAM_(Copy|Scale|Add|Triad)/))
                fn = substr($0, RSTART + 13, RLENGTH - 13)
        }
        fn != "" && /[[:space:]]v?movnt/ { n[fn]++ }
        END { printf "copy=%d scale=%d add=%d triad=%d",
                     n["Copy"], n["Scale"], n["Add"], n["Triad"] }')"
else
    echo "no objdump: the tuned kernels' streaming stores are not counted"
fi
echo "stream_mpi.tuned: nontemporal clause ${tuned_nontemporal}; non-temporal stores by kernel ${tuned_nt_stores}"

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
app_record_flags "${app_dst}/app.yaml" "${MARCH_FLAGS}" "${OPT_FLAGS}" "${openmp_flag}"
app_record_defines "${app_dst}/app.yaml" "${defines_record[@]}"
printf 'built_findings:\n  tuned_nontemporal: %s\n  tuned_nt_stores: "%s"\n' \
    "${tuned_nontemporal}" "${tuned_nt_stores}" >> "${app_dst}/app.yaml"
echo "installed app contract: ${app_dst}"

rm -f "${STAGE_DIR}/stream_mpi.c" "${STAGE_DIR}/stream_mpi_tuned.c"
exit 0
