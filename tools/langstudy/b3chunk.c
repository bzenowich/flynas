/* b3chunk THREADS SECS: BLAKE3 C+NEON over an 8 MB buffer in 8 MB, 64 KB and
 * 4 KB updates, plus the cost of a 0-byte update call. Baseline for the
 * LuaJIT FFI and Nim numbers. Build: cc -O2 -static b3chunk.c libblake3.a -lpthread */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "blake3.h"
#define BLK (8 << 20)
static int secs; static size_t chunk; static volatile int go;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void *worker(void *a) {
	double *mb = a; uint8_t *b = malloc(BLK), out[32]; memset(b, 0x5a, BLK);
	while (!go) ;
	double t0 = now(); long n = 0;
	while (now() - t0 < secs) {
		blake3_hasher h; blake3_hasher_init(&h);
		for (size_t o = 0; o + chunk <= BLK; o += chunk) blake3_hasher_update(&h, b + o, chunk);
		blake3_hasher_finalize(&h, out, 32); n++;
	}
	*mb = n * 8 * 1.048576 / (now() - t0); free(b); return NULL;
}
int main(int argc, char **argv) {
	int nt = atoi(argv[1]); secs = atoi(argv[2]);
	size_t cs[] = { BLK, 65536, 4096 };
	for (int c = 0; c < 3; c++) {
		pthread_t t[16]; double mb[16], tot = 0; chunk = cs[c]; go = 0;
		for (int i = 0; i < nt; i++) pthread_create(&t[i], NULL, worker, &mb[i]);
		go = 1;
		for (int i = 0; i < nt; i++) { pthread_join(t[i], NULL); tot += mb[i]; }
		printf("C %7zu-byte updates, %d thread(s): %7.1f MB/s total, %6.1f per thread\n", chunk, nt, tot, tot / nt);
	}
	blake3_hasher h; uint8_t z = 0; blake3_hasher_init(&h);
	long N = 20000000; double t0 = now();
	for (long i = 0; i < N; i++) { blake3_hasher_update(&h, &z, 0); __asm__ volatile("" ::: "memory"); }
	printf("C 0-byte update call: %.1f ns/call\n", (now() - t0) / N * 1e9);
	return 0;
}
