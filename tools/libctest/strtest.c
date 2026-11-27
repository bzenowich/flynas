/*
 * strtest: correctness sweep for the libc string routines (aarch64 Arm
 * Optimized Routines import, hw-audit item 3).
 *
 * Every function is checked against a trivial byte-loop reference for
 * src/dst alignments 0..63, lengths 0..1024 plus a few large ones, with
 * guard bytes around the destination, mismatch positions everywhere for
 * the compare functions, and page-end cases (data ending right before a
 * PROT_NONE page) for the scanning functions, which read whole 16-byte
 * chunks and must not fault.
 *
 * Build with -fno-builtin so the calls really go to libc.
 *   strtest [-q]      -q: smaller sweep (alignments 0..15)
 * Exit status 0 when everything matches.
 */
#include <sys/types.h>
#include <sys/mman.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

char *strchrnul(const char *, int);
void *memrchr(const void *, int, size_t);

#define MAXLEN	1024
#define GUARD	64
#define GB	0xa5		/* guard byte */

static int nalign = 64;
static long nfail, ncheck;
static const char *cur;

static uint64_t rs = 0x9e3779b97f4a7c15ULL;
static unsigned
rnd(void)
{
	rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17;
	return (unsigned)(rs >> 11);
}

#define FAIL(...) do {							\
	if (nfail++ < 40) {						\
		printf("FAIL %s: ", cur); printf(__VA_ARGS__); printf("\n"); \
	}								\
} while (0)
#define CHECK(c, ...) do { ncheck++; if (!(c)) FAIL(__VA_ARGS__); } while (0)

/* References: plain loops, kept out of line. */
#define NOI __attribute__((noinline))
static NOI int
r_memcmp(const void *a, const void *b, size_t n)
{
	const unsigned char *p = a, *q = b;
	for (; n; n--, p++, q++)
		if (*p != *q)
			return *p < *q ? -1 : 1;
	return 0;
}
static NOI size_t
r_strlen(const char *s)
{
	size_t n = 0;
	while (s[n])
		n++;
	return n;
}
static NOI const void *
r_memchr(const void *s, int c, size_t n)
{
	const unsigned char *p = s;
	for (; n; n--, p++)
		if (*p == (unsigned char)c)
			return p;
	return NULL;
}
static NOI const void *
r_memrchr(const void *s, int c, size_t n)
{
	const unsigned char *p = (const unsigned char *)s + n;
	while (n--)
		if (*--p == (unsigned char)c)
			return p;
	return NULL;
}
static NOI const char *
r_strchrnul(const char *s, int c)
{
	while (*s && *s != (char)c)
		s++;
	return s;
}
static NOI const char *
r_strrchr(const char *s, int c)
{
	const char *r = NULL;
	for (;; s++) {
		if (*s == (char)c)
			r = s;
		if (!*s)
			return r;
	}
}
static NOI int
r_strncmp(const char *a, const char *b, size_t n)
{
	for (; n; n--, a++, b++) {
		unsigned char x = *a, y = *b;
		if (x != y)
			return x < y ? -1 : 1;
		if (!x)
			return 0;
	}
	return 0;
}
static int sgn(int x) { return (x > 0) - (x < 0); }

static unsigned char *bufA, *bufB, *bufR;	/* 3 * (MAXLEN + 2 * 4096) */
#define BUFSZ	(MAXLEN * 4 + 65536)

static void
fill_rand(unsigned char *p, size_t n, int nonzero)
{
	while (n--) {
		unsigned char c = rnd();
		if (nonzero && c == 0)
			c = 1 + (rnd() % 255);
		*p++ = c;
	}
}

/* dst at bufB + GUARD + align, guards GB on both sides of len. */
static unsigned char *
prep_dst(int align, size_t len)
{
	unsigned char *p = bufB;
	for (size_t i = 0; i < GUARD + align + len + GUARD; i++)
		p[i] = GB;
	return bufB + GUARD + align;
}
static int
guards_ok(int align, size_t len)
{
	unsigned char *p = bufB;
	for (size_t i = 0; i < GUARD + (size_t)align; i++)
		if (p[i] != GB)
			return 0;
	p = bufB + GUARD + align + len;
	for (size_t i = 0; i < GUARD; i++)
		if (p[i] != GB)
			return 0;
	return 1;
}

static size_t lens[MAXLEN + 16];
static int nlens;
static void
init_lens(void)
{
	for (int i = 0; i <= MAXLEN; i++)
		lens[nlens++] = i;
}

/* --- copies --- */
static void
t_memcpy(const char *name, int which)
{
	cur = name;
	for (int sa = 0; sa < nalign; sa++)
	for (int da = 0; da < nalign; da++)
	for (int li = 0; li < nlens; li++) {
		size_t n = lens[li];
		/* the full 64x64 grid for n <= 256, a stride above */
		if (n > 256 && ((sa * 7 + da * 3 + n) % 5) != 0)
			continue;
		unsigned char *s = bufA + GUARD + sa;
		fill_rand(s, n, which >= 3);
		if (which >= 3)
			s[n] = 0;
		unsigned char *d = prep_dst(da, n + (which >= 3));
		void *r;
		switch (which) {
		case 0: r = memcpy(d, s, n); CHECK(r == d, "ret sa=%d da=%d n=%zu", sa, da, n); break;
		case 1: r = memmove(d, s, n); CHECK(r == d, "ret sa=%d da=%d n=%zu", sa, da, n); break;
		case 2: bcopy(s, d, n); break;
		case 3: r = strcpy((char *)d, (char *)s); CHECK(r == d, "ret sa=%d da=%d n=%zu", sa, da, n); break;
		case 4: r = stpcpy((char *)d, (char *)s); CHECK(r == d + n, "ret sa=%d da=%d n=%zu", sa, da, n); break;
		}
		size_t m = n + (which >= 3);
		CHECK(r_memcmp(d, s, m) == 0, "data sa=%d da=%d n=%zu", sa, da, n);
		CHECK(guards_ok(da, m), "guard sa=%d da=%d n=%zu", sa, da, n);
	}
	/* large */
	static const size_t big[] = { 4095, 4096, 4097, 16384 + 7, 65536 - 3, 65536 };
	for (unsigned bi = 0; bi < sizeof(big) / sizeof(big[0]); bi++)
	for (int sa = 0; sa < 16; sa += 3)
	for (int da = 0; da < 16; da += 5) {
		size_t n = big[bi];
		unsigned char *s = bufA + GUARD + sa, *d;
		fill_rand(s, n, which >= 3);
		if (which >= 3)
			s[n] = 0;
		d = prep_dst(da, n + (which >= 3));
		switch (which) {
		case 0: memcpy(d, s, n); break;
		case 1: memmove(d, s, n); break;
		case 2: bcopy(s, d, n); break;
		case 3: strcpy((char *)d, (char *)s); break;
		case 4: stpcpy((char *)d, (char *)s); break;
		}
		size_t m = n + (which >= 3);
		CHECK(r_memcmp(d, s, m) == 0, "big data sa=%d da=%d n=%zu", sa, da, n);
		CHECK(guards_ok(da, m), "big guard sa=%d da=%d n=%zu", sa, da, n);
	}
}

/* memmove/bcopy with overlapping buffers */
static void
t_overlap(const char *name, int bc)
{
	cur = name;
	unsigned char *base = bufB + 8192;
	for (int al = 0; al < 16; al++)
	for (int delta = -150; delta <= 150; delta++)
	for (int li = 0; li < nlens; li++) {
		size_t n = lens[li];
		if (n > 300 && (n + delta + al) % 13)
			continue;
		unsigned char *s = base + al, *d = base + al + delta;
		fill_rand(base - 512, n + 1024, 0);
		memcpy(bufR, base - 512, n + 1024);	/* snapshot */
		/* reference result in bufA */
		for (size_t i = 0; i < n + 1024; i++)
			bufA[i] = bufR[i];
		unsigned char *rs_ = bufR + 512 + al, *rd = bufA + 512 + al + delta;
		for (size_t i = 0; i < n; i++)
			rd[i] = rs_[i];
		if (bc)
			bcopy(s, d, n);
		else
			CHECK(memmove(d, s, n) == d, "ret");
		CHECK(r_memcmp(base - 512, bufA, n + 1024) == 0,
		    "al=%d delta=%d n=%zu", al, delta, n);
	}
}

static void
t_memset(const char *name, int bz)
{
	cur = name;
	static const size_t big[] = { 2048, 4096 + 3, 65536 + 13, 1048576 + 7 };
	for (int da = 0; da < 64; da++) {
		for (int li = 0; li < nlens; li++) {
			size_t n = lens[li];
			int c = (li & 1) ? 0 : (int)(rnd() & 0xff) | 0x100;	/* int c: low byte only */
			if (bz)
				c = 0;
			unsigned char *d = prep_dst(da, n);
			if (bz)
				bzero(d, n);
			else
				CHECK(memset(d, c, n) == d, "ret");
			size_t i;
			for (i = 0; i < n; i++)
				if (d[i] != (unsigned char)c)
					break;
			CHECK(i == n, "data da=%d n=%zu c=%#x at %zu", da, n, c, i);
			CHECK(guards_ok(da, n), "guard da=%d n=%zu", da, n);
		}
	}
	/* big, aligned and not: covers the DC ZVA loop for c == 0 */
	unsigned char *b = malloc(1048576 + 8 + 2 * 4096);
	for (unsigned bi = 0; bi < sizeof(big) / sizeof(big[0]); bi++)
	for (int da = 0; da < 64; da += 7)
	for (int c = 0; c < 2; c++) {
		size_t n = big[bi];
		int v = c ? 0x5a : 0;
		if (bz && c)
			continue;
		memset(b, GB, n + da + 128);	/* our own memset: verified above */
		unsigned char *d = b + 64 + da;
		if (bz)
			bzero(d, n);
		else
			memset(d, v, n);
		size_t i;
		for (i = 0; i < n; i++)
			if (d[i] != v)
				break;
		CHECK(i == n, "big data da=%d n=%zu at %zu", da, n, i);
		int g = 1;
		for (int k = 0; k < 64; k++)
			if (d[-1 - k] != GB || d[n + k] != GB)
				g = 0;
		CHECK(g, "big guard da=%d n=%zu", da, n);
	}
	free(b);
}

/* memcmp/bcmp: sign must match, mismatch at every position */
static void
t_memcmp(const char *name, int bc)
{
	cur = name;
	int na = nalign;
	for (int a = 0; a < na; a++)
	for (int b = 0; b < na; b++) {
		/* full mismatch sweep for small n on a 16x16 grid, sampled above */
		size_t maxn = (a < 16 && b < 16) ? 256 : 48;
		for (size_t n = 0; n <= maxn; n++) {
			unsigned char *p = bufA + GUARD + a, *q = bufB + GUARD + b;
			fill_rand(p, n + 16, 0);
			memcpy(q, p, n);
			q[n] = p[n] ^ 1;	/* byte past the end differs */
			int r = bc ? bcmp(p, q, n) : memcmp(p, q, n);
			CHECK(r == 0, "equal a=%d b=%d n=%zu r=%d", a, b, n, r);
			for (size_t pos = 0; pos < n; pos++) {
				unsigned char o = q[pos];
				/* 0x01 vs 0xfe catches signed compares */
				q[pos] = (pos & 1) ? (unsigned char)(p[pos] + 1 + (rnd() % 255)) : (unsigned char)~p[pos];
				r = bc ? bcmp(p, q, n) : memcmp(p, q, n);
				if (bc)
					CHECK(r != 0, "a=%d b=%d n=%zu pos=%zu", a, b, n, pos);
				else
					CHECK(sgn(r) == r_memcmp(p, q, n),
					    "a=%d b=%d n=%zu pos=%zu r=%d", a, b, n, pos, r);
				q[pos] = o;
			}
		}
	}
	/* long buffers, mismatch at sampled positions */
	for (int a = 0; a < na; a += 5)
	for (int li = 0; li < nlens; li += 37) {
		size_t n = lens[li] + 4096 * (li & 1);
		unsigned char *p = bufA + GUARD + a, *q = bufB + GUARD + 3;
		fill_rand(p, n, 0);
		memcpy(q, p, n);
		CHECK((bc ? bcmp(p, q, n) : memcmp(p, q, n)) == 0, "long equal n=%zu", n);
		for (size_t pos = 0; pos < n; pos += 1 + rnd() % 97) {
			q[pos] ^= 0x80;
			int r = bc ? bcmp(p, q, n) : memcmp(p, q, n);
			CHECK(bc ? r != 0 : sgn(r) == r_memcmp(p, q, n), "long n=%zu pos=%zu", n, pos);
			q[pos] ^= 0x80;
		}
	}
}

static void
t_memchr(const char *name, int rev)
{
	cur = name;
	for (int a = 0; a < 64; a++)
	for (int li = 0; li < nlens; li++) {
		size_t n = lens[li];
		unsigned char *p = bufA + GUARD + a;
		int c = (li % 3 == 0) ? 0 : (li % 3 == 1) ? 0xff : 0x41;
		/* data without c, c around the buffer */
		fill_rand(p - 32, n + 64, 0);
		for (size_t i = 0; i < n + 64; i++)
			if (p[i - 32] == (unsigned char)c)
				p[i - 32] ^= 0x10;
		p[-1] = c; p[n] = c;
		const void *r = rev ? memrchr(p, c | 0x100, n) : memchr(p, c | 0x100, n);
		CHECK(r == NULL, "none a=%d n=%zu c=%#x got %p", a, n, c, r);
		size_t step = n <= 128 ? 1 : 1 + n / 61;
		for (size_t pos = 0; pos < n; pos += step) {
			p[pos] = c;
			if (pos + 5 < n)
				p[pos + 5] = c;	/* a second hit */
			r = rev ? memrchr(p, c, n) : memchr(p, c, n);
			const void *e = rev ? r_memrchr(p, c, n) : r_memchr(p, c, n);
			CHECK(r == e, "a=%d n=%zu pos=%zu", a, n, pos);
			p[pos] = c ^ 0x10;
			if (pos + 5 < n)
				p[pos + 5] = c ^ 0x10;
		}
	}
	/* huge n with a hit (memchr only: SIZE_MAX means "no limit") */
	if (!rev) {
		unsigned char *p = bufA + 100;
		memset(p, 'x', 300);
		p[200] = 'y';
		CHECK(memchr(p, 'y', SIZE_MAX) == p + 200, "SIZE_MAX");
		CHECK(memchr(p, 'y', 201) == p + 200, "n=201");
		CHECK(memchr(p, 'y', 200) == NULL, "n=200");
	}
}

/* strlen, strnlen */
static void
t_strlen(void)
{
	cur = "strlen/strnlen";
	for (int a = 0; a < 64; a++)
	for (int li = 0; li < nlens; li++) {
		size_t n = lens[li];
		char *s = (char *)bufA + GUARD + a;
		fill_rand((unsigned char *)s - 32, n + 64, 1);
		s[n] = 0;
		CHECK(strlen(s) == n && r_strlen(s) == n, "strlen a=%d n=%zu got %zu", a, n, strlen(s));
		size_t ms[] = { 0, n ? n - 1 : 0, n, n + 1, n + 17, n + 100, SIZE_MAX, n / 2, 15, 16, 17 };
		for (unsigned k = 0; k < sizeof(ms) / sizeof(ms[0]); k++) {
			size_t e = ms[k] < n ? ms[k] : n;
			CHECK(strnlen(s, ms[k]) == e, "strnlen a=%d n=%zu max=%zu got %zu", a, n, ms[k], strnlen(s, ms[k]));
		}
	}
}

/* strchr, strrchr, strchrnul, index, rindex */
static void
t_strchr(void)
{
	cur = "strchr/strrchr/strchrnul/index/rindex";
	for (int a = 0; a < 64; a++)
	for (int li = 0; li < nlens; li++) {
		size_t n = lens[li];
		if (n > 300 && (n + a) % 7)
			continue;
		char *s = (char *)bufA + GUARD + a;
		int cs[] = { 'A', 0xe9, 0 };
		int c = cs[li % 3];
		fill_rand((unsigned char *)s - 32, n + 64, 1);
		for (size_t i = 0; i < n + 32; i++)
			if (s[i] == (char)c)
				s[i] ^= 0x10;
		s[n] = 0;
		s[n + 1] = c;	/* after the NUL: must not be found */
		s[-1] = c;
		size_t step = n <= 128 ? 1 : 1 + n / 41;
		for (size_t pos = 0; pos <= n; pos += step) {
			char o = s[pos];
			if (c && pos < n)
				s[pos] = c;
			int cc = c | (li & 4 ? 0x100 : 0);	/* int c converts to char */
			const char *e1 = r_strchrnul(s, c);
			const char *e = *e1 ? e1 : (c ? NULL : e1);
			const char *er = r_strrchr(s, c);
			CHECK(strchr(s, cc) == e, "strchr a=%d n=%zu pos=%zu c=%#x", a, n, pos, cc);
			CHECK(index(s, cc) == e, "index a=%d n=%zu pos=%zu", a, n, pos);
			CHECK(strchrnul(s, cc) == e1, "strchrnul a=%d n=%zu pos=%zu c=%#x", a, n, pos, cc);
			CHECK(strrchr(s, cc) == er, "strrchr a=%d n=%zu pos=%zu c=%#x", a, n, pos, cc);
			CHECK(rindex(s, cc) == er, "rindex a=%d n=%zu pos=%zu", a, n, pos);
			if (c && pos + 3 < n) {	/* second occurrence: strrchr finds it */
				char o2 = s[pos + 3];
				s[pos + 3] = c;
				CHECK(strrchr(s, c) == s + pos + 3, "strrchr 2nd a=%d n=%zu pos=%zu", a, n, pos);
				CHECK(strchr(s, c) == s + pos, "strchr 2nd a=%d n=%zu pos=%zu", a, n, pos);
				s[pos + 3] = o2;
			}
			s[pos] = o;
		}
	}
}

/* strcmp, strncmp */
static void
t_strcmp(void)
{
	cur = "strcmp/strncmp";
	for (int a = 0; a < nalign; a++)
	for (int b = 0; b < nalign; b++) {
		size_t maxn = (a < 16 && b < 16) ? 300 : 40;
		for (size_t n = 0; n <= maxn; n += (n < 80 ? 1 : 7)) {
			char *p = (char *)bufA + GUARD + a, *q = (char *)bufB + GUARD + b;
			fill_rand((unsigned char *)p, n + 32, 1);
			p[n] = 0;
			memcpy(q, p, n + 1);
			q[n + 1] = p[n + 1] ^ 1;	/* differs after the NUL */
			CHECK(strcmp(p, q) == 0, "equal a=%d b=%d n=%zu", a, b, n);
			CHECK(strncmp(p, q, n + 10) == 0, "nequal a=%d b=%d n=%zu", a, b, n);
			CHECK(strncmp(p, q, SIZE_MAX) == 0, "nequal max a=%d b=%d n=%zu", a, b, n);
			for (size_t pos = 0; pos <= n; pos++) {
				char o = q[pos];
				if (pos == n)
					q[pos] = 1 + rnd() % 255;	/* q longer */
				else if (pos & 1)
					q[pos] = 0;			/* q shorter */
				else
					q[pos] = (char)~p[pos] ? (char)~p[pos] : 0x7f;
				int e = r_strncmp(p, q, SIZE_MAX);
				int r = strcmp(p, q);
				CHECK(sgn(r) == e, "a=%d b=%d n=%zu pos=%zu r=%d e=%d", a, b, n, pos, r, e);
				size_t ns[] = { pos, pos + 1, pos + 2, n + 5, pos ? pos - 1 : 0, SIZE_MAX };
				for (unsigned k = 0; k < sizeof(ns) / sizeof(ns[0]); k++) {
					int en = r_strncmp(p, q, ns[k]);
					int rn = strncmp(p, q, ns[k]);
					CHECK(sgn(rn) == en, "strncmp a=%d b=%d n=%zu pos=%zu lim=%zu r=%d e=%d",
					    a, b, n, pos, ns[k], rn, en);
				}
				q[pos] = o;
			}
		}
	}
}

/*
 * Page-end cases: the data ends at the last byte of a page whose
 * successor is PROT_NONE (and for memrchr starts at the first byte of a
 * page whose predecessor is PROT_NONE).
 */
static void
t_pageend(void)
{
	long pg = sysconf(_SC_PAGESIZE);
	unsigned char *m = mmap(NULL, 4 * pg, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	unsigned char *m2 = mmap(NULL, 4 * pg, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	if (m == MAP_FAILED || m2 == MAP_FAILED) {
		perror("mmap");
		exit(2);
	}
	/* layout: [NONE][data page][data page][NONE] */
	mprotect(m, pg, PROT_NONE);
	mprotect(m + 3 * pg, pg, PROT_NONE);
	mprotect(m2, pg, PROT_NONE);
	mprotect(m2 + 3 * pg, pg, PROT_NONE);
	unsigned char *end = m + 3 * pg, *end2 = m2 + 3 * pg;	/* first unmapped byte */
	unsigned char *start = m + pg;

	cur = "pageend";
	for (size_t n = 0; n <= 300; n++) {
		/* string of n chars + NUL ending at the page end */
		char *s = (char *)end - n - 1;
		char *t = (char *)end2 - n - 1;
		fill_rand((unsigned char *)s, n, 1);
		for (size_t i = 0; i < n; i++)
			if (s[i] == 'Z')
				s[i] = 'Y';
		s[n] = 0;
		memcpy(t, s, n + 1);
		CHECK(strlen(s) == n, "strlen n=%zu", n);
		CHECK(strnlen(s, n + 1000) == n, "strnlen n=%zu", n);
		CHECK(strchr(s, 'Z') == NULL, "strchr none n=%zu", n);
		CHECK(strchr(s, 0) == s + n, "strchr nul n=%zu", n);
		CHECK(strchrnul(s, 'Z') == s + n, "strchrnul n=%zu", n);
		CHECK(strrchr(s, 'Z') == NULL, "strrchr n=%zu", n);
		CHECK(strcmp(s, t) == 0, "strcmp both at end n=%zu", n);
		CHECK(strncmp(s, t, n + 1000) == 0, "strncmp both at end n=%zu", n);
		CHECK(strncmp(s, t, SIZE_MAX) == 0, "strncmp max n=%zu", n);
		/* one at the page end, the other at every offset in a page */
		for (int off = 0; off < 64; off++) {
			char *u = (char *)start + 100 + off;
			memcpy(u, s, n + 1);
			CHECK(strcmp(s, u) == 0 && strcmp(u, s) == 0, "strcmp off=%d n=%zu", off, n);
			CHECK(strncmp(s, u, n + 50) == 0 && strncmp(u, s, n + 50) == 0, "strncmp off=%d n=%zu", off, n);
			if (n) {
				u[n - 1] ^= 0x20;
				CHECK(sgn(strcmp(s, u)) == r_strncmp(s, u, SIZE_MAX), "strcmp diff off=%d n=%zu", off, n);
				u[n - 1] ^= 0x20;
			}
			/* u longer than s: the compare stops at s's NUL */
			u[n] = 'q'; u[n + 1] = 0;
			CHECK(strcmp(s, u) < 0 && strcmp(u, s) > 0, "strcmp longer off=%d n=%zu", off, n);
			char *d = (char *)start + 600 + off;
			CHECK(strcpy(d, s) == d && r_memcmp(d, s, n + 1) == 0, "strcpy off=%d n=%zu", off, n);
			CHECK(stpcpy(d, s) == d + n, "stpcpy off=%d n=%zu", off, n);
		}
		/* a buffer of n bytes ending at the page end */
		unsigned char *b = end - n;
		unsigned char *b2 = end2 - n;
		for (size_t i = 0; i < n; i++)
			if (b[i] == 'Z')
				b[i] = 'Y';
		memcpy(b2, b, n);
		CHECK(memchr(b, 'Z', n) == NULL, "memchr none n=%zu", n);
		CHECK(memrchr(b, 'Z', n) == NULL, "memrchr none n=%zu", n);
		CHECK(memcmp(b, b2, n) == 0, "memcmp n=%zu", n);
		CHECK(bcmp(b, b2, n) == 0, "bcmp n=%zu", n);
		if (n)
			CHECK(memchr(b, b[n - 1], n) == r_memchr(b, b[n - 1], n), "memchr last n=%zu", n);
		/* copies ending at the page end, both directions */
		memcpy(b2, start + 7, n);
		CHECK(r_memcmp(b2, start + 7, n) == 0, "memcpy dst end n=%zu", n);
		memmove(start + 9, b, n);
		CHECK(r_memcmp(start + 9, b, n) == 0, "memmove src end n=%zu", n);
		memset(b, 'Y', n);
		bzero(b2, n);
		/* a buffer starting right after a PROT_NONE page */
		unsigned char *f = start;
		fill_rand(f, n, 0);
		for (size_t i = 0; i < n; i++)
			if (f[i] == 'Z')
				f[i] = 'Y';
		CHECK(memrchr(f, 'Z', n) == NULL, "memrchr start none n=%zu", n);
		CHECK(memchr(f, 'Z', n) == NULL, "memchr start none n=%zu", n);
		if (n)
			CHECK(memrchr(f, f[0], n) == r_memrchr(f, f[0], n), "memrchr first n=%zu", n);
		unsigned char *f2 = m2 + pg;
		memcpy(f2, f, n);
		CHECK(memcmp(f, f2, n) == 0, "memcmp start n=%zu", n);
		CHECK(memcpy(f2, end - n, n) == f2, "memcpy start/end n=%zu", n);
		CHECK(memmove(end2 - n, f, n) == end2 - n, "memmove n=%zu", n);
		memset(f, 0, n);
	}
	munmap(m, 4 * pg);
	munmap(m2, 4 * pg);
}

int
main(int argc, char **argv)
{
	if (argc > 1 && strcmp(argv[1], "-q") == 0)
		nalign = 16;
	bufA = malloc(BUFSZ);
	bufB = malloc(BUFSZ);
	bufR = malloc(BUFSZ);
	init_lens();

	t_memcpy("memcpy", 0);
	t_memcpy("memmove (no overlap)", 1);
	t_memcpy("bcopy (no overlap)", 2);
	t_memcpy("strcpy", 3);
	t_memcpy("stpcpy", 4);
	t_overlap("memmove overlap", 0);
	t_overlap("bcopy overlap", 1);
	t_memset("memset", 0);
	t_memset("bzero", 1);
	t_memcmp("memcmp", 0);
	t_memcmp("bcmp", 1);
	t_memchr("memchr", 0);
	t_memchr("memrchr", 1);
	t_strlen();
	t_strchr();
	t_strcmp();
	t_pageend();
	printf("strtest: %ld checks, %ld failures\n", ncheck, nfail);
	return nfail != 0;
}
