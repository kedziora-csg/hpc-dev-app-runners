#!/usr/bin/env bash

set -e

#-------------------------------------------------------------------------bh-
# Common Configuration Environment:

# build_common.cfg is the base image's (its contract: INSTALL_ROOT, STAGE_DIR),
# not this directory's.  This script arrives from apps/hpl/ in the build
# context of apps/Dockerfile.
SCRIPTDIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
source /container/extras/build_common.cfg \
    || { echo "cannot locate the base image's build_common.cfg!!"; exit 1; }
#-------------------------------------------------------------------------eh-

#-------------------------------------------------------------------------------
# HPL -- netlib's High-Performance Linpack 2.3, on the base image's OpenBLAS.
#
# The base's OpenBLAS (CONTRACT.md section 4: OPENBLAS_ROOT, -lopenblas,
# cblas.h) is DYNAMIC_ARCH and single-threaded, so this is an MPI-only HPL:
# one rank a core, no OpenMP.  HPL calls BLAS through CBLAS (HPL_CALL_CBLAS),
# which OpenBLAS provides, so no Fortran is involved.
#
# HPL reads ./HPL.dat from the current directory; apps/hpl/app.d/prepare writes
# one per cell.  Its time is in DGEMM, chosen by OpenBLAS from CPUID when the
# library loads -- so the compiler and -march= of this build reach only HPL's
# own code (panel factorization, swaps), a small part of the run.
#-------------------------------------------------------------------------------

HPL_VERSION="${HPL_VERSION:-2.3}"
HPL_URL="${HPL_URL:-https://www.netlib.org/benchmark/hpl/hpl-${HPL_VERSION}.tar.gz}"
HPL_SRC="${STAGE_DIR}/hpl-${HPL_VERSION}"
HPL_INSTALL_DIR="${INSTALL_ROOT}/hpl/${HPL_VERSION}"

# Post-build smoke run, as hpcg's: tiny, proves it launches and passes its own
# check.  apps/Dockerfile sets HPCG_RUN=0 for every app; HPL_RUN follows it.
HPL_RUN="${HPL_RUN:-${HPCG_RUN:-1}}"
NRANKS="${NRANKS:-4}"

MPICC="${MPICC:-mpicc}"
which ${MPICC} >/dev/null 2>&1 \
    || { echo "no ${MPICC} found -- is this an MPI image?"; exit 1; }

[ -n "${OPENBLAS_ROOT:-}" ] && [ -d "${OPENBLAS_ROOT}" ] \
    || { echo "OPENBLAS_ROOT is unset or missing -- the base's contract promises it"; exit 1; }
la_dir="$(dirname "$(ls -d ${OPENBLAS_ROOT}/lib*/libopenblas.so 2>/dev/null | head -1)")"
[ -f "${la_dir}/libopenblas.so" ] \
    || { echo "no libopenblas.so under ${OPENBLAS_ROOT}"; exit 1; }
[ -f "${OPENBLAS_ROOT}/include/cblas.h" ] \
    || { echo "no cblas.h under ${OPENBLAS_ROOT}/include"; exit 1; }

# APP_MARCH_FLAGS: the cluster's target for this app (apps/Dockerfile).
MARCH_FLAGS="${APP_MARCH_FLAGS:-${MARCH_FLAGS}}"
source "${SCRIPTDIR}/../lib/flags.sh" \
    || { echo "cannot source apps/lib/flags.sh -- build from the repository's apps/"; exit 1; }
OPT_FLAGS="$(app_opt_flags "${SCRIPTDIR}/flags")" || exit 1

echo "HPL         : ${HPL_VERSION}, CBLAS on OpenBLAS ${OPENBLAS_VERSION:-?} (${la_dir})"
echo "OPT_FLAGS   : ${OPT_FLAGS:-<none>}"
echo "MARCH_FLAGS : ${MARCH_FLAGS:-<unset, using compiler default>}"

#-------------------------------------------------------------------------------
# Fetch
#-------------------------------------------------------------------------------
mkdir -p ${STAGE_DIR}
rm -rf ${HPL_SRC}
cd ${STAGE_DIR}
echo "downloading ${HPL_URL} ..."
curl --retry 3 --retry-delay 5 -sSL "${HPL_URL}" | tar xz
[ -d "${HPL_SRC}" ] || { echo "unexpected tarball layout; got: $(ls -d ${STAGE_DIR}/hpl* 2>/dev/null)"; exit 1; }

#-------------------------------------------------------------------------------
# Configure: HPL's own Make.<arch>, not its autoconf, which hunts for a
# Fortran BLAS.  The MPI wrapper brings MPI, so MPdir/MPinc/MPlib stay empty.
# OpenBLAS's directory goes into the rpath: nothing else in the image puts it
# on the loader's path.
#-------------------------------------------------------------------------------
cat > ${HPL_SRC}/Make.container <<MAKE
SHELL        = /bin/sh
CD           = cd
CP           = cp
LN_S         = ln -fs
MKDIR        = mkdir -p
RM           = /bin/rm -f
TOUCH        = touch
ARCH         = container
TOPdir       = ${HPL_SRC}
INCdir       = \$(TOPdir)/include
BINdir       = \$(TOPdir)/bin/\$(ARCH)
LIBdir       = \$(TOPdir)/lib/\$(ARCH)
HPLlib       = \$(LIBdir)/libhpl.a
MPdir        =
MPinc        =
MPlib        =
LAdir        = ${la_dir}
LAinc        = -I${OPENBLAS_ROOT}/include
LAlib        = -L\$(LAdir) -Wl,-rpath,\$(LAdir) -lopenblas
F2CDEFS      =
HPL_INCLUDES = -I\$(INCdir) -I\$(INCdir)/\$(ARCH) \$(LAinc) \$(MPinc)
HPL_LIBS     = \$(HPLlib) \$(LAlib) \$(MPlib) -lm
HPL_OPTS     = -DHPL_CALL_CBLAS
HPL_DEFS     = \$(F2CDEFS) \$(HPL_OPTS) \$(HPL_INCLUDES)
CC           = ${MPICC}
CCNOOPT      = \$(HPL_DEFS) -O0
CCFLAGS      = \$(HPL_DEFS) ${OPT_FLAGS} ${MARCH_FLAGS}
LINKER       = ${MPICC}
LINKFLAGS    = \$(CCFLAGS)
ARCHIVER     = ar
ARFLAGS      = r
RANLIB       = echo
MAKE

echo && echo "--- Make.container ---" && cat ${HPL_SRC}/Make.container && echo

# CCNOOPT builds HPL_dlamch.c, which finds the machine epsilon by watching
# rounding happen, and must not be optimized.  HPL leaves it without -O, which
# gcc reads as -O0 and icx as -O2: under icx, eps came out 0, every residual
# inf, every check FAILED (checked 2026-12-14).  Hence -O0, stated.
#
# HPL's makefiles are not safe in parallel; it builds in under a minute.
cd ${HPL_SRC}
make --no-print-directory arch=container
[ -x "${HPL_SRC}/bin/container/xhpl" ] || { echo "build produced no bin/container/xhpl"; exit 1; }

#-------------------------------------------------------------------------------
# Install: no `make install`, so by hand, with HPL's sample HPL.dat beside it.
#-------------------------------------------------------------------------------
mkdir -p ${HPL_INSTALL_DIR}/bin ${INSTALL_ROOT}/bin
cp ${HPL_SRC}/bin/container/xhpl ${HPL_SRC}/bin/container/HPL.dat ${HPL_INSTALL_DIR}/bin/
ln -sf ${HPL_INSTALL_DIR}/bin/xhpl ${INSTALL_ROOT}/bin/xhpl

#-------------------------------------------------------------------------------
# The app contract (APP_CONTRACT.md), from beside this script.
#-------------------------------------------------------------------------------
app_src="${SCRIPTDIR}/app.d"
[ -f "${app_src}/app.yaml" ] \
    || { echo "no app contract at ${app_src} -- refusing to build an undrivable image"; exit 1; }
app_dst="${INSTALL_ROOT}/app.d/hpl"
rm -rf "${app_dst}" && mkdir -p "${app_dst}"
cp -R "${app_src}/." "${app_dst}/"
chmod +x "${app_dst}/prepare" "${app_dst}/extract"
sed -i "s/@OPENBLAS_VERSION@/${OPENBLAS_VERSION:-unknown}/g" "${app_dst}/app.yaml"
app_record_flags "${app_dst}/app.yaml" "${MARCH_FLAGS}" "${OPT_FLAGS}"
echo "installed app contract: ${app_dst} (march: ${MARCH_FLAGS:-compiler default})"

echo && echo "installed:" && ls -l ${HPL_INSTALL_DIR}/bin/
report_cpu_features ${HPL_INSTALL_DIR}/bin/xhpl 2>/dev/null || ldd ${HPL_INSTALL_DIR}/bin/xhpl || true

#-------------------------------------------------------------------------------
# Smoke run through the contract's own prepare: a small N, its residual check.
#-------------------------------------------------------------------------------
if [ "${HPL_RUN}" != "0" ]; then
    case "${MPI_FAMILY}" in
        "openmpi"*) mpiexec_args="--map-by :OVERSUBSCRIBE" ;;
        "mpich"*)   export MPIR_CVAR_ENABLE_GPU=0; mpiexec_args="" ;;
        *)          mpiexec_args="" ;;
    esac
    smoke="${STAGE_DIR}/hpl-smoke"
    rm -rf ${smoke} && mkdir -p ${smoke}
    HPCRUN_SCALE=smoke HPCRUN_RANKS=${NRANKS} "${app_dst}/prepare" "${smoke}"
    cd ${smoke}
    echo && echo "smoke run: ${NRANKS} rank(s)"
    mpiexec -n ${NRANKS} ${mpiexec_args} ${HPL_INSTALL_DIR}/bin/xhpl > app.out 2>&1 \
        || { cat app.out; echo "HPL smoke run failed"; exit 1; }
    "${app_dst}/extract" "${smoke}" | tee extract.kv
    grep -q '^valid=true$' extract.kv || { cat app.out; echo "HPL smoke run did not pass its check"; exit 1; }
fi

cd ${STAGE_DIR} && rm -rf ${HPL_SRC}
exit 0
