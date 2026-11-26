/* Does ppoll() return at once for a signal that became pending while
 * blocked, before the call (its sigmask unblocks it)?  POSIX: yes, EINTR.
 * QEMU's nvmm WFI sleep relies on it (a kick between the check and ppoll).
 *   sigpend [fds: 0|1] */
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e6+t.tv_nsec/1e3;}
static void h(int s){(void)s;}
static pthread_t self;
static void *other(void *a){(void)a; pthread_kill(self, SIGUSR1); return 0;}
int main(int argc, char **argv){
	int usefd = argc > 1 && atoi(argv[1]);
	struct sigaction sa; memset(&sa,0,sizeof sa); sa.sa_handler=h; sigaction(SIGUSR1,&sa,0);
	sigset_t blk, wm; sigemptyset(&blk); sigaddset(&blk,SIGUSR1);
	pthread_sigmask(SIG_BLOCK,&blk,&wm); sigdelset(&wm,SIGUSR1);
	int pf[2]; pipe(pf); struct pollfd p = { pf[0], POLLIN, 0 };
	for (int mode = 0; mode < 2; mode++) {
		self = pthread_self();
		if (mode == 0) pthread_kill(self, SIGUSR1);           /* same thread */
		else { pthread_t t; pthread_create(&t,0,other,0); pthread_join(t,0); } /* another thread */
		sigset_t pend; sigpending(&pend);
		struct timespec ts = { 0, 200000000 };
		double a = now(); int r = ppoll(usefd ? &p : NULL, usefd ? 1 : 0, &ts, &wm); int e = errno;
		printf("%s, pending=%d, nfds=%d: ppoll -> %d (%s) after %.0f us\n",
		    mode ? "kill from other thread" : "kill self", sigismember(&pend,SIGUSR1), usefd,
		    r, r < 0 ? strerror(e) : "no error", now() - a);
	}
	return 0;
}
