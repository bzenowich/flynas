/* Strict two-thread ping-pong; each side blocks until woken, wakes the
 * other, blocks again.  Round trip / 2 = one cross-thread wake.
 *   wakepong MODE [n] [pin: 1 = cpus 1,2; 2 = both on cpu 1] [spin_us: busy time after each wake] [ppoll timeout us]
 *     MODE: sig (pthread_kill + ppoll),
 *   pipe (write + ppoll on fd), cond (pthread condvar), spin (busy)    */
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/usched.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e6+t.tv_nsec/1e3;}
static void h(int s){(void)s;}
static pthread_t th[2]; static int turn, pf[2][2], N = 2000, pin; static const char *mode;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t cv[2] = { PTHREAD_COND_INITIALIZER, PTHREAD_COND_INITIALIZER };
static long slow[2], tmo[2]; static int spin_us; static long tmo_us = 20000;
static void waitme(int me, sigset_t *wm){
	if (!strcmp(mode, "cond")) { pthread_mutex_lock(&mu); while (__atomic_load_n(&turn,__ATOMIC_ACQUIRE) != me) pthread_cond_wait(&cv[me], &mu); pthread_mutex_unlock(&mu); return; }
	while (__atomic_load_n(&turn, __ATOMIC_ACQUIRE) != me) {
		if (!strcmp(mode, "spin")) continue;
		struct timespec ts = { tmo_us / 1000000, (tmo_us % 1000000) * 1000 }; struct pollfd p = { pf[me][0], POLLIN, 0 }; char c;
		double a = now();
		int r = !strcmp(mode, "pipe") ? ppoll(&p, 1, &ts, wm) : ppoll(NULL, 0, &ts, wm);
		if (r == 0) tmo[me]++;
		if (now() - a > 1000) slow[me]++;
		if (!strcmp(mode, "pipe") && r > 0) read(pf[me][0], &c, 1);
	}
}
static void wake(int other){
	if (!strcmp(mode, "cond")) { pthread_mutex_lock(&mu); __atomic_store_n(&turn, other, __ATOMIC_RELEASE); pthread_cond_signal(&cv[other]); pthread_mutex_unlock(&mu); return; }
	__atomic_store_n(&turn, other, __ATOMIC_RELEASE);
	if (!strcmp(mode, "sig")) pthread_kill(th[other], SIGUSR1);
	else if (!strcmp(mode, "pipe")) write(pf[other][1], "x", 1);
}
static void *run(void *a){
	int me = (int)(long)a;
	if (pin) { int c = pin == 2 ? 1 : me + 1; usched_set(0, USCHED_SET_CPU, &c, sizeof c); }
	sigset_t blk, wm; sigemptyset(&blk); sigaddset(&blk,SIGUSR1);
	pthread_sigmask(SIG_BLOCK,&blk,&wm); sigdelset(&wm,SIGUSR1);
	double t0 = now();
	for (int i = 0; i < N; i++) {
		waitme(me, &wm);
		wake(!me);
		{ double t = now(); while (now() - t < spin_us) ; }
	}
	if (me == 0) { double dt = now() - t0;
		printf("%-4s pin %d spin %d: %.1f us per wake (%d round trips in %.0f ms); sleeps >1ms %ld/%ld, timeouts %ld/%ld\n",
		    mode, pin, spin_us, dt / (2.0 * N), N, dt / 1000, slow[0], slow[1], tmo[0], tmo[1]); exit(0); }
	return 0;
}
int main(int argc, char **argv){
	mode = argv[1]; if (argc > 2) N = atoi(argv[2]); if (argc > 3) pin = atoi(argv[3]); if (argc > 4) spin_us = atoi(argv[4]); if (argc > 5) tmo_us = atol(argv[5]);
	struct sigaction sa; memset(&sa,0,sizeof sa); sa.sa_handler=h; sigaction(SIGUSR1,&sa,0);
	sigset_t blk; sigemptyset(&blk); sigaddset(&blk,SIGUSR1); pthread_sigmask(SIG_BLOCK,&blk,0);
	pipe(pf[0]); pipe(pf[1]);
	pthread_create(&th[0],0,run,(void*)0); pthread_create(&th[1],0,run,(void*)1);
	pthread_join(th[0],0); return 0;
}
