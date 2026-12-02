/*
 * vectors.c: generate and check the Drive chunking test vectors
 * (docs/drive-api.md §9.4) against the C FastCDC + BLAKE3.
 *
 *   sh tools/drive/vectors/run.sh            build on the host and check
 *   vectors gen spec.txt > vectors.txt       regenerate the expected values
 *   vectors check vectors.txt                check, feeding each input in
 *                                            several buffer splits
 * File format: see spec.txt.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "fastcdc.h"
#include "blake3.h"

#define MAXSEG	16
#define MAXCH	256

struct seg { int prng; uint32_t seed; uint64_t skip, len; int fill; };
struct chunk { uint64_t off, len; char hex[65]; };
struct vec {
	char name[64];
	int nseg; struct seg seg[MAXSEG];
	uint64_t size;
	int nch; struct chunk ch[MAXCH];
	char manifest[65], file[65];
};

/* xorshift32 (Marsaglia), each state word emitted little-endian */
static uint32_t
xs32(uint32_t x)
{
	x ^= x << 13;
	x ^= x >> 17;
	x ^= x << 5;
	return x;
}

static uint8_t *
gen_input(const struct vec *v, uint64_t *lenp)
{
	uint64_t tot = 0, o = 0, i;
	uint8_t *b;
	int s;

	for (s = 0; s < v->nseg; s++)
		tot += v->seg[s].len;
	b = malloc(tot ? tot : 1);
	for (s = 0; s < v->nseg; s++) {
		const struct seg *g = &v->seg[s];
		if (!g->prng) {
			memset(b + o, g->fill, g->len);
			o += g->len;
			continue;
		}
		uint32_t x = g->seed, w = 0;
		for (i = 0; i < g->skip + g->len; i++) {
			if ((i & 3) == 0) {
				x = xs32(x);
				w = x;
			}
			if (i >= g->skip)
				b[o++] = (uint8_t)(w >> (8 * (i & 3)));
		}
	}
	*lenp = tot;
	return b;
}

static void
hex(const uint8_t *h, char *out)
{
	int i;
	for (i = 0; i < 32; i++)
		sprintf(out + 2 * i, "%02x", h[i]);
}

static void
b3hex(const uint8_t *p, size_t n, char *out, uint8_t *raw)
{
	blake3_hasher h;
	uint8_t r[32];
	blake3_hasher_init(&h);
	blake3_hasher_update(&h, p, n);
	blake3_hasher_finalize(&h, r, 32);
	if (raw)
		memcpy(raw, r, 32);
	hex(r, out);
}

/* chunk the input feeding pieces of `step` bytes (0 = varying sizes),
 * with a cut array of ncap entries; fills ch[] and returns the count */
static int
chunk_input(const uint8_t *b, uint64_t len, size_t step, size_t ncap,
    uint64_t *ends)
{
	fastcdc_state s;
	size_t cuts[64], k;
	uint64_t at = 0, base, last;
	uint32_t r = 12345;
	int n = 0;

	fastcdc_init(&s);
	while (at < len) {
		size_t piece = step;
		if (piece == 0) {
			r = xs32(r);
			piece = 1 + r % 300000;
		}
		if (piece > len - at)
			piece = (size_t)(len - at);
		base = at;
		size_t off = 0;
		for (;;) {
			k = fastcdc_update(&s, b + base + off, piece - off, cuts, ncap);
			for (size_t j = 0; j < k; j++)
				ends[n++] = base + off + cuts[j];
			if (k < ncap)
				break;
			off += cuts[k - 1];
		}
		at += piece;
	}
	last = fastcdc_finish(&s);
	if (last)
		ends[n++] = len;
	if (last && n > 1 && ends[n - 1] - ends[n - 2] != last)
		return -1;
	if (last && n == 1 && ends[0] != last)
		return -1;
	return n;
}

/* chunk list + hashes + manifest for one vector */
static void
compute(struct vec *v, const uint8_t *b, uint64_t len)
{
	uint64_t ends[MAXCH];
	uint8_t raw[32], *man;
	int n = chunk_input(b, len, len ? (size_t)len : 1, 64, ends), i;
	uint64_t o = 0;

	if (n < 0 || n > MAXCH) {
		fprintf(stderr, "%s: chunking failed\n", v->name);
		exit(1);
	}
	man = malloc(36 * (size_t)n + 1);
	for (i = 0; i < n; i++) {
		uint64_t l = ends[i] - o;
		v->ch[i].off = o;
		v->ch[i].len = l;
		b3hex(b + o, (size_t)l, v->ch[i].hex, raw);
		memcpy(man + 36 * i, raw, 32);
		man[36 * i + 32] = (uint8_t)l;
		man[36 * i + 33] = (uint8_t)(l >> 8);
		man[36 * i + 34] = (uint8_t)(l >> 16);
		man[36 * i + 35] = (uint8_t)(l >> 24);
		o = ends[i];
	}
	v->nch = n;
	v->size = len;
	b3hex(man, 36 * (size_t)n, v->manifest, NULL);
	b3hex(b, (size_t)len, v->file, NULL);
	free(man);
}

/* read the next vector; returns 0 at EOF */
static int
read_vec(FILE *f, struct vec *v)
{
	char line[512];
	int in = 0;

	memset(v, 0, sizeof(*v));
	while (fgets(line, sizeof(line), f)) {
		char w[16] = "";
		if (line[0] == '#' || sscanf(line, "%15s", w) != 1)
			continue;
		if (!strcmp(w, "vector")) {
			sscanf(line, "vector %63s", v->name);
			in = 1;
		} else if (!in) {
			fprintf(stderr, "line outside a vector: %s", line);
			exit(1);
		} else if (!strcmp(w, "prng")) {
			struct seg *g = &v->seg[v->nseg++];
			unsigned long seed;
			g->prng = 1;
			sscanf(line, "prng %lu %lu %lu", &seed,
			    (unsigned long *)&g->skip, (unsigned long *)&g->len);
			g->seed = (uint32_t)seed;
		} else if (!strcmp(w, "fill")) {
			struct seg *g = &v->seg[v->nseg++];
			sscanf(line, "fill %i %lu", &g->fill, (unsigned long *)&g->len);
		} else if (!strcmp(w, "size")) {
			sscanf(line, "size %lu", (unsigned long *)&v->size);
		} else if (!strcmp(w, "chunk")) {
			struct chunk *c = &v->ch[v->nch++];
			sscanf(line, "chunk %lu %lu %64s", (unsigned long *)&c->off,
			    (unsigned long *)&c->len, c->hex);
		} else if (!strcmp(w, "manifest")) {
			sscanf(line, "manifest %64s", v->manifest);
		} else if (!strcmp(w, "file")) {
			sscanf(line, "file %64s", v->file);
		} else if (!strcmp(w, "end")) {
			return 1;
		}
	}
	return 0;
}

static void
print_vec(const struct vec *v)
{
	int i;
	printf("vector %s\n", v->name);
	for (i = 0; i < v->nseg; i++) {
		const struct seg *g = &v->seg[i];
		if (g->prng)
			printf("prng %u %lu %lu\n", g->seed, (unsigned long)g->skip,
			    (unsigned long)g->len);
		else
			printf("fill %d %lu\n", g->fill, (unsigned long)g->len);
	}
	printf("size %lu\n", (unsigned long)v->size);
	for (i = 0; i < v->nch; i++)
		printf("chunk %lu %lu %s\n", (unsigned long)v->ch[i].off,
		    (unsigned long)v->ch[i].len, v->ch[i].hex);
	printf("manifest %s\nfile %s\nend\n\n", v->manifest, v->file);
}

int
main(int argc, char **argv)
{
	static struct vec v, got;
	FILE *f;
	int fails = 0, nvec = 0;

	if (argc != 3 || (strcmp(argv[1], "gen") && strcmp(argv[1], "check"))) {
		fprintf(stderr, "usage: vectors gen|check FILE\n");
		return 2;
	}
	if (!(f = fopen(argv[2], "r"))) {
		perror(argv[2]);
		return 2;
	}
	if (!strcmp(argv[1], "gen")) {
		printf("# Drive chunking test vectors (docs/drive-api.md §9.4).\n"
		    "# Generated by tools/drive/vectors/vectors.c from spec.txt; "
		    "do not edit.\n\n");
		while (read_vec(f, &v)) {
			uint64_t len;
			uint8_t *b = gen_input(&v, &len);
			compute(&v, b, len);
			print_vec(&v);
			free(b);
		}
		return 0;
	}
	while (read_vec(f, &v)) {
		static const size_t steps[] = { 0 /* whole */, 1, 4093, 65536,
		    1048576, 0 /* varying */ };
		uint64_t len, ends[MAXCH];
		uint8_t *b = gen_input(&v, &len);
		int bad = 0;

		nvec++;
		got = v;
		compute(&got, b, len);
		if (got.size != v.size || got.nch != v.nch ||
		    strcmp(got.manifest, v.manifest) || strcmp(got.file, v.file))
			bad = 1;
		for (int i = 0; !bad && i < v.nch; i++)
			if (got.ch[i].off != v.ch[i].off || got.ch[i].len != v.ch[i].len ||
			    strcmp(got.ch[i].hex, v.ch[i].hex))
				bad = 1;
		/* the cut points must not depend on the buffer split or ncap */
		for (size_t si = 0; !bad && si < sizeof(steps) / sizeof(steps[0]); si++) {
			size_t step = steps[si];
			if (si == 0)
				step = len ? (size_t)len : 1;
			if (step == 1 && len > 6000000)
				continue;	/* byte-at-a-time: smaller inputs only */
			for (size_t ncap = 1; ncap <= 64 && !bad; ncap += 63) {
				int n = chunk_input(b, len, step, ncap, ends);
				if (n != v.nch)
					bad = 2;
				for (int i = 0; !bad && i < n; i++)
					if (ends[i] != v.ch[i].off + v.ch[i].len)
						bad = 2;
				if (bad)
					fprintf(stderr, "  step %zu ncap %zu\n", step, ncap);
			}
		}
		printf("%-16s %9lu bytes %3d chunks  %s\n", v.name,
		    (unsigned long)len, v.nch, bad ? "FAIL" : "ok");
		fails += bad != 0;
		free(b);
	}
	printf("%d vectors, %d failed\n", nvec, fails);
	return fails != 0;
}
