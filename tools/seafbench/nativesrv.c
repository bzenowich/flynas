/*
 * Native file-serving cost on the DragonFly host, no VM in the path.
 *   nativesrv PORT DIR
 * Each TCP connection's first byte picks the mode:
 *   'S'  sink: read and discard until EOF
 *   'W'  write: store the stream in DIR/w.<n> in 8 MB writes (wraps at 1 GB)
 *   'H'  hash+write: as W, plus SHA-1 of each 8 MB block (what Seafile's
 *        fileserver does to uploaded data)
 *   'G'  get: send zeros until the peer closes
 *   'R'  read: send DIR/r.dat over and over until the peer closes
 * A client is tools/seafbench/nativeload.py.  Measure CPU with host-prof.sh.
 */
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define BLK	(8 << 20)
#define WRAP	(1LL << 30)

static const char *dir;
static int seq;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

/* SHA-1 (FIPS 180-1), plain C: the Pi 4 has no SHA instructions. */
typedef struct { uint32_t h[5]; uint64_t n; uint8_t b[64]; int l; } sha1;
#define ROL(x, k) (((x) << (k)) | ((x) >> (32 - (k))))
static void
sha1_blk(sha1 *c, const uint8_t *p)
{
	uint32_t w[80], a, b, d, e, t, cc;
	int i;

	for (i = 0; i < 16; i++)
		w[i] = (uint32_t)p[4*i] << 24 | p[4*i+1] << 16 | p[4*i+2] << 8 | p[4*i+3];
	for (; i < 80; i++)
		w[i] = ROL(w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16], 1);
	a = c->h[0]; b = c->h[1]; cc = c->h[2]; d = c->h[3]; e = c->h[4];
#define R(F, K) t = ROL(a, 5) + (F) + e + (K) + w[i]; e = d; d = cc; cc = ROL(b, 30); b = a; a = t
	for (i = 0; i < 20; i++) { R((b & cc) | (~b & d), 0x5a827999); }
	for (; i < 40; i++) { R(b ^ cc ^ d, 0x6ed9eba1); }
	for (; i < 60; i++) { R((b & cc) | (b & d) | (cc & d), 0x8f1bbcdc); }
	for (; i < 80; i++) { R(b ^ cc ^ d, 0xca62c1d6); }
#undef R
	c->h[0] += a; c->h[1] += b; c->h[2] += cc; c->h[3] += d; c->h[4] += e;
}
static void
sha1_init(sha1 *c)
{
	static const uint32_t h0[5] = { 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0 };
	memcpy(c->h, h0, sizeof(h0)); c->n = 0; c->l = 0;
}
static void
sha1_upd(sha1 *c, const uint8_t *p, size_t n)
{
	c->n += n;
	while (n > 0) {
		if (c->l == 0 && n >= 64) { sha1_blk(c, p); p += 64; n -= 64; continue; }
		size_t k = 64 - c->l < n ? 64 - c->l : n;
		memcpy(c->b + c->l, p, k); c->l += k; p += k; n -= k;
		if (c->l == 64) { sha1_blk(c, c->b); c->l = 0; }
	}
}
static uint32_t
sha1_end(sha1 *c)
{
	uint64_t bits = c->n * 8;
	uint8_t pad = 0x80, z = 0, len[8];
	int i;

	sha1_upd(c, &pad, 1);
	while (c->l != 56) sha1_upd(c, &z, 1);
	for (i = 0; i < 8; i++) len[i] = bits >> (56 - 8 * i);
	sha1_upd(c, len, 8);
	return c->h[0];
}

static ssize_t
fill(int s, char *buf, size_t n)	/* read up to n bytes; short only at EOF */
{
	size_t got = 0;
	while (got < n) {
		ssize_t r = read(s, buf + got, n - got);
		if (r < 0 && errno == EINTR) continue;
		if (r <= 0) break;
		got += r;
	}
	return got;
}

static void *
conn(void *arg)
{
	int s = (int)(intptr_t)arg, fd = -1, n;
	char m, path[512], *buf = malloc(BLK);
	long long off = 0, total = 0;
	uint32_t acc = 0;
	ssize_t r;

	if (buf == NULL || read(s, &m, 1) != 1) goto out;
	if (m == 'W' || m == 'H') {
		pthread_mutex_lock(&mu); n = seq++; pthread_mutex_unlock(&mu);
		snprintf(path, sizeof(path), "%s/w.%d", dir, n);
		if ((fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644)) < 0) { perror(path); goto out; }
		while ((r = fill(s, buf, BLK)) > 0) {
			if (m == 'H') { sha1 c; sha1_init(&c); sha1_upd(&c, (uint8_t *)buf, r); acc ^= sha1_end(&c); }
			if (off + r > WRAP) { lseek(fd, 0, SEEK_SET); off = 0; }
			if (write(fd, buf, r) != r) { perror("write"); break; }
			off += r; total += r;
		}
		fsync(fd); close(fd); unlink(path);
	} else if (m == 'S') {
		while ((r = read(s, buf, BLK)) > 0) total += r;
	} else if (m == 'G') {
		memset(buf, 0, BLK);
		while ((r = write(s, buf, 1 << 20)) > 0) total += r;
	} else if (m == 'R') {
		snprintf(path, sizeof(path), "%s/r.dat", dir);
		if ((fd = open(path, O_RDONLY)) < 0) { perror(path); goto out; }
		for (;;) {
			r = read(fd, buf, 1 << 20);
			if (r == 0) { lseek(fd, 0, SEEK_SET); continue; }
			if (r < 0 || write(s, buf, r) != r) break;
			total += r;
		}
		close(fd);
	}
	fprintf(stderr, "%c %lld MB%s\n", m, total >> 20, acc == 1 ? "!" : "");
out:
	free(buf); close(s);
	return NULL;
}

int
main(int argc, char **argv)
{
	struct sockaddr_in a;
	int ls, one = 1;

	if (argc != 3) { fprintf(stderr, "usage: nativesrv PORT DIR\n"); return 2; }
	dir = argv[2];
	signal(SIGPIPE, SIG_IGN);
	ls = socket(AF_INET, SOCK_STREAM, 0);
	setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
	memset(&a, 0, sizeof(a)); a.sin_family = AF_INET; a.sin_port = htons(atoi(argv[1]));
	if (bind(ls, (struct sockaddr *)&a, sizeof(a)) < 0 || listen(ls, 16) < 0) { perror("bind"); return 1; }
	for (;;) {
		int s = accept(ls, NULL, NULL);
		pthread_t t;
		if (s < 0) continue;
		pthread_create(&t, NULL, conn, (void *)(intptr_t)s);
		pthread_detach(t);
	}
}
