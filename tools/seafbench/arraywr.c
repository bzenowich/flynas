/*
 * Array write throughput: arraywr DIR MB THREADS [BS_KB]
 * Each thread writes DIR/aw.<n>, MB megabytes in BS_KB writes (default
 * 1024), then fsyncs. Data is random with a per-64K counter stamped in,
 * so neither compression nor dedup can shrink it. MB/s includes fsync.
 */
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static const char *dir; static long mb; static size_t bs;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void *w(void *a) {
	int n = (int)(intptr_t)a, fd; char p[512]; uint64_t ctr = (uint64_t)n << 40;
	uint8_t *b = malloc(bs); uint64_t x = 88172645463325252ULL ^ n;
	for (size_t i = 0; i < bs; i += 8) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; memcpy(b + i, &x, 8); }
	snprintf(p, sizeof(p), "%s/aw.%d", dir, n);
	if ((fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644)) < 0) { perror(p); return NULL; }
	for (long done = 0; done < mb << 20; done += bs) {
		for (size_t o = 0; o < bs; o += 65536) { ctr++; memcpy(b + o, &ctr, 8); }
		if (write(fd, b, bs) != (ssize_t)bs) { perror("write"); break; }
	}
	fsync(fd); close(fd); free(b); return NULL;
}
int main(int argc, char **argv) {
	if (argc < 4) { fprintf(stderr, "usage: arraywr DIR MB THREADS [BS_KB]\n"); return 2; }
	dir = argv[1]; mb = atol(argv[2]); int nt = atoi(argv[3]); bs = (argc > 4 ? atol(argv[4]) : 1024) << 10;
	pthread_t t[32]; double t0 = now();
	for (int i = 0; i < nt; i++) pthread_create(&t[i], NULL, w, (void *)(intptr_t)i);
	for (int i = 0; i < nt; i++) pthread_join(t[i], NULL);
	double s = now() - t0;
	printf("write %d x %ld MB, bs %zuK: %.1f MB/s (%.1f s incl. fsync)\n", nt, mb, bs >> 10, nt * mb * 1.048576 / s, s);
	return 0;
}
