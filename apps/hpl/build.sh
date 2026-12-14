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
# A prototype for the factory: xhpl-omp, the same HPL on an OpenMP-threaded
# OpenBLAS built here with the image's OWN compiler, so that its threads run
# on the compiler's OpenMP runtime -- the one an OpenMP app of this image
# already loads -- and follow OMP_NUM_THREADS, OMP_PROC_BIND and OMP_PLACES as
# the runner sets them.  The base's single-threaded OpenBLAS is built with the
# system gcc (factory Dockerfile, blaslibs), which is right for a serial
# library: it has no runtime to clash.  The question here is whether ranks x
# threads beats one rank a core, and whether each compiler can build OpenBLAS
# at all; if both answers are yes, the library belongs in the factory.
#
#   * the base's OpenBLAS version and its flags (DYNAMIC_ARCH, TARGET=GENERIC,
#     BLAS and CBLAS only), with USE_OPENMP=1 and LIBNAMESUFFIX=_omp (OpenBLAS adds no
#     underscore of its own: libopenblas_omp.so), so the
#     two libraries cannot be confused.
#   * NO_AFFINITY=1: the OpenMP runtime places the threads, not OpenBLAS.
#   * FC is named only because OpenBLAS probes it (the factory's note); the
#     system gfortran, since nvfortran and ifx draw options it rejects.
#   * icx assumes fast floating point unless told; -fp-model=precise.
#   * HPL_OMP_BLAS=0 skips it.  A compiler that cannot build it leaves the image
#     without xhpl-omp, says so in app.yaml, and prepare declines HPL_BLAS=omp.
#-------------------------------------------------------------------------------
HPL_OMP_BLAS="${HPL_OMP_BLAS:-1}"
omp_blas_status="not built (HPL_OMP_BLAS=0)"
omp_flag=""
if [ "${HPL_OMP_BLAS}" != "0" ]; then
    ob_ver="${OPENBLAS_VERSION:-0.3.30}"
    ob_src="${STAGE_DIR}/OpenBLAS-${ob_ver}"
    ob_prefix="${HPL_INSTALL_DIR}/openblas-omp"
    ob_opt=""
    case "${COMPILER_FAMILY}" in
        gcc*)   ob_cc="$(command -v gcc)" ;;
        oneapi) ob_cc="$(command -v icx)"; ob_opt="COMMON_OPT=-O2 -fp-model=precise" ;;
        nvhpc)  ob_cc="$(command -v nvc)" ;;
        aocc)   ob_cc="$(command -v clang)" ;;
        *)      ob_cc="" ;;
    esac

    # The flag that links the compiler's OpenMP runtime into xhpl-omp, probed
    # as apps/stream/build.sh does.
    printf '#include <omp.h>\nint main (void) { return omp_get_max_threads () > 0 ? 0 : 1; }\n' > ${STAGE_DIR}/ompprobe.c
    for flag in -qopenmp -fopenmp -mp; do
        ${MPICC} ${flag} -o ${STAGE_DIR}/ompprobe ${STAGE_DIR}/ompprobe.c >/dev/null 2>&1 && { omp_flag="${flag}"; break; }
    done
    rm -f ${STAGE_DIR}/ompprobe ${STAGE_DIR}/ompprobe.c

    if [ -z "${ob_cc}" ] || [ -z "${omp_flag}" ]; then
        omp_blas_status="not built: no C compiler or OpenMP flag for ${COMPILER_FAMILY}"
    else
        echo && echo "OpenBLAS ${ob_ver} with OpenMP, CC=${ob_cc} ${ob_opt}, xhpl-omp linked with ${omp_flag}"
        cd ${STAGE_DIR} && rm -rf ${ob_src}
        curl --retry 3 --retry-delay 5 -sSL \
            "https://github.com/OpenMathLib/OpenBLAS/releases/download/v${ob_ver}/OpenBLAS-${ob_ver}.tar.gz" | tar xz
        ob_flags=(DYNAMIC_ARCH=1 TARGET=GENERIC USE_OPENMP=1 USE_THREAD=1 NUM_THREADS=256
                  NO_AFFINITY=1 NO_LAPACK=1 NOFORTRAN=1 LIBNAMESUFFIX=_omp
                  CC="${ob_cc}" HOSTCC=/usr/bin/gcc FC=/usr/bin/gfortran)
        [ -n "${ob_opt}" ] && ob_flags+=("${ob_opt}")
        start=${SECONDS}
        if cd ${ob_src} \
           && env -u CFLAGS -u CXXFLAGS -u FFLAGS -u FCFLAGS -u F77FLAGS -u LDFLAGS -u CPATH -u LIBRARY_PATH \
                make --no-print-directory --jobs ${MAKE_J_PROCS:-$(nproc)} "${ob_flags[@]}" libs shared \
                > ${STAGE_DIR}/openblas-omp-make.log 2>&1 \
           && env -u CFLAGS -u CXXFLAGS -u FFLAGS -u FCFLAGS -u F77FLAGS -u LDFLAGS -u CPATH -u LIBRARY_PATH \
                make --no-print-directory "${ob_flags[@]}" PREFIX=${ob_prefix} install \
                >> ${STAGE_DIR}/openblas-omp-make.log 2>&1 \
           && [ -f ${ob_prefix}/lib/libopenblas_omp.so ]; then
            rm -f ${ob_prefix}/lib/*.a
            echo "OpenBLAS with OpenMP built in $(( SECONDS - start )) s"
            # HPL again, on it: the same Make.container but for the library.
            sed -e "s|^ARCH .*|ARCH         = container-omp|" \
                -e "s|^LAdir .*|LAdir        = ${ob_prefix}/lib|" \
                -e "s|^LAinc .*|LAinc        = -I${ob_prefix}/include|" \
                -e "s|-lopenblas\$|-lopenblas_omp|" \
                -e "s|^LINKFLAGS .*|LINKFLAGS    = \$(CCFLAGS) ${omp_flag}|" \
                ${HPL_SRC}/Make.container > ${HPL_SRC}/Make.container-omp
            cd ${HPL_SRC}
            make --no-print-directory arch=container-omp > ${STAGE_DIR}/hpl-omp-make.log 2>&1 \
                || { tail -n 50 ${STAGE_DIR}/hpl-omp-make.log; echo "xhpl-omp failed to build"; exit 1; }
            cp ${HPL_SRC}/bin/container-omp/xhpl ${HPL_INSTALL_DIR}/bin/xhpl-omp
            ln -sf ${HPL_INSTALL_DIR}/bin/xhpl-omp ${INSTALL_ROOT}/bin/xhpl-omp
            echo "xhpl-omp's BLAS and OpenMP runtimes (one runtime is the point):"
            ldd ${HPL_INSTALL_DIR}/bin/xhpl-omp | grep -E -i 'blas|omp' || true
            omp_blas_status="built with ${ob_cc##*/} (${COMPILER_FAMILY}), OpenMP runtime: $(ldd ${HPL_INSTALL_DIR}/bin/xhpl-omp | grep -E -o 'lib(gomp|iomp5|omp|nvomp)\.so[.0-9]*' | sort -u | tr '\n' ' ')"
        else
            tail -n 60 ${STAGE_DIR}/openblas-omp-make.log
            echo "OpenBLAS with OpenMP did NOT build with ${ob_cc}; this image gets no xhpl-omp"
            omp_blas_status="FAILED to build with ${ob_cc##*/} (${COMPILER_FAMILY})"
        fi
        cd ${STAGE_DIR} && rm -rf ${ob_src}
    fi
fi
echo "OpenBLAS with OpenMP: ${omp_blas_status}"

#-------------------------------------------------------------------------------
# The app contract (APP_CONTRACT.md), from beside this script.
#-------------------------------------------------------------------------------
app_src="${SCRIPTDIR}/app.d"
[ -f "${app_src}/app.yaml" ] \
    || { echo "no app contract at ${app_src} -- refusing to build an undrivable image"; exit 1; }
app_dst="${INSTALL_ROOT}/app.d/hpl"
rm -rf "${app_dst}" && mkdir -p "${app_dst}"
cp -R "${app_src}/." "${app_dst}/"
chmod +x "${app_dst}/prepare" "${app_dst}/launch" "${app_dst}/extract"
sed -i -e "s/@OPENBLAS_VERSION@/${OPENBLAS_VERSION:-unknown}/g" \
       -e "s|@OMP_BLAS_STATUS@|${omp_blas_status}|g" "${app_dst}/app.yaml"
app_record_flags "${app_dst}/app.yaml" "${MARCH_FLAGS}" "${OPT_FLAGS}" \
    "$([ -x "${INSTALL_ROOT}/bin/xhpl-omp" ] && echo "${omp_flag}")"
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

    # And xhpl-omp, if there is one: 2 ranks x 2 threads.
    if [ -x "${INSTALL_ROOT}/bin/xhpl-omp" ]; then
        rm -rf ${smoke} && mkdir -p ${smoke}
        HPL_BLAS=omp HPL_BIN_DIR=${INSTALL_ROOT}/bin HPCRUN_SCALE=smoke HPCRUN_RANKS=2 "${app_dst}/prepare" "${smoke}"
        cd ${smoke}
        echo && echo "smoke run: xhpl-omp, 2 ranks x 2 threads"
        OMP_NUM_THREADS=2 mpiexec -n 2 ${mpiexec_args} ${HPL_INSTALL_DIR}/bin/xhpl-omp > app.out 2>&1 \
            || { cat app.out; echo "xhpl-omp smoke run failed"; exit 1; }
        "${app_dst}/extract" "${smoke}" | tee extract.kv
        grep -q '^valid=true$' extract.kv || { cat app.out; echo "xhpl-omp smoke run did not pass its check"; exit 1; }
    fi
fi

cd ${STAGE_DIR} && rm -rf ${HPL_SRC}
exit 0
