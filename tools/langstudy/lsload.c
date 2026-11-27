/* lsload [IP:]PORT put|get THREADS SECS SIZE [PREFIX]: loopback load client for the
 * language-study servers. Each thread keeps one HTTP/1.1 connection and loops
 * PUT /f/PREFIX<t>_<k> (SIZE bytes from memory, 64 KB writes) or
 * GET /f/PREFIX<t>_0 (body discarded). Prints MB/s and its own CPU time, so
 * the server's share can be separated. Runs on the host over the LAN
 * (gcc -O2 lsload.c -lpthread) or on the Pi over loopback. Build: cc -O2 -static lsload.c -lpthread */
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
static int port, put, secs; static unsigned long ip = 0x7f000001; static long size; static const char *pfx = "t", *base = "/f/"; /* LSBASE=/p/ overrides */
static volatile int stop; static char *buf;
struct st { long bytes, reqs, errs; };
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static int conn(void) {
	int s = socket(AF_INET, SOCK_STREAM, 0), one = 1; struct sockaddr_in a = { 0 };
	a.sin_family = AF_INET; a.sin_port = htons(port); a.sin_addr.s_addr = htonl(ip);
	setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
	if (connect(s, (void *)&a, sizeof a) < 0) { perror("connect"); exit(1); }
	return s;
}
static int wall(int s, const char *p, long n) {
	while (n > 0) { long w = write(s, p, n > 65536 ? 65536 : n); if (w <= 0) return -1; p += w; n -= w; }
	return 0;
}
/* read one response; returns status or -1; body bytes added to *got */
static int resp(int s, char *rb, long *got) {
	long have = 0; char *e;
	for (;;) {
		long r = read(s, rb + have, 65536 - have); if (r <= 0) return -1; have += r; rb[have] = 0;
		if ((e = strstr(rb, "\r\n\r\n"))) break;
		if (have >= 65535) return -1;
	}
	int st = atoi(rb + 9); long cl = 0; char *c = strcasestr(rb, "content-length:");
	if (c && c < e) cl = atol(c + 15);
	long body = have - (e + 4 - rb); long left = cl - body;
	while (left > 0) { long r = read(s, rb, left > 65536 ? 65536 : left); if (r <= 0) return -1; left -= r; }
	*got += cl; return st;
}
static void *worker(void *a) {
	struct st *st = a; int id = st->reqs; st->reqs = 0; int s = conn(); char hdr[256], *rb = malloc(65537);
	for (long k = 0; !stop; k++) {
		long got = 0; int n;
		if (put) {
			n = snprintf(hdr, sizeof hdr, "PUT %s%s%d_%ld HTTP/1.1\r\nHost: x\r\nContent-Length: %ld\r\n\r\n", base, pfx, id, k % 4, size);
			if (wall(s, hdr, n) || wall(s, buf, size)) { st->errs++; close(s); s = conn(); continue; }
		} else {
			n = snprintf(hdr, sizeof hdr, "GET %s%s%d_0 HTTP/1.1\r\nHost: x\r\n\r\n", base, pfx, id);
			if (wall(s, hdr, n)) { st->errs++; close(s); s = conn(); continue; }
		}
		int code = resp(s, rb, &got);
		if (code < 200 || code > 299) { if (st->errs++ < 3) fprintf(stderr, "status %d\n", code); close(s); s = conn(); continue; }
		st->bytes += put ? size : got; st->reqs++;
	}
	close(s); return NULL;
}
int main(int argc, char **argv) {
	if (argc < 6) { fprintf(stderr, "usage: lsload [IP:]PORT put|get THREADS SECS SIZE [PREFIX]\n"); return 2; }
	char *colon = strchr(argv[1], ':');
	if (colon) { *colon = 0; ip = ntohl(inet_addr(argv[1])); port = atoi(colon + 1); } else port = atoi(argv[1]); put = !strcmp(argv[2], "put"); int nt = atoi(argv[3]); secs = atoi(argv[4]); size = atol(argv[5]);
	if (argc > 6) pfx = argv[6];
	if (getenv("LSBASE")) base = getenv("LSBASE");
	buf = malloc(size); unsigned long x = 88172645463325252UL; /* incompressible: the array compresses */
	for (long i = 0; i < size; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; buf[i] = (char)(x >> 32); }
	pthread_t t[64]; struct st st[64] = { 0 }; double t0 = now();
	for (int i = 0; i < nt; i++) { st[i].reqs = i; pthread_create(&t[i], NULL, worker, &st[i]); }
	sleep(secs); stop = 1; double dt = now() - t0;
	long b = 0, r = 0, e = 0; for (int i = 0; i < nt; i++) { pthread_join(t[i], NULL); b += st[i].bytes; r += st[i].reqs; e += st[i].errs; }
	struct rusage ru; getrusage(RUSAGE_SELF, &ru);
	double cpu = ru.ru_utime.tv_sec + ru.ru_utime.tv_usec / 1e6 + ru.ru_stime.tv_sec + ru.ru_stime.tv_usec / 1e6;
	printf("%s %d thr %lds: %.1f MB/s, %ld reqs, %ld errs, client cpu %.2fs (%.1f ms/MB)\n", argv[2], nt, (long)secs,
	    b / 1e6 / dt, r, e, cpu, cpu * 1e3 / (b / 1e6));
	return 0;
}
