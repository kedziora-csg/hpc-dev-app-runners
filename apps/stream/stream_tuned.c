/*-----------------------------------------------------------------------------
 * stream_tuned.c -- the four STREAM kernels with non-temporal stores.
 *
 * Built into stream_mpi.c's TUNED hook in place of McCalpin's stubs (the
 * block between "stubs for" and "end of stubs"), by apps/stream/build.sh.
 * Results from it are "tuned STREAM benchmark results" under the STREAM
 * license's rule 3b, and extract labels them kernels=tuned.
 *
 * Why: Scale, Add and Triad written with ordinary stores read each
 * destination line into cache before writing it (read-for-ownership), a
 * transfer STREAM does not count.  None of gcc 14, icx 2026.1 or nvc 26.5
 * emits streaming stores for these loops from any flag tried (checked
 * 2026-12-07 with objdump: -qopt-streaming-stores=always and -Mnontemporal
 * change nothing in the kernels), so the stores are written here, the way
 * vendors' tuned STREAM results are.
 *
 * The arrays are posix_memalign'ed to 64 bytes in stream_mpi.c, so every
 * 8-element block is one aligned cache line.  Blocks are shared out with a
 * static schedule, as the initialisation loop shares out elements, so each
 * thread streams the pages it first touched (to within one block a thread).
 * Each thread fences its own stores before the parallel region ends.
 * The tail of fewer than 8 elements is plain C, after the region.
 *---------------------------------------------------------------------------*/
#if !defined(__AVX__)
#  error "stream_tuned.c needs AVX (-march= or -tp= for an AVX2 target)"
#endif
#include <immintrin.h>

#define STREAM_NT_BLOCK 8   /* doubles in a 64-byte line */

/* One 32-byte non-temporal store.  gcc and icx emit vmovntpd for the
 * intrinsic; nvc 26.5 compiles it to an ordinary store (checked 2026-12-07:
 * no movnt in the binary at -O2 or -O3, with or without -Mnontemporal), so
 * for nvc the instruction is written out.  build.sh counts vmovntpd in the
 * tuned binary and fails the build if there are none. */
#if defined(__NVCOMPILER)
static inline void nt_store(double *p, __m256d v)
{
	__asm__ volatile ("vmovntpd %1, %0" : "=m" (*(__m256d *) p) : "x" (v));
}
#else
#  define nt_store(p, v) _mm256_stream_pd((p), (v))
#endif

void tuned_STREAM_Copy()
{
	ssize_t j, nb = array_elements / STREAM_NT_BLOCK;
#pragma omp parallel
	{
#pragma omp for schedule(static)
	for (j = 0; j < nb; j++) {
		const double *s = a + j*STREAM_NT_BLOCK;
		double *d = c + j*STREAM_NT_BLOCK;
		nt_store(d,     _mm256_load_pd(s));
		nt_store(d + 4, _mm256_load_pd(s + 4));
	}
	_mm_sfence();
	}
	for (j = nb*STREAM_NT_BLOCK; j < array_elements; j++)
		c[j] = a[j];
}

void tuned_STREAM_Scale(STREAM_TYPE scalar)
{
	ssize_t j, nb = array_elements / STREAM_NT_BLOCK;
	const __m256d q = _mm256_set1_pd(scalar);
#pragma omp parallel
	{
#pragma omp for schedule(static)
	for (j = 0; j < nb; j++) {
		const double *s = c + j*STREAM_NT_BLOCK;
		double *d = b + j*STREAM_NT_BLOCK;
		nt_store(d,     _mm256_mul_pd(q, _mm256_load_pd(s)));
		nt_store(d + 4, _mm256_mul_pd(q, _mm256_load_pd(s + 4)));
	}
	_mm_sfence();
	}
	for (j = nb*STREAM_NT_BLOCK; j < array_elements; j++)
		b[j] = scalar*c[j];
}

void tuned_STREAM_Add()
{
	ssize_t j, nb = array_elements / STREAM_NT_BLOCK;
#pragma omp parallel
	{
#pragma omp for schedule(static)
	for (j = 0; j < nb; j++) {
		const double *x = a + j*STREAM_NT_BLOCK, *y = b + j*STREAM_NT_BLOCK;
		double *d = c + j*STREAM_NT_BLOCK;
		nt_store(d,     _mm256_add_pd(_mm256_load_pd(x),     _mm256_load_pd(y)));
		nt_store(d + 4, _mm256_add_pd(_mm256_load_pd(x + 4), _mm256_load_pd(y + 4)));
	}
	_mm_sfence();
	}
	for (j = nb*STREAM_NT_BLOCK; j < array_elements; j++)
		c[j] = a[j]+b[j];
}

void tuned_STREAM_Triad(STREAM_TYPE scalar)
{
	ssize_t j, nb = array_elements / STREAM_NT_BLOCK;
	const __m256d q = _mm256_set1_pd(scalar);
#pragma omp parallel
	{
#pragma omp for schedule(static)
	for (j = 0; j < nb; j++) {
		const double *x = b + j*STREAM_NT_BLOCK, *y = c + j*STREAM_NT_BLOCK;
		double *d = a + j*STREAM_NT_BLOCK;
		/* b + scalar*c, as McCalpin's kernel: a multiply and an add, not an
		   FMA, so the validation sees the same rounding */
		nt_store(d,     _mm256_add_pd(_mm256_load_pd(x),     _mm256_mul_pd(q, _mm256_load_pd(y))));
		nt_store(d + 4, _mm256_add_pd(_mm256_load_pd(x + 4), _mm256_mul_pd(q, _mm256_load_pd(y + 4))));
	}
	_mm_sfence();
	}
	for (j = nb*STREAM_NT_BLOCK; j < array_elements; j++)
		a[j] = b[j]+scalar*c[j];
}
