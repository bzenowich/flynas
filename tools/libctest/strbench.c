/*
 * strbench: libc string routine microbenchmark (hw-audit E3).
 *
 * memcpy 16 B - 1 MB aligned and misaligned (src ^ dst mod 16 != 0),
 * memcpy 4 KB at every dst misalignment mod 16, memset, strlen, memcmp,
 * memchr, strchr, strcmp.  Prints MB/s (and ns/call for small sizes).
 * Build with -fno-builtin so the calls really go to libc.
 * With -DOR_VARIANTS, also times upstream's two memcpy variants
 * (link the contrib memcpy.S and memcpy-advsimd.S objects in).
 *
 *   strbench [-t SECONDS_PER_ROW]   default 0.25
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double rowtime = 0.25;
static volatile uintptr_t sink;

static double
now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec * 1e-9;
}

enum op { MEMCPY, MEMSET, STRLEN, MEMCMP, MEMCHR, STRCHR, STRCMP, OR_GP, OR_SIMD };
static const char *opname[] = { "memcpy", "memset", "strlen", "memcmp", "memchr",
    "strchr", "strcmp", "or_memcpy_gp", "or_memcpy_simd" };

#ifdef OR_VARIANTS
void *__memcpy_aarch64(void *, const void *, size_t);
void *__memcpy_aarch64_simd(void *, const void *, size_t);
#endif

static unsigned char *A, *B;
#define BUF	(2 * 1048576 + 4096)

/* run op over n bytes (calls per batch chosen so a batch is ~1 ms) */
static void
run(enum op op, unsigned char *d, unsigned char *s, size_t n, long iters)
{
	uintptr_t acc = 0;
	for (long i = 0; i < iters; i++) {
		switch (op) {
		case MEMCPY: acc += (uintptr_t)memcpy(d, s, n); break;
		case MEMSET: acc += (uintptr_t)memset(d, (int)i, n); break;
		case STRLEN: acc += strlen((char *)s); break;
		case MEMCMP: acc += memcmp(d, s, n); break;
		case MEMCHR: acc += (uintptr_t)memchr(s, 'Z', n); break;
		case STRCHR: acc += (uintptr_t)strchr((char *)s, 'Z'); break;
		case STRCMP: acc += strcmp((char *)d, (char *)s); break;
#ifdef OR_VARIANTS
		case OR_GP: acc += (uintptr_t)__memcpy_aarch64(d, s, n); break;
		case OR_SIMD: acc += (uintptr_t)__memcpy_aarch64_simd(d, s, n); break;
#else
		default: break;
#endif
		}
	}
	sink += acc;
}

static void
bench(enum op op, size_t n, int doff, int soff, const char *tag)
{
	unsigned char *d = B + doff, *s = A + soff;
	/* string ops: n non-'Z' chars and a NUL; d a copy of s */
	if (op == STRLEN || op == STRCHR || op == STRCMP || op == MEMCHR || op == MEMCMP) {
		memset(s, 'a', n);
		s[n] = 0;
		memcpy(d, s, n + 1);
	}
	/* calibrate */
	long iters = 1;
	double t;
	for (;;) {
		double t0 = now();
		run(op, d, s, n, iters);
		t = now() - t0;
		if (t > 0.02)
			break;
		iters *= 4;
	}
	iters = (long)(iters * rowtime / t) + 1;
	double best = 1e9;
	for (int rep = 0; rep < 3; rep++) {
		double t0 = now();
		run(op, d, s, n, iters);
		t = now() - t0;
		if (t < best)
			best = t;
	}
	double ns = best / iters * 1e9;
	double mbs = (double)n * iters / best / 1e6;
	printf("%-15s %-9s %8zu %10.1f %10.2f\n", opname[op], tag, n, mbs, ns);
	fflush(stdout);
}

int
main(int argc, char **argv)
{
	if (argc > 2 && strcmp(argv[1], "-t") == 0)
		rowtime = atof(argv[2]);
	A = aligned_alloc(4096, BUF);
	B = aligned_alloc(4096, BUF);
	memset(A, 1, BUF);
	memset(B, 2, BUF);
	static const size_t sz[] = { 16, 64, 256, 1024, 4096, 16384, 65536, 262144, 1048576 };
#define NSZ (sizeof(sz) / sizeof(sz[0]))
	printf("%-15s %-9s %8s %10s %10s\n", "func", "variant", "bytes", "MB/s", "ns/call");
	for (unsigned i = 0; i < NSZ; i++)
		bench(MEMCPY, sz[i], 0, 0, "aligned");
	for (unsigned i = 0; i < NSZ; i++)
		bench(MEMCPY, sz[i], 5, 1, "mis(5,1)");
	for (int off = 0; off < 16; off++) {
		char tag[16];
		snprintf(tag, sizeof(tag), "dst+%d", off);
		bench(MEMCPY, 4096, off, 0, tag);
	}
	for (unsigned i = 0; i < NSZ; i++)
		bench(MEMSET, sz[i], 0, 0, "aligned");
	for (unsigned i = 0; i < NSZ; i++)
		bench(MEMSET, sz[i], 3, 0, "dst+3");
	static const size_t ssz[] = { 8, 32, 256, 4096, 65536 };
	for (unsigned i = 0; i < 5; i++)
		bench(STRLEN, ssz[i], 0, 0, "aligned");
	for (unsigned i = 0; i < 5; i++)
		bench(STRLEN, ssz[i], 0, 7, "src+7");
	for (unsigned i = 0; i < 5; i++)
		bench(STRCHR, ssz[i], 0, 3, "src+3");
	for (unsigned i = 0; i < 5; i++)
		bench(STRCMP, ssz[i], 1, 6, "mis(1,6)");
	static const size_t msz[] = { 16, 64, 256, 4096, 65536 };
	for (unsigned i = 0; i < 5; i++)
		bench(MEMCMP, msz[i], 0, 0, "aligned");
	for (unsigned i = 0; i < 5; i++)
		bench(MEMCMP, msz[i], 3, 9, "mis(3,9)");
	for (unsigned i = 0; i < 5; i++)
		bench(MEMCHR, msz[i], 0, 5, "src+5");
#ifdef OR_VARIANTS
	for (unsigned i = 0; i < NSZ; i++) {
		bench(OR_GP, sz[i], 0, 0, "aligned");
		bench(OR_SIMD, sz[i], 0, 0, "aligned");
	}
	for (unsigned i = 0; i < NSZ; i++) {
		bench(OR_GP, sz[i], 5, 1, "mis(5,1)");
		bench(OR_SIMD, sz[i], 5, 1, "mis(5,1)");
	}
#endif
	return 0;
}
