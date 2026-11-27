/*
 * dtrim: delete (TRIM/UNMAP) a byte range of a disk slice.
 *
 *   dtrim [-n] DEV OFFSET LENGTH
 *
 * OFFSET and LENGTH are relative to DEV (a slice such as
 * /dev/da0s9) and may end in k, m or g.  DAIOCTRIM takes media
 * (whole-disk) offsets even on a slice, so this adds the slice's
 * DIOCGPART media_offset after checking that the range fits in the
 * slice.  -n prints the request without sending it.
 */
#include <sys/types.h>
#include <sys/ioctl.h>
#include <sys/diskslice.h>
#include <bus/cam/scsi/scsi_daio.h>
#include <err.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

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

int
main(int ac, char **av)
{
	struct partinfo pi;
	struct timespec t0, t1;
	off_t arg[2], off, len;
	int ch, fd, dry = 0;
	double s;

	while ((ch = getopt(ac, av, "n")) != -1) {
		if (ch == 'n')
			dry = 1;
		else
			goto usage;
	}
	ac -= optind;
	av += optind;
	if (ac != 3) {
usage:
		fprintf(stderr, "usage: dtrim [-n] DEV OFFSET LENGTH\n");
		return (2);
	}
	off = num(av[1]);
	len = num(av[2]);
	if ((fd = open(av[0], dry ? O_RDONLY : O_RDWR)) < 0)
		err(1, "%s", av[0]);
	if (ioctl(fd, DIOCGPART, &pi) < 0)
		err(1, "%s: DIOCGPART", av[0]);
	if (pi.media_blksize <= 0 || off % pi.media_blksize ||
	    len % pi.media_blksize)
		errx(1, "offset/length must be multiples of %d",
		     pi.media_blksize);
	if (off > (off_t)pi.media_size || len > (off_t)pi.media_size - off)
		errx(1, "range %jd+%jd outside %s (%ju bytes)",
		     (intmax_t)off, (intmax_t)len, av[0],
		     (uintmax_t)pi.media_size);
	arg[0] = pi.media_offset + off;
	arg[1] = len;
	printf("%s: media bytes %jd-%jd (slice %jd+%jd)\n", av[0],
	       (intmax_t)arg[0], (intmax_t)(arg[0] + len),
	       (intmax_t)off, (intmax_t)len);
	if (dry)
		return (0);
	clock_gettime(CLOCK_MONOTONIC, &t0);
	if (ioctl(fd, DAIOCTRIM, arg) < 0)
		err(1, "%s: DAIOCTRIM", av[0]);
	clock_gettime(CLOCK_MONOTONIC, &t1);
	s = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
	printf("deleted %jd MB in %.3f s\n", (intmax_t)(len >> 20), s);
	return (0);
}
