/*-----------------------------------------------------------------------------
 * stream_tuned.c -- the four STREAM kernels, asking for non-temporal stores.
 *
 * Built into stream_mpi.c's TUNED hook in place of McCalpin's stubs (the
 * block between "stubs for" and "end of stubs"), by apps/stream/build.sh.
 * Results from it are "tuned STREAM benchmark results" under the STREAM
 * license's rule 3b, and extract labels them kernels=tuned.
 *
 * Why: Scale, Add and Triad written with ordinary stores read each
 * destination line into cache before writing it (read-for-ownership), a
 * transfer STREAM does not count.  Streaming (non-temporal) stores skip it.
 *
 * These are McCalpin's stubs with one change: `parallel for` becomes
 * `parallel for simd nontemporal(<destination>)`, OpenMP 5.0's portable way
 * to ask for streaming stores.  No intrinsics and no assembly: this repository
 * tests the compilers, so the request is made in the language and what each
 * compiler does with it is the result.  The clause is a hint a compiler may
 * ignore.  Checked 2026-12-08 in the leap znver3 images: icx 2026.1 streams
 * all four kernels (vmovntpd, vmovntps in Copy, movntsd at the loop ends),
 * but only under -qopenmp and -qopt-dynamic-align (apps/stream/flags);
 * gcc 14 accepts the clause and emits ordinary stores; nvc 26.5 rejects it.
 * build.sh counts the non-temporal stores in each tuned kernel and records
 * them in app.yaml (built_findings.tuned_nt_stores), so a
 * tuned result can be told apart from the standard kernels under another
 * name.
 *
 * A compiler that rejects the clause (nvc 26.5 does) is built with
 * -DSTREAM_NO_NONTEMPORAL: the same loops under `parallel for simd`, which
 * build.sh records as tuned_nontemporal: rejected.
 *
 * The loop, schedule and arithmetic are the stubs': the default static
 * schedule shares out elements as the initialisation loop does, so each
 * thread streams the pages it first touched.
 *---------------------------------------------------------------------------*/
#define STREAM_PRAGMA(s) _Pragma(#s)
#if defined(STREAM_NO_NONTEMPORAL)
#  define STREAM_NT_FOR(dst) STREAM_PRAGMA(omp parallel for simd)
#else
#  define STREAM_NT_FOR(dst) STREAM_PRAGMA(omp parallel for simd nontemporal(dst))
#endif

void tuned_STREAM_Copy()
{
	ssize_t j;
STREAM_NT_FOR(c)
	for (j=0; j<array_elements; j++)
	    c[j] = a[j];
}

void tuned_STREAM_Scale(STREAM_TYPE scalar)
{
	ssize_t j;
STREAM_NT_FOR(b)
	for (j=0; j<array_elements; j++)
	    b[j] = scalar*c[j];
}

void tuned_STREAM_Add()
{
	ssize_t j;
STREAM_NT_FOR(c)
	for (j=0; j<array_elements; j++)
	    c[j] = a[j]+b[j];
}

void tuned_STREAM_Triad(STREAM_TYPE scalar)
{
	ssize_t j;
STREAM_NT_FOR(a)
	for (j=0; j<array_elements; j++)
	    a[j] = b[j]+scalar*c[j];
}
