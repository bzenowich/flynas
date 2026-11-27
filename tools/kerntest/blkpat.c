/*
 * blkpat: write or verify a per-block pattern on a device range.
 *
 *   blkpat w|v|z DEV OFFSET LENGTH [SEED]
 *
 * Each 4 KB block holds its byte offset and SEED in every 16-byte
 * word, so a block written to the wrong place is caught.  "w" writes,
 * "v" verifies, "z" reports how many blocks read as all zeros (what
 * a deleted range returns on LBPRZ devices).  Offsets as in dtrim.
 * Prints MB/s.  Exit 1 on any mismatch.
 */
#include <sys/types.h>
#include <err.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define BLK	4096
#define CHUNK_MAX	(1024 * 1024)

static off_t
num(const char *s)
{
	char *e;
	off_t v = strtoll(s, &e, 0);

	switch (*e) {
	case 'g': case 'G': v <<= 10; /* FALLTHROUGH */
	case 'm': case 'M': v <<= 10; /* FALLTHROUGH */
	case 'k': case 'K': v <<= 10; e++; break;
	}
	if (*e != '\0' || v < 0)
		errx(2, "bad number %s", s);
	return (v);
}

static void
fill(uint64_t *p, off_t off, uint64_t seed)
{
	int i;

	for (i = 0; i < BLK / 8; i += 2) {
		p[i] = (uint64_t)off;
		p[i + 1] = seed ^ (uint64_t)i;
	}
}

int
main(int ac, char **av)
{
	struct timespec t0, t1;
	off_t off, len, pos;
	uint64_t seed, *buf, *want;
	long bad = 0, zero = 0, blocks = 0;
	int fd, mode;
	double s;
	size_t chunk;

	if (ac < 5 || strlen(av[1]) != 1 || strchr("wvz", av[1][0]) == NULL) {
		fprintf(stderr, "usage: blkpat w|v|z DEV OFFSET LENGTH [SEED]\n");
		return (2);
	}
	mode = av[1][0];
	off = num(av[3]);
	len = num(av[4]);
	seed = ac > 5 ? strtoull(av[5], NULL, 0) : 1;
	if (off % BLK || len % BLK)
		errx(2, "offset/length must be multiples of %d", BLK);
	if ((fd = open(av[2], mode == 'w' ? O_RDWR : O_RDONLY)) < 0)
		err(1, "%s", av[2]);
	/* BLKPAT_CHUNK: I/O size (default 1 MB, a multiple of 4K) */
	chunk = getenv("BLKPAT_CHUNK") ? (size_t)num(getenv("BLKPAT_CHUNK")) :
	    CHUNK_MAX;
	if (chunk == 0 || chunk % BLK || chunk > CHUNK_MAX)
		errx(2, "BLKPAT_CHUNK must be a multiple of %d up to 1m", BLK);
	if ((buf = malloc(chunk)) == NULL || (want = malloc(BLK)) == NULL)
		err(1, "malloc");
	clock_gettime(CLOCK_MONOTONIC, &t0);
	for (pos = off; pos < off + len; ) {
		size_t n = chunk;
		size_t i;

		if ((off_t)n > off + len - pos)
			n = off + len - pos;
		if (mode == 'w') {
			for (i = 0; i < n; i += BLK)
				fill(buf + i / 8, pos + i, seed);
			if (pwrite(fd, buf, n, pos) != (ssize_t)n)
				err(1, "write at %jd", (intmax_t)pos);
		} else {
			if (pread(fd, buf, n, pos) != (ssize_t)n)
				err(1, "read at %jd", (intmax_t)pos);
			for (i = 0; i < n; i += BLK) {
				uint64_t *b = buf + i / 8;
				int j, z = 1;

				for (j = 0; j < BLK / 8; j++) {
					if (b[j] != 0) {
						z = 0;
						break;
					}
				}
				zero += z;
				if (mode == 'v') {
					fill(want, pos + i, seed);
					if (memcmp(b, want, BLK) != 0) {
						if (bad < 5)
							printf("mismatch at %jd%s\n",
							    (intmax_t)(pos + i),
							    z ? " (zeros)" : "");
						bad++;
					}
				}
			}
		}
		blocks += n / BLK;
		pos += n;
	}
	if (mode == 'w' && fsync(fd) < 0)
		err(1, "fsync");
	clock_gettime(CLOCK_MONOTONIC, &t1);
	s = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
	printf("%c %s %jd+%jd: %ld blocks, %ld zero, %ld bad, %.1f MB/s\n",
	       mode, av[2], (intmax_t)off, (intmax_t)len, blocks, zero, bad,
	       len / 1048576.0 / s);
	return (bad != 0);
}
