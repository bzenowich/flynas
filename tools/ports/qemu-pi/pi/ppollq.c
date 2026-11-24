/* LD_PRELOAD experiment: round ppoll() timeouts up to a quantum
 * boundary (PPOLLQ_US, default 10000 us), i.e. what kernels before #69 did by
 * accident (tick rounding). Diagnostic only. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <poll.h>
#include <signal.h>
#include <stdlib.h>
#include <time.h>
static int (*real_ppoll)(struct pollfd *, nfds_t, const struct timespec *, const sigset_t *);
static long q_ns = -1;
int ppoll(struct pollfd *fds, nfds_t n, const struct timespec *ts, const sigset_t *mask)
{
	if (!real_ppoll)
		real_ppoll = dlsym(RTLD_NEXT, "ppoll");
	if (q_ns < 0) { const char *e = getenv("PPOLLQ_US"); q_ns = (e ? atol(e) : 10000) * 1000; }
	if (ts && n > 0 && q_ns > 0 && (ts->tv_sec || ts->tv_nsec)) {
		/* end at the next quantum boundary of CLOCK_MONOTONIC after the
		 * deadline, like a tick-granular kernel deadline check */
		struct timespec now;
		clock_gettime(CLOCK_MONOTONIC, &now);
		long long n0 = (long long)now.tv_sec * 1000000000LL + now.tv_nsec;
		long long end = n0 + (long long)ts->tv_sec * 1000000000LL + ts->tv_nsec;
		end = (end + q_ns - 1) / q_ns * q_ns;
		long long t = end - n0;
		struct timespec r = { t / 1000000000LL, t % 1000000000LL };
		return real_ppoll(fds, n, &r, mask);
	}
	return real_ppoll(fds, n, ts, mask);
}
