/*
 * rio: random I/O load on raw disk slices (the Pi has no fio).
 *
 *   rio SECONDS THREADS_PER_DEV WRITE_PCT BS[,BS...] DEV [DEV...]
 *
 * Each thread does pread/pwrite at random block-aligned offsets over the
 * whole of its device, picking a size from the BS list at random (bytes,
 * e.g. 4096,65536) and writing WRITE_PCT percent of the time.  Prints per
 * device and total IOPS and MB/s.  Writes destroy data: s9 scratch slices
 * only.  Build: tools/host/ubin/cc -O2 -static -o rio rio.c -lpthread
 */
#include <sys/types.h>
#include <sys/ioctl.h>
#include <sys/diskslice.h>
#include <sys/time.h>
#include <err.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct dev {
	const char	*path;
	int		fd;
	off_t		size;
	uint64_t	ops, bytes;	/* summed after the run */
};

struct thr {
	struct dev	*d;
	unsigned	seed;
	uint64_t	ops, bytes;
	pthread_t	t;
};

static volatile int stop;
static int wpct, nbs;
static size_t bs[8], maxbs;

static uint64_t
rnd(unsigned *s)
{
	return ((uint64_t)rand_r(s) << 31) ^ (uint64_t)rand_r(s);
}

static void *
run(void *arg)
{
	struct thr *t = arg;
	char *buf;
	size_t n;
	off_t off;
	ssize_t r;

	if (posix_memalign((void **)&buf, 4096, maxbs) != 0)
		err(1, "posix_memalign");
	memset(buf, 0x5a, maxbs);
	while (!stop) {
		n = bs[rnd(&t->seed) % nbs];
		off = (off_t)(rnd(&t->seed) % (uint64_t)(t->d->size / n)) * n;
		if ((int)(rnd(&t->seed) % 100) < wpct)
			r = pwrite(t->d->fd, buf, n, off);
		else
			r = pread(t->d->fd, buf, n, off);
		if (r != (ssize_t)n)
			err(1, "%s at %jd", t->d->path, (intmax_t)off);
		t->ops++;
		t->bytes += n;
	}
	return (NULL);
}

int
main(int argc, char **argv)
{
	struct partinfo pi;
	struct dev *d;
	struct thr *t;
	struct timeval a, b;
	double s, secs;
	uint64_t ops = 0, bytes = 0;
	char *p, *q;
	int i, j, nd, nt;

	if (argc < 6)
		errx(1, "usage: rio SECONDS THREADS WRITE_PCT BS[,BS...] DEV...");
	secs = atof(argv[1]);
	nt = atoi(argv[2]);
	wpct = atoi(argv[3]);
	for (p = strdup(argv[4]); (q = strsep(&p, ",")) != NULL && nbs < 8; ) {
		bs[nbs] = strtoul(q, NULL, 0);
		if (bs[nbs] == 0 || bs[nbs] % 512)
			errx(1, "bad size %s", q);
		if (bs[nbs] > maxbs)
			maxbs = bs[nbs];
		nbs++;
	}
	nd = argc - 5;
	d = calloc(nd, sizeof(*d));
	t = calloc(nd * nt, sizeof(*t));
	for (i = 0; i < nd; i++) {
		d[i].path = argv[5 + i];
		d[i].fd = open(d[i].path, wpct ? O_RDWR : O_RDONLY);
		if (d[i].fd < 0)
			err(1, "%s", d[i].path);
		if (ioctl(d[i].fd, DIOCGPART, &pi) < 0)
			err(1, "DIOCGPART %s", d[i].path);
		d[i].size = (off_t)pi.media_size;
	}
	gettimeofday(&a, NULL);
	for (i = 0; i < nd; i++)
		for (j = 0; j < nt; j++) {
			t[i * nt + j].d = &d[i];
			t[i * nt + j].seed = (unsigned)(a.tv_usec + i * 7919 +
			    j * 104729);
			pthread_create(&t[i * nt + j].t, NULL, run,
			    &t[i * nt + j]);
		}
	usleep((useconds_t)(secs * 1e6));
	stop = 1;
	for (i = 0; i < nd * nt; i++) {
		pthread_join(t[i].t, NULL);
		t[i].d->ops += t[i].ops;
		t[i].d->bytes += t[i].bytes;
	}
	gettimeofday(&b, NULL);
	s = (b.tv_sec - a.tv_sec) + (b.tv_usec - a.tv_usec) / 1e6;
	for (i = 0; i < nd; i++) {
		printf("  %s: %.0f IOPS %.1f MB/s\n", d[i].path, d[i].ops / s,
		    d[i].bytes / s / 1e6);
		ops += d[i].ops;
		bytes += d[i].bytes;
	}
	printf("rio %s x%d w%d%% %d devs: %.0f IOPS %.1f MB/s (%.1f s)\n",
	    argv[4], nt, wpct, nd, ops / s, bytes / s / 1e6, s);
	return (0);
}
