#!/bin/bash
#-------------------------------------------------------------------------------
# test_app_contract.sh -- run every contract in the repository against a stub
# launcher, with no cluster, no container and no MPI.  They live in two places:
# apps/<app>/app.d/ for the apps this repository builds on the base images, and
# tests/fixtures/app.d/ for a copy of what the base images carry (OSU, from
# NCAR/hpc-dev-container-factory's scripts/app.d/osu/), which is what this
# suite holds the factory's images to.
#
#     ./test_app_contract.sh
#
# The stub launcher just execs its arguments, so the hooks run as themselves on
# the host.  That is enough to check the things that actually break: that
# app.yaml declares what the runner reads, that prepare writes into the run
# directory and nowhere else, that extract turns a captured output file into
# `key=value`, and that a missing or unreadable output is a MISSING METRIC
# rather than a failure.
#
# Adding an app should add a case here and change nothing else.  If it forces an
# edit to app_contract.sh or to the PBS runner, the contract has failed.
#-------------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${HERE}/../.."
. "${HERE}/../lib/probe_topology.sh"  || { echo "cannot source probe_topology.sh"; exit 1; }
. "${HERE}/../lib/app_contract.sh"    || { echo "cannot source app_contract.sh"; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT

# One directory of every contract, as /container/app.d/ would hold them.
APPD="${TMP}/app.d"; mkdir -p "${APPD}"
for d in "${HERE}"/fixtures/app.d/*/ "${ROOT}"/apps/*/app.d/; do
    [ -f "${d}/app.yaml" ] || continue
    name="$(sed -n 's/^app:[[:space:]]*//p' "${d}/app.yaml" | head -1)"
    ln -s "$(cd "${d}" && pwd)" "${APPD}/${name}"
done
[ -n "$(ls "${APPD}")" ] || { echo "  SKIP  no app contracts under ${ROOT}"; exit 0; }
pass=0 fail=0

# A launcher that runs things on the host instead of inside a container.
LAUNCH="${TMP}/launch-stub"
cat > "${LAUNCH}" <<'STUB'
#!/bin/bash
exec "$@"
STUB
chmod +x "${LAUNCH}"

ok   () { echo "  ok    $1"; pass=$((pass + 1)); }
bad  () { echo "  FAIL  $1"; shift; [ $# -gt 0 ] && printf '        %s\n' "$@"; fail=$((fail + 1)); }
want () { # want <description> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected: $2" "got:      $3"; fi
}
has  () { # has <description> <file> <key=value>
    if grep -qxF "$3" "$2" 2>/dev/null; then ok "$1"
    else bad "$1" "no '$3' in $2" "$(sed 's/^/          /' "$2" 2>/dev/null)"; fi
}

# Every app is resolved through HPCRUN_APP_DIR, which is also the development
# override the runner offers -- so this exercises that path too.
export HPCRUN_APP_DIR="${APPD}"
load_topology ""            # built-in fallback: Derecho geometry

echo "app contract"
echo

#-- every contract declares what the runner reads ------------------------------
for d in "${APPD}"/*/; do
    app="$(basename "${d}")"
    [ -f "${d}/app.yaml" ] || continue
    out="${TMP}/${app}"; mkdir -p "${out}"
    if app_resolve "${app}" "${LAUNCH}" "${out}" 2>"${TMP}/err"; then
        if [ -n "${APP_NAME}" ] && [ -n "${APP_BINARY}" ]; then
            ok "${app}: app.yaml declares name and binary (${APP_NAME}, ${APP_VERSION:-no version})"
        else
            bad "${app}: app.yaml is missing name or binary"
        fi
        [ -f "${out}/app.yaml" ] && ok "${app}: app.yaml copied into the results directory" \
                                 || bad "${app}: app.yaml was not copied for provenance"
        [ "${APP_DIR_OVERRIDE}" = true ] && ok "${app}: HPCRUN_APP_DIR is recorded as an override" \
                                         || bad "${app}: override not flagged"
    else
        bad "${app}: app_resolve failed" "$(cat "${TMP}/err")"
    fi
done

#-- hpcg: prepare writes an input file, extract reads a report -----------------
echo
app_resolve hpcg "${LAUNCH}" "${TMP}/hpcg" >/dev/null 2>&1
run="${TMP}/hpcg/run"; mkdir -p "${run}"
app_export_geometry "${run}" ccd 2 32 16 8

if app_prepare "${run}"; then
    ok "hpcg: prepare accepted the cell"
    if [ -f "${run}/hpcg.dat" ]; then
        want "hpcg: prepare sized the local problem from HPCRUN_TARGET_SECONDS" \
             "60" "$(sed -n 4p "${run}/hpcg.dat")"
        nx="$(awk 'NR==3{print $1}' "${run}/hpcg.dat")"
        [ $(( nx % 8 )) -eq 0 ] && ok "hpcg: nx=${nx} is a multiple of 8, as HPCG requires" \
                                || bad "hpcg: nx=${nx} is not a multiple of 8"
    else
        bad "hpcg: prepare wrote no hpcg.dat"
    fi
    # nothing outside the run directory
    [ -z "$(find "${TMP}/hpcg" -maxdepth 1 -newer "${LAUNCH}" -name 'hpcg.dat')" ] \
        && ok "hpcg: prepare wrote only inside HPCRUN_RUNDIR" \
        || bad "hpcg: prepare wrote outside HPCRUN_RUNDIR"
else
    bad "hpcg: prepare declined a cell it should accept"
fi

# A smoke-scale cell must be seconds, not a minute -- this is what keeps CI cheap.
# Set for the prepare call, not as a prefix to app_export_geometry: what a
# function exports from a prefix assignment outlives the call in bash 3.2 and
# not in bash 5.3, so a prefix would leave app_prepare a different scale on each.
scale_was="${HPCRUN_SCALE}"
export HPCRUN_SCALE=smoke
app_export_geometry "${run}" ccd 2 32 16 8
rm -f "${run}/hpcg.dat"; app_prepare "${run}" >/dev/null 2>&1
export HPCRUN_SCALE="${scale_was}"
want "hpcg: HPCRUN_SCALE=smoke shortens the run" "5" "$(sed -n 4p "${run}/hpcg.dat")"

# extract against a real captured report
cat > "${run}/HPCG-Benchmark_3.1_test.txt" <<'REPORT'
HPCG-Benchmark
version=3.1
Benchmark Time Summary::Total=60.0429
Final Summary::Reference version of ComputeMG used and number of threads greater than 1=Performance results are severely suboptimal
Final Summary::HPCG result is VALID with a GFLOP/s rating of=77.0017
REPORT
app_extract "${run}" "${TMP}/hpcg.kv"
has "hpcg: extract reports the figure of merit"   "${TMP}/hpcg.kv" "gflops=77.0017"
has "hpcg: extract reports HPCG's own verdict"    "${TMP}/hpcg.kv" "valid=true"
has "hpcg: extract reports the app's own timer"   "${TMP}/hpcg.kv" "app_time_s=60.0429"
has "hpcg: extract flags the unoptimised threaded kernels" \
                                                  "${TMP}/hpcg.kv" "reference_kernels=threaded"

# 'is VALID' must not match 'is INVALID' -- the space is load bearing
sed -i.bak 's/result is VALID/result is INVALID/' "${run}/HPCG-Benchmark_3.1_test.txt"
app_extract "${run}" "${TMP}/hpcg-invalid.kv"
has "hpcg: an INVALID result is not read as VALID" "${TMP}/hpcg-invalid.kv" "valid=false"

# no report at all: a missing metric, not a failure
rm -f "${run}"/HPCG-Benchmark*.txt "${run}"/*.bak
if app_extract "${run}" "${TMP}/hpcg-empty.kv" && [ ! -s "${TMP}/hpcg-empty.kv" ]; then
    ok "hpcg: no output is a missing metric, not a failed run"
else
    bad "hpcg: a missing report should succeed with no metrics"
fi

#-- osu: no prepare hook, a launch hook, output on stdout ----------------------
echo
app_resolve osu "${LAUNCH}" "${TMP}/osu" >/dev/null 2>&1
run="${TMP}/osu/run"; mkdir -p "${run}"
app_export_geometry "${run}" pureMPI 2 256 128 1

app_prepare "${run}" && ok "osu: no prepare hook is legal and accepts the cell" \
                     || bad "osu: a missing prepare hook must not decline"

# With no OSU tree present the launch hook declines, and app_argv falls back to
# `binary` from app.yaml rather than launching an empty command line.
want "osu: app_argv falls back to app.yaml when launch finds nothing" \
     "${APP_BINARY}" "$(app_argv)"

# With a tree, the hook builds the real command line.  OSU_ROOT is the knob that
# makes this checkable without a container.
fake="${TMP}/osu-tree/libexec/osu-micro-benchmarks/mpi/collective"
mkdir -p "${fake}" && : > "${fake}/osu_allreduce" && chmod +x "${fake}/osu_allreduce"
argv="$(OSU_ROOT="${TMP}/osu-tree" OSU_BENCHMARK=osu_allreduce OSU_MSG_RANGE=8:4096 app_argv)"
want "osu: launch names the requested benchmark and message range" \
     "${fake}/osu_allreduce -m 8:4096" "${argv}"
# OSU_BUFFERS goes after the options, in OSU's own spelling, for device buffers.
argv="$(OSU_ROOT="${TMP}/osu-tree" OSU_BENCHMARK=osu_allreduce OSU_MSG_RANGE=8:4096 \
        OSU_BUFFERS="-d cuda" app_argv)"
want "osu: launch appends OSU_BUFFERS for device buffers" \
     "${fake}/osu_allreduce -m 8:4096 -d cuda" "${argv}"

cat > "${run}/app.out" <<'OSUOUT'
# OSU MPI Alltoall Latency Test v7.5
# Size       Avg Latency(us)
4                      15.23
1048576              5023.11
OSUOUT
app_extract "${run}" "${TMP}/osu.kv"
has "osu: extract reads the largest message size"  "${TMP}/osu.kv" "msg_bytes=1048576"
has "osu: extract reports the latency there"       "${TMP}/osu.kv" "latency_us=5023.11"
has "osu: extract names the benchmark that ran"    "${TMP}/osu.kv" "benchmark=Alltoall_Latency"
has "osu: extract gives the smallest size too"     "${TMP}/osu.kv" "small_msg_bytes=4"
has "osu: and the latency there"                   "${TMP}/osu.kv" "latency_us_small=15.23"

# A bandwidth table is a bandwidth, not a latency: collect ranks it higher-first.
# The title as osu_bw prints it with device buffers (GpuNodesPlan step 5).
cat > "${run}/app.out" <<'OSUOUT'
# OSU MPI-CUDA Bandwidth Test v7.5
# Datatype: MPI_CHAR.
# Size      Bandwidth (MB/s)
8                       0.96
4194304             88038.47
OSUOUT
app_extract "${run}" "${TMP}/osu-bw.kv"
has "osu: a bandwidth table gives bandwidth_mbps"  "${TMP}/osu-bw.kv" "bandwidth_mbps=88038.47"
grep -q '^latency_us' "${TMP}/osu-bw.kv" && bad "osu: a bandwidth was recorded as a latency" \
                                         || ok "osu: a bandwidth table gives no latency_us"
has "osu: an MPI-CUDA title still names the benchmark" "${TMP}/osu-bw.kv" "benchmark=Bandwidth"

# -f adds Min, Max and Iterations columns: only the average is a figure.
cat > "${run}/app.out" <<'OSUOUT'
# OSU MPI Allreduce Latency Test v7.5
# Size       Avg Latency(us)   Min Latency(us)   Max Latency(us)  Iterations
4                       1.10              0.90              1.30        1000
1048576               210.00            200.00            220.00          10
OSUOUT
app_extract "${run}" "${TMP}/osu-f.kv"
want "osu: with -f, only the average is kept" "latency_us=210.00" \
     "$(grep '^latency_us=' "${TMP}/osu-f.kv")"

: > "${run}/app.out"
app_extract "${run}" "${TMP}/osu-empty.kv"
[ ! -s "${TMP}/osu-empty.kv" ] && ok "osu: an empty table is a missing metric, not a failure" \
                               || bad "osu: empty output produced metrics"

#-- heffte: launch sizes the cube, extract judges the error against tolerance ---
echo
app_resolve heffte "${LAUNCH}" "${TMP}/heffte" >/dev/null 2>&1
run="${TMP}/heffte/run"; mkdir -p "${run}"
app_export_geometry "${run}" pureMPI 1 128 128 1
want "heffte: launch defaults to fftw at 512^3" \
     "/container/bin/speed3d_r2c fftw double 512 512 512 -n10" "$(HPCRUN_SCALE=node app_argv)"
want "heffte: a smoke cell gets a tiny cube, and the backend is a knob" \
     "/container/bin/speed3d_r2c stock double 32 32 32 -n10" \
     "$(HPCRUN_SCALE=smoke HEFFTE_BACKEND=stock app_argv)"

cat > "${run}/app.out" <<'HEFFTEOUT'
-----------------------------------------------------------------------------
heFFTe performance test
-----------------------------------------------------------------------------
Backend:   fftw
Size:      512x512x512
MPI ranks:  128
Time per run: 0.0839 (s)
Performance:  120.5 GFlops/s
Memory usage: 31MB/rank
Tolerance:    1e-11
Max error:    2.3e-15
HEFFTEOUT
app_extract "${run}" "${TMP}/heffte.kv"
has "heffte: extract reads the time per transform" "${TMP}/heffte.kv" "fft_time_s=0.0839"
has "heffte: extract reads speed3d's GFlops"      "${TMP}/heffte.kv" "gflops=120.5"
has "heffte: an error within tolerance is valid"  "${TMP}/heffte.kv" "valid=true"
sed 's/^Max error:.*/Max error:    3.0e-9/' "${run}/app.out" > "${run}/app.out.new" \
    && mv "${run}/app.out.new" "${run}/app.out"
app_extract "${run}" "${TMP}/heffte-bad.kv"
has "heffte: an error past tolerance is invalid"  "${TMP}/heffte-bad.kv" "valid=false"

want "heffte: HEFFTE_FFTW picks the FFTW build behind the driver" \
     "/container/bin/speed3d_r2c_avx512 fftw double 512 512 512 -n10" \
     "$(HPCRUN_SCALE=node HEFFTE_FFTW=avx512 app_argv)"
has "heffte: extract records which FFTW ran" "${TMP}/heffte.kv" "fftw_build=base"

#-- blas: DGEMM and DGEMV, and which kernel set actually ran ---------------------
echo
app_resolve blas "${LAUNCH}" "${TMP}/blas" >/dev/null 2>&1
run="${TMP}/blas/run"; mkdir -p "${run}"
app_export_geometry "${run}" pureMPI 1 128 128 1
want "blas: launch sizes DGEMM and DGEMV" "/container/bin/blas_probe 2048 8192 5" \
     "$(HPCRUN_SCALE=node app_argv)"
want "blas: BLAS_LIB=blis launches blas_probe-blis" "/container/bin/blas_probe-blis 2048 8192 5" \
     "$(BLAS_LIB=blis HPCRUN_SCALE=node app_argv)"
bindir="${TMP}/blas-bin"; mkdir -p "${bindir}"
app_prepare "${run}" >/dev/null 2>&1 \
    && ok "blas: prepare accepts the default, OpenBLAS" \
    || bad "blas: prepare declined the default, OpenBLAS"
if BLAS_LIB=blis BLAS_BIN_DIR="${bindir}" app_prepare "${run}" >/dev/null 2>&1; then
    bad "blas: prepare accepted BLAS_LIB=blis in an image without blas_probe-blis"
else
    ok "blas: prepare declines BLAS_LIB=blis in an image without blas_probe-blis"
fi
printf '#!/bin/sh\n' > "${bindir}/blas_probe-blis"; chmod +x "${bindir}/blas_probe-blis"
BLAS_LIB=blis BLAS_BIN_DIR="${bindir}" app_prepare "${run}" >/dev/null 2>&1 \
    && ok "blas: prepare accepts BLAS_LIB=blis where blas_probe-blis is" \
    || bad "blas: prepare declined BLAS_LIB=blis where blas_probe-blis is"
if BLAS_LIB=mkl app_prepare "${run}" >/dev/null 2>&1; then
    bad "blas: prepare accepted BLAS_LIB=mkl"
else
    ok "blas: prepare declines a BLAS_LIB it does not know"
fi
cat > "${run}/app.out" <<'BLASOUT'
blas_probe: ranks 128, dgemm order 2048, dgemv order 8192, best of 5
BLAS library: /container/openblas/0.3.30-dynamic/lib/libopenblas.so.0
BLAS: openblas
Core: SkylakeX
Config: OpenBLAS 0.3.30 NO_LAPACK DYNAMIC_ARCH NO_AFFINITY SkylakeX MAX_THREADS=1
DGEMM GFLOPS per rank (median): 51.200
DGEMM GFLOPS per rank (min): 49.000
DGEMM GFLOPS total: 6553.600
DGEMV GB/s per rank (median): 2.100
DGEMV GB/s total: 268.800
Valid: true
BLASOUT
OPENBLAS_CORETYPE=SkylakeX app_extract "${run}" "${TMP}/blas.kv"
has "blas: extract reads the DGEMM rate"          "${TMP}/blas.kv" "dgemm_gflops_rank=51.200"
has "blas: extract reads the DGEMV bandwidth"     "${TMP}/blas.kv" "dgemv_gbs_rank=2.100"
has "blas: extract records the core that ran"     "${TMP}/blas.kv" "core=SkylakeX"
has "blas: extract records the core asked for"    "${TMP}/blas.kv" "coretype_forced=SkylakeX"
has "blas: the probe's own check is the verdict"  "${TMP}/blas.kv" "valid=true"
has "blas: extract names the library that ran"    "${TMP}/blas.kv" "blas_lib=openblas"

# The same probe with MKL preloaded: it reports MKL, and not OpenBLAS's core.
cat > "${run}/app.out" <<'BLASOUT'
blas_probe: ranks 16, dgemm order 2048, dgemv order 4096, best of 5
BLAS library: /glade/u/apps/casper/25.10/spack/opt/spack/intel-oneapi-mkl/2025.2.0/x/mkl/2025.2/lib/libmkl_rt.so.2
BLAS: mkl
MKL version: Intel(R) oneAPI Math Kernel Library Version 2025.2-Product Build 20250620 for Intel(R) 64 architecture applications
MKL branch: AUTO
MKL kernels: def
DGEMM GFLOPS per rank (median): 40.100
DGEMM GFLOPS per rank (min): 39.000
DGEMM GFLOPS total: 641.600
DGEMV GB/s per rank (median): 8.700
DGEMV GB/s total: 139.200
Valid: true
BLASOUT
MKL_ENABLE_INSTRUCTIONS=AVX2 app_extract "${run}" "${TMP}/mkl.kv"
has "blas: with MKL preloaded, extract names MKL"        "${TMP}/mkl.kv" "blas_lib=mkl"
has "blas: extract reads MKL's version"                  "${TMP}/mkl.kv" "mkl_version=2025.2"
has "blas: extract reads the kernel library MKL loaded"  "${TMP}/mkl.kv" "mkl_kernels=def"
has "blas: extract records the MKL instruction cap"      "${TMP}/mkl.kv" "mkl_instructions=AVX2"
grep -q '^core=' "${TMP}/mkl.kv" && bad "blas: an MKL row carries an OpenBLAS core" \
                                 || ok "blas: an MKL row carries no OpenBLAS core"

#-- stream: launch picks the compiled size, prepare checks it fits ------------
echo
app_resolve stream "${LAUNCH}" "${TMP}/stream" >/dev/null 2>&1
run="${TMP}/stream/run"; mkdir -p "${run}"
want "stream: launch runs the full-size binary" "/container/bin/stream_mpi" \
     "$(HPCRUN_SCALE=node app_argv)"
want "stream: a smoke cell runs the small binary" "/container/bin/stream_mpi.smoke" \
     "$(HPCRUN_SCALE=smoke app_argv)"
want "stream: STREAM_KERNELS=tuned runs the streaming-store binary" "/container/bin/stream_mpi.tuned" \
     "$(HPCRUN_SCALE=node STREAM_KERNELS=tuned app_argv)"
want "stream: ...and its smoke size at smoke scale" "/container/bin/stream_mpi.tuned.smoke" \
     "$(HPCRUN_SCALE=smoke STREAM_KERNELS=tuned app_argv)"
app_export_geometry "${run}" numa 1 8 8 16
if STREAM_KERNELS=tunde app_prepare "${run}"; then
    bad "stream: prepare accepted a misspelt STREAM_KERNELS"
else
    ok "stream: prepare declines a misspelt STREAM_KERNELS rather than run the standard binary"
fi

# 3 arrays x 8 bytes x 1e9 elements is 22888 MiB; prepare wants it under 90%
# of a node's memory, and spreads it over the job's nodes.
mem_was="${HPCRUN_MEM_PER_NODE_MB:-}"
app_export_geometry "${run}" numa 1 8 8 16
export HPCRUN_MEM_PER_NODE_MB=235520
app_prepare "${run}" && ok "stream: prepare accepts a node with room for the arrays" \
                     || bad "stream: prepare declined a node with 230 GiB"
export HPCRUN_MEM_PER_NODE_MB=16384
if app_prepare "${run}"; then
    bad "stream: prepare accepted 22 GiB of arrays on a 16 GiB node"
else
    ok "stream: prepare declines a node too small for the arrays"
    grep -q 'declined' "${run}/prepare.log" && ok "stream: ...and says why in prepare.log" \
                                            || bad "stream: decline gave no reason"
fi
app_export_geometry "${run}" numa 2 16 8 16
# app_export_geometry re-exports the probed memory; the 16 GiB node again,
# or this passes without prepare dividing anything.
export HPCRUN_MEM_PER_NODE_MB=16384
app_prepare "${run}" && ok "stream: two such nodes share the arrays, and fit" \
                     || bad "stream: prepare did not divide the arrays over the nodes"
export HPCRUN_MEM_PER_NODE_MB=
app_prepare "${run}" && ok "stream: unknown memory is not a reason to decline" \
                     || bad "stream: declined for want of a memory figure"
export HPCRUN_MEM_PER_NODE_MB="${mem_was}"

# extract against a real run: stream_mpi.smoke, gcc14 mpich, 2 ranks x 2
# threads, Derecho login node, 2026-12-04 (the timer and banner lines trimmed).
cat > "${run}/app.out" <<'STREAMOUT'
-------------------------------------------------------------
STREAM version $Revision: 1.8 $
-------------------------------------------------------------
This system uses 8 bytes per array element.
-------------------------------------------------------------
Total Aggregate Array size = 4000000 (elements)
Total Aggregate Memory per array = 30.5 MiB (= 0.0 GiB).
Total Aggregate memory required = 91.6 MiB (= 0.1 GiB).
Data is distributed across 2 MPI ranks
   Array size per MPI rank = 2000000 (elements)
   Memory per array per MPI rank = 15.3 MiB (= 0.0 GiB).
   Total memory per MPI rank = 45.8 MiB (= 0.0 GiB).
-------------------------------------------------------------
Each kernel will be executed 20 times.
Number of Threads requested for each MPI rank = 2
Number of Threads counted for rank 0 = 2
-------------------------------------------------------------
Function    Best Rate MB/s  Avg time     Min time     Max time
Copy:          31677.9     0.002387     0.002020     0.003863
Scale:         32012.0     0.002398     0.001999     0.002939
Add:           37709.0     0.003175     0.002546     0.003963
Triad:         35556.5     0.003300     0.002700     0.004267
-------------------------------------------------------------
Solution Validates: avg error less than 1.000000e-13 on all three arrays
-------------------------------------------------------------
STREAMOUT
app_extract "${run}" "${TMP}/stream.kv"
has "stream: extract reports Triad in GB/s, the primary figure" "${TMP}/stream.kv" "triad_gbs=35.556"
has "stream: extract reports Copy"                 "${TMP}/stream.kv" "copy_gbs=31.678"
has "stream: extract reports Scale"                "${TMP}/stream.kv" "scale_gbs=32.012"
has "stream: extract reports Add"                  "${TMP}/stream.kv" "add_gbs=37.709"
has "stream: extract reports the mean Triad time"  "${TMP}/stream.kv" "triad_avg_s=0.003300"
has "stream: extract reports the array size"       "${TMP}/stream.kv" "array_mib=30.5"
has "stream: extract reports the threads a rank had" "${TMP}/stream.kv" "threads_counted=2"
has "stream: extract reports STREAM's own check"   "${TMP}/stream.kv" "valid=true"
has "stream: extract labels McCalpin's kernels"      "${TMP}/stream.kv" "kernels=standard"
STREAM_KERNELS=tuned app_extract "${run}" "${TMP}/stream-tuned.kv"
has "stream: extract labels the tuned kernels"         "${TMP}/stream-tuned.kv" "kernels=tuned"

sed -i.bak 's/^Solution Validates.*/Failed Validation on array c[], AvgRelAbsErr > epsilon (1.000000e-13)/' \
    "${run}/app.out"
app_extract "${run}" "${TMP}/stream-bad.kv"
has "stream: a failed check is valid=false" "${TMP}/stream-bad.kv" "valid=false"

rm -f "${run}/app.out" "${run}/app.out.bak"
if app_extract "${run}" "${TMP}/stream-empty.kv" && [ ! -s "${TMP}/stream-empty.kv" ]; then
    ok "stream: no output is a missing metric, not a failed run"
else
    bad "stream: a missing app.out should succeed with no metrics"
fi

#-- nvstream: one GPU per rank, every rank's GPU must report -----------------
echo
app_resolve nvstream "${LAUNCH}" "${TMP}/nvstream" >/dev/null 2>&1
run="${TMP}/nvstream/run"; mkdir -p "${run}"
app_export_geometry "${run}" gpus 1 4 4 16
# One A100's table: stream_test, run_gpus_r3, job 8474776, 2026-12-10.
nvrank () {
    cat <<NVOUT
NVIDIA-STREAM 26.2.0  -- NVIDIA accelerated STREAM benchmark -- NVIDIA
Device Selected 0: "NVIDIA A100-SXM4-40GB"
 Array size (double)=268435456*8*8 (16384 MB)
Function      Rate (MB/s)   Avg time     Min time     Max time
Copy:      1403716.2288       0.0031       0.0031       0.0031
Scale:     1402308.2780       0.0031       0.0031       0.0031
Add:       1383954.1978       0.0047       0.0047       0.0047
Triad:     $1       0.0047       0.0046       0.0047
NVOUT
}
for r in 0 1 2; do nvrank 1385783.2261 > "${run}/rank${r}.out"; done
nvrank 1381000.0000 > "${run}/rank3.out"
app_extract "${run}" "${TMP}/nvstream.kv"
has "nvstream: extract sums Triad over the GPUs, in GB/s" "${TMP}/nvstream.kv" "triad_gbs=5538.350"
has "nvstream: extract sums Copy"                     "${TMP}/nvstream.kv" "copy_gbs=5614.865"
has "nvstream: extract reports the slowest GPU"      "${TMP}/nvstream.kv" "triad_min_gpu_gbs=1381.000"
has "nvstream: every GPU reported"                   "${TMP}/nvstream.kv" "gpus_reporting=4"
has "nvstream: four ranks, four GPUs, valid"         "${TMP}/nvstream.kv" "valid=true"

: > "${run}/rank3.out"
app_extract "${run}" "${TMP}/nvstream-empty3.kv"
has "nvstream: an empty rank output is a GPU that did not report" "${TMP}/nvstream-empty3.kv" "gpus_reporting=3"
has "nvstream: ...and the sum is not valid"           "${TMP}/nvstream-empty3.kv" "valid=false"

rm -f "${run}/rank3.out"
app_extract "${run}" "${TMP}/nvstream-missing3.kv"
has "nvstream: a missing rank output is not valid either" "${TMP}/nvstream-missing3.kv" "valid=false"
has "nvstream: ...against the ranks the cell ran"     "${TMP}/nvstream-missing3.kv" "gpus_expected=4"

rm -f "${run}"/rank*.out
if app_extract "${run}" "${TMP}/nvstream-none.kv" && [ ! -s "${TMP}/nvstream-none.kv" ]; then
    ok "nvstream: no output is a missing metric, not a failed run"
else
    bad "nvstream: no rank output should succeed with no metrics"
fi

#-- nvhpl: prepare sizes HPL.dat from the GPUs, extract reads HPL's check ----
echo
app_resolve nvhpl "${LAUNCH}" "${TMP}/nvhpl" >/dev/null 2>&1
run="${TMP}/nvhpl/run"; mkdir -p "${run}"
app_export_geometry "${run}" gpus 1 4 4 16
gpr_was="${HPCRUN_GPUS_PER_RANK:-}" gmem_was="${HPCRUN_GPU_MEM_MB:-}" gpn_was="${HPCRUN_GPUS_PER_NODE:-}"
export HPCRUN_GPUS_PER_RANK=1 HPCRUN_GPU_MEM_MB=40960 HPCRUN_GPUS_PER_NODE=4
HPCRUN_SCALE=node app_prepare "${run}" && ok "nvhpl: prepare accepts one GPU a rank" \
                                       || bad "nvhpl: prepare declined one GPU a rank"
want "nvhpl: N fits four 40 GB GPUs less 12 GiB each, a multiple of NB" "121856" \
     "$(awk 'NR == 6 { print $1 }' "${run}/HPL.dat")"
want "nvhpl: NB 1024" "1024" "$(awk 'NR == 8 { print $1 }' "${run}/HPL.dat")"
want "nvhpl: four ranks are 2 x 2" "2 2" "$(awk 'NR == 11 { p = $1 } NR == 12 { print p, $1 }' "${run}/HPL.dat")"
want "nvhpl: HPL.dat is HPL's 31 lines" "31" "$(wc -l < "${run}/HPL.dat")"
app_export_geometry "${run}" gpus 2 8 4 16
export HPCRUN_GPUS_PER_RANK=1 HPCRUN_GPU_MEM_MB=40960 HPCRUN_GPUS_PER_NODE=4
HPCRUN_SCALE=node app_prepare "${run}"
want "nvhpl: eight ranks are 2 x 4, P <= Q" "2 4" "$(awk 'NR == 11 { p = $1 } NR == 12 { print p, $1 }' "${run}/HPL.dat")"
app_export_geometry "${run}" gpus 1 4 4 16
export HPCRUN_GPUS_PER_RANK=1 HPCRUN_GPU_MEM_MB=40960 HPCRUN_GPUS_PER_NODE=4
HPCRUN_SCALE=smoke app_prepare "${run}"
want "nvhpl: a smoke cell is N 20480" "20480" "$(awk 'NR == 6 { print $1 }' "${run}/HPL.dat")"
export HPCRUN_GPUS_PER_RANK=4
if HPCRUN_SCALE=node app_prepare "${run}"; then
    bad "nvhpl: prepare accepted a rank that sees four GPUs"
else
    ok "nvhpl: prepare declines a rank that does not see exactly one GPU"
fi
app_export_geometry "${run}" gpus 1 8 8 8
export HPCRUN_GPUS_PER_RANK=1 HPCRUN_GPU_MEM_MB=40960 HPCRUN_GPUS_PER_NODE=4
if HPCRUN_SCALE=node app_prepare "${run}"; then
    bad "nvhpl: prepare accepted eight ranks on a node's four GPUs"
else
    ok "nvhpl: prepare declines more ranks a node than GPUs"
fi
app_export_geometry "${run}" gpus 1 4 4 16
export HPCRUN_GPUS_PER_RANK=1 HPCRUN_GPU_MEM_MB=40960 HPCRUN_GPUS_PER_NODE=4
chmod a-w "${run}/HPL.dat"
if [ -w "${run}/HPL.dat" ]; then
    ok "nvhpl: (running as root; the unwritable-HPL.dat check is skipped)"
elif HPCRUN_SCALE=smoke app_prepare "${run}" >/dev/null 2>&1; then
    bad "nvhpl: prepare succeeded without writing HPL.dat"
else
    ok "nvhpl: prepare declines when HPL.dat cannot be written"
fi
chmod u+w "${run}/HPL.dat"
export HPCRUN_GPUS_PER_RANK="${gpr_was}" HPCRUN_GPU_MEM_MB="${gmem_was}" HPCRUN_GPUS_PER_NODE="${gpn_was}"
want "nvhpl: launch runs xhpl through its wrapper, on the cell's HPL.dat" \
     "${APPD}/nvhpl/run_xhpl /opt/nvidia-hpc-benchmarks/hpl-linux-x86_64/xhpl ${run}/HPL.dat" \
     "$(app_argv)"

# run_xhpl and NVSHMEM: a stand-in archive whose env script, like the mpich
# one, forces it off, and whose xhpl prints what it was given.
fake="${TMP}/nvhpl-archive"; mkdir -p "${fake}/hpl-linux-x86_64"
printf 'export HPL_USE_NVSHMEM=0\n' > "${fake}/hpc-benchmarks-gpu-env.sh"
printf '#!/bin/bash\necho "nvshmem=${HPL_USE_NVSHMEM:-unset}"\n' > "${fake}/hpl-linux-x86_64/xhpl"
chmod +x "${fake}/hpl-linux-x86_64/xhpl"
want "nvhpl: run_xhpl keeps an experiment's HPL_USE_NVSHMEM over the archive's" "nvshmem=1" \
     "$(HPL_USE_NVSHMEM=1 HPCRUN_NODES=1 "${APPD}/nvhpl/run_xhpl" "${fake}/hpl-linux-x86_64/xhpl" x)"
: > "${fake}/hpc-benchmarks-gpu-env.sh"     # the openmpi archive's: NVSHMEM on
want "nvhpl: on one node, the archive's NVSHMEM default stands" "nvshmem=unset" \
     "$(env -u HPL_USE_NVSHMEM HPCRUN_NODES=1 "${APPD}/nvhpl/run_xhpl" "${fake}/hpl-linux-x86_64/xhpl" x)"
want "nvhpl: across nodes, no NVSHMEM (no InfiniBand for it)" "nvshmem=0" \
     "$(env -u HPL_USE_NVSHMEM HPCRUN_NODES=2 "${APPD}/nvhpl/run_xhpl" "${fake}/hpl-linux-x86_64/xhpl" x)"

# extract against a real run: HPL-NVIDIA 26.02.04, N 20480 on four A100s,
# openmpi, job 8476281, 2026-12-10 (the progress lines trimmed).
cat > "${run}/app.out" <<'HPLOUT'
nvhpl: N 20480, NB 1024, P x Q 2 x 2
 ... End of Testing HPL components ...
================================================================================
T/V                N    NB     P     Q         Time          Gflops (   per GPU)
--------------------------------------------------------------------------------
WC0            20480  1024     2     2         0.61       9.410e+03 ( 2.352e+03)
HPL_pdgesv() start time Thu Dec 10 14:54:44 2026
HPL_pdgesv() end time   Thu Dec 10 14:54:45 2026
--------------------------------------------------------------------------------
||Ax-b||_oo/(eps*(||A||_oo*||x||_oo+||b||_oo)*N)=   0.001070900881 ...... PASSED
||Ax-b||_oo  . . . . . . . . . . . . . . . . . = 0.0000000023783345
||A||_oo . . . . . . . . . . . . . . . . . . . = 5197.8424718482128810
||x||_oo . . . . . . . . . . . . . . . . . . . = 187.9144371625064593
||b||_oo . . . . . . . . . . . . . . . . . . . = 0.4999868329960382
================================================================================
Finished      1 tests with the following results:
              1 tests completed and passed residual checks,
              0 tests completed and failed residual checks,
              0 tests skipped because of illegal input values.
--------------------------------------------------------------------------------
End of Tests.
================================================================================
HPLOUT
app_extract "${run}" "${TMP}/nvhpl.kv"
has "nvhpl: extract reports HPL's GFLOP/s, the primary figure" "${TMP}/nvhpl.kv" "gflops=9410.0"
has "nvhpl: extract reports HPL-NVIDIA's per-GPU rate"  "${TMP}/nvhpl.kv" "gflops_per_gpu=2352.0"
has "nvhpl: extract reports HPL's time"                 "${TMP}/nvhpl.kv" "hpl_time_s=0.61"
has "nvhpl: extract reports the problem size"           "${TMP}/nvhpl.kv" "n=20480"
has "nvhpl: extract reports the grid"                   "${TMP}/nvhpl.kv" "grid=2x2"
has "nvhpl: the residual is the check's, not a norm's"  "${TMP}/nvhpl.kv" "residual=0.001070900881"
has "nvhpl: a PASSED check is valid=true"               "${TMP}/nvhpl.kv" "valid=true"

sed -i.bak 's/\.\.\.\.\.\. PASSED/...... FAILED/' "${run}/app.out"
app_extract "${run}" "${TMP}/nvhpl-bad.kv"
has "nvhpl: a FAILED check is valid=false" "${TMP}/nvhpl-bad.kv" "valid=false"

rm -f "${run}/app.out" "${run}/app.out.bak"
if app_extract "${run}" "${TMP}/nvhpl-empty.kv" && [ ! -s "${TMP}/nvhpl-empty.kv" ]; then
    ok "nvhpl: no output is a missing metric, not a failed run"
else
    bad "nvhpl: a missing app.out should succeed with no metrics"
fi

#-- hpl: prepare sizes HPL.dat from the job's memory, extract reads HPL's check -
echo
app_resolve hpl "${LAUNCH}" "${TMP}/hpl" >/dev/null 2>&1
run="${TMP}/hpl/run"; mkdir -p "${run}"
mem_was="${TOPO_MEM_PER_NODE_MB:-}"
TOPO_MEM_PER_NODE_MB=245760
app_export_geometry "${run}" pureMPI 1 128 128 1
HPCRUN_SCALE=node app_prepare "${run}" && ok "hpl: prepare accepts a node of single-thread ranks" \
                                       || bad "hpl: prepare declined a node of ranks"
want "hpl: N fills 0.8 of 240 GiB, a multiple of NB" "160512" "$(awk 'NR == 6 { print $1 }' "${run}/HPL.dat")"
want "hpl: NB 192" "192" "$(awk 'NR == 8 { print $1 }' "${run}/HPL.dat")"
want "hpl: 128 ranks are 8 x 16, P <= Q" "8 16" "$(awk 'NR == 11 { p = $1 } NR == 12 { print p, $1 }' "${run}/HPL.dat")"
want "hpl: HPL.dat is HPL's 31 lines" "31" "$(wc -l < "${run}/HPL.dat")"
app_export_geometry "${run}" pureMPI 2 256 128 1
HPCRUN_SCALE=node app_prepare "${run}"
want "hpl: two nodes' memory, and 256 ranks 16 x 16" "226944 16 16" \
     "$(awk 'NR == 6 { n = $1 } NR == 11 { p = $1 } NR == 12 { print n, p, $1 }' "${run}/HPL.dat")"
HPL_MEM_FRACTION=0.2 HPCRUN_SCALE=node app_prepare "${run}"
want "hpl: HPL_MEM_FRACTION shrinks N" "113472" "$(awk 'NR == 6 { print $1 }' "${run}/HPL.dat")"
HPL_N=10000 HPCRUN_SCALE=node app_prepare "${run}"
want "hpl: HPL_N overrides" "10000" "$(awk 'NR == 6 { print $1 }' "${run}/HPL.dat")"
app_export_geometry "${run}" pureMPI 1 4 4 1
HPCRUN_SCALE=smoke app_prepare "${run}"
want "hpl: a smoke cell is N 3840" "3840" "$(awk 'NR == 6 { print $1 }' "${run}/HPL.dat")"
TOPO_MEM_PER_NODE_MB="${mem_was}"
want "hpl: launch runs xhpl, which reads ./HPL.dat" "/container/bin/xhpl" "$(app_argv)"
want "hpl: HPL_BLAS=omp launches xhpl-omp" "/container/bin/xhpl-omp" "$(HPL_BLAS=omp app_argv)"
bindir="${TMP}/hpl-bin"; mkdir -p "${bindir}"
if HPL_BLAS=omp HPL_BIN_DIR="${bindir}" HPCRUN_SCALE=smoke app_prepare "${run}" >/dev/null 2>&1; then
    bad "hpl: prepare accepted HPL_BLAS=omp in an image without xhpl-omp"
else
    ok "hpl: prepare declines HPL_BLAS=omp in an image without xhpl-omp"
fi
printf '#!/bin/sh\n' > "${bindir}/xhpl-omp"; chmod +x "${bindir}/xhpl-omp"
HPL_BLAS=omp HPL_BIN_DIR="${bindir}" HPCRUN_SCALE=smoke app_prepare "${run}" >/dev/null 2>&1 \
    && ok "hpl: prepare accepts HPL_BLAS=omp where xhpl-omp is" \
    || bad "hpl: prepare declined HPL_BLAS=omp where xhpl-omp is"
want "hpl: prepare records the BLAS for extract" "omp" "$(cat "${run}/hpl.blas")"
want "hpl: HPL_BLAS=blis launches xhpl-blis" "/container/bin/xhpl-blis" "$(HPL_BLAS=blis app_argv)"
if HPL_BLAS=blis HPL_BIN_DIR="${bindir}" HPCRUN_SCALE=smoke app_prepare "${run}" >/dev/null 2>&1; then
    bad "hpl: prepare accepted HPL_BLAS=blis in an image without xhpl-blis"
else
    ok "hpl: prepare declines HPL_BLAS=blis in an image without xhpl-blis"
fi
printf '#!/bin/sh\n' > "${bindir}/xhpl-blis"; chmod +x "${bindir}/xhpl-blis"
HPL_BLAS=blis HPL_BIN_DIR="${bindir}" HPCRUN_SCALE=smoke app_prepare "${run}" >/dev/null 2>&1
want "hpl: prepare records blis for extract" "blis" "$(cat "${run}/hpl.blas")"
if HPL_BLAS=threads HPCRUN_SCALE=smoke app_prepare "${run}" >/dev/null 2>&1; then
    bad "hpl: prepare accepted HPL_BLAS=threads"
else
    ok "hpl: prepare declines an HPL_BLAS it does not know"
fi
HPCRUN_SCALE=smoke app_prepare "${run}" >/dev/null 2>&1
want "hpl: serial by default" "serial" "$(cat "${run}/hpl.blas")"

# extract against a real run: netlib HPL 2.3 on the base's OpenBLAS, gcc14 +
# mpich, 4 ranks on derecho3, the build's smoke run, 2026-12-14.
cat > "${run}/app.out" <<'HPLOUT'
hpl: N 3840, NB 192, P x Q 2 x 2
================================================================================
T/V                N    NB     P     Q               Time                 Gflops
--------------------------------------------------------------------------------
WR11C2R4        3840   192     2     2               0.30             1.2393e+02
HPL_pdgesv() start time Mon Dec 14 10:38:39 2026

HPL_pdgesv() end time   Mon Dec 14 10:38:39 2026

--------------------------------------------------------------------------------
||Ax-b||_oo/(eps*(||A||_oo*||x||_oo+||b||_oo)*N)=   2.42359542e-03 ...... PASSED
================================================================================

Finished      1 tests with the following results:
              1 tests completed and passed residual checks,
              0 tests completed and failed residual checks,
              0 tests skipped because of illegal input values.
--------------------------------------------------------------------------------

End of Tests.
================================================================================
HPLOUT
app_extract "${run}" "${TMP}/hpl.kv"
has "hpl: extract reports HPL's GFLOP/s, the primary figure" "${TMP}/hpl.kv" "gflops=123.9"
has "hpl: extract reports HPL's time"          "${TMP}/hpl.kv" "hpl_time_s=0.30"
has "hpl: extract reports the problem size"    "${TMP}/hpl.kv" "n=3840"
has "hpl: extract reports the grid"            "${TMP}/hpl.kv" "grid=2x2"
has "hpl: extract reports the residual"        "${TMP}/hpl.kv" "residual=2.42359542e-03"
has "hpl: a PASSED check is valid=true"        "${TMP}/hpl.kv" "valid=true"
has "hpl: extract says which BLAS ran"         "${TMP}/hpl.kv" "blas=serial"

# What icx made of HPL_dlamch at -O2 (apps/hpl/build.sh, CCNOOPT): eps 0.
sed -i.bak 's/=   2.42359542e-03 ...... PASSED/=              inf ...... FAILED/' "${run}/app.out"
app_extract "${run}" "${TMP}/hpl-bad.kv"
has "hpl: a FAILED check is valid=false" "${TMP}/hpl-bad.kv" "valid=false"

rm -f "${run}/app.out" "${run}/app.out.bak"
if app_extract "${run}" "${TMP}/hpl-empty.kv" && [ ! -s "${TMP}/hpl-empty.kv" ]; then
    ok "hpl: no output is a missing metric, not a failed run"
else
    bad "hpl: a missing app.out should succeed with no metrics"
fi

#-- apps/lib/flags.sh: an app's optimization flags by compiler family ---------
echo
. "${ROOT}/apps/lib/flags.sh"
ff="${TMP}/flags"
printf '# comment\ndefault: -O3\noneapi:  -O3 -qopt-streaming-stores=always   # icx\nnvhpc:\n' > "${ff}"
want "flags: a family's own line"        "-O3 -qopt-streaming-stores=always" "$(COMPILER_FAMILY=oneapi app_opt_flags "${ff}")"
want "flags: default for a family with none" "-O3"                         "$(COMPILER_FAMILY=gcc app_opt_flags "${ff}")"
want "flags: an empty line is a decision"    ""                            "$(COMPILER_FAMILY=nvhpc app_opt_flags "${ff}")"
want "flags: APP_OPT_FLAGS overrides the file" "-O1"                       "$(COMPILER_FAMILY=oneapi APP_OPT_FLAGS=-O1 app_opt_flags "${ff}")"
want "flags: APP_OPT_FLAGS set and empty means no flags" ""                "$(COMPILER_FAMILY=oneapi APP_OPT_FLAGS= app_opt_flags "${ff}")"
printf 'oneapi: -O2\n' > "${ff}"
COMPILER_FAMILY=gcc app_opt_flags "${ff}" >/dev/null 2>&1 \
    && bad "flags: no line and no default should fail the build" \
    || ok "flags: no line and no default fails the build"
# What a build appends to the installed app.yaml, the shape the schema takes.
iy="${TMP}/installed-app.yaml"
sed 's/@[A-Z_]*@/1/g' "${ROOT}/apps/stream/app.d/app.yaml" > "${iy}"
app_record_flags "${iy}" "-march=znver3" "-O3 -qopt-dynamic-align" "-qopenmp"
app_record_defines "${iy}" "stream_mpi=-DSTREAM_ARRAY_SIZE=4 -DNTIMES=20" \
                           "stream_mpi.tuned=-DTUNED -DSTREAM_ARRAY_SIZE=4 -DNTIMES=20"
want "flags: built_with_openmp is recorded" 'built_with_openmp: "-qopenmp"' \
     "$(grep '^built_with_openmp:' "${iy}")"
want "flags: each binary's defines are recorded" '  stream_mpi.tuned: "-DTUNED -DSTREAM_ARRAY_SIZE=4 -DNTIMES=20"' \
     "$(grep 'stream_mpi.tuned:' "${iy}")"
"${ROOT}/hpcrun/validate" --app "${iy}" >/dev/null 2>&1 \
    && ok "flags: an installed app.yaml with built_with_* validates" \
    || bad "flags: the recorded lines fail hpcrun/schema/app.json" "$("${ROOT}/hpcrun/validate" --app "${iy}" 2>&1)"
app_record_flags "${TMP}/quoted.yaml" "-march=znver3" '-O3 -DNAME="x" -I C:\dir'
# PyYAML where the host has it; else JSON, which reads \\ and \" the same way.
python3 -c '
import json, sys
text = open(sys.argv[1]).read()
try:
    import yaml; got = yaml.safe_load(text)["built_with_flags"]
except ImportError:
    line = [l for l in text.splitlines() if l.startswith("built_with_flags:")][0]
    got = json.loads(line.split(":", 1)[1])
sys.exit(got != sys.argv[2])' \
        "${TMP}/quoted.yaml" '-O3 -DNAME="x" -I C:\dir' 2>/dev/null \
    && ok "flags: a quote or backslash in a flag is recorded as written, valid YAML" \
    || bad "flags: a quote or backslash broke built_with_flags" "$(cat "${TMP}/quoted.yaml")"
app_record_flags "${TMP}/no-omp.yaml" "" "-O2"
grep -q built_with_openmp "${TMP}/no-omp.yaml" \
    && bad "flags: an app without OpenMP got a built_with_openmp line" \
    || ok "flags: no OpenMP flag, no built_with_openmp line"
for f in "${ROOT}"/apps/*/build.sh; do
    a="$(basename "$(dirname "${f}")")"
    # A contract-only app compiles nothing, so it has no flags to record.
    if [ -f "${ROOT}/apps/${a}/contract-only" ]; then
        grep -q 'app_record_flags' "${f}" \
            && bad "flags: contract-only ${a}'s build.sh records flags it cannot have" \
            || ok "flags: ${a} is contract-only, and records no flags"
        continue
    fi
    [ -f "${ROOT}/apps/${a}/flags" ] && ok "flags: ${a} has a flags file" || bad "flags: ${a} has no apps/${a}/flags"
    grep -q 'app_record_flags' "${f}" && ok "flags: ${a}'s build records built_with_flags" \
                                      || bad "flags: ${a}'s build.sh does not record its flags"
done

#-- a bare executable is a legal, hook-free app --------------------------------
echo
unset HPCRUN_APP_DIR
if app_resolve /usr/bin/true "${LAUNCH}" "${TMP}" >/dev/null 2>&1; then
    want "a bare path needs no contract at all" "/usr/bin/true" "${APP_BINARY}"
    want "  ...and is named after its binary"   "true"          "${APP_NAME}"
    app_prepare "${TMP}" && ok "  ...and declines nothing" || bad "  ...but declined the cell"
    want "  ...and launches itself"             "/usr/bin/true" "$(app_argv)"
else
    bad "a bare executable path was rejected"
fi

echo
# Hooks inside images built before the HPCRUN_ rename read BENCH_*.
old="$( app_export_geometry /tmp/rundir ccd 2 32 16 8
        echo "${BENCH_RUNDIR}|${BENCH_RANKS}|${BENCH_THREADS}|${BENCH_PLACEMENT}" )"
want "hooks in older images still get their geometry under BENCH_ names" \
     "/tmp/rundir|32|8|ccd" "${old}"

echo "  ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
