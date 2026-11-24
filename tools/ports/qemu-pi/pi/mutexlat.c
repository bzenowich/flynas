/* Contended pthread mutex: N threads take one lock (hold H us, then work
 * W us outside) for S seconds; prints how long lock() took.  Shows the
 * libthr lost-waiter-bit stall: a waiter whose wakeup is lost sleeps until
 * its 1000 us umtx_sleep timeout, which the kernel rounds to hardclock ticks.
 *   mutexlat [threads] [hold_us] [work_us] [secs] */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
static int H, W, S; static volatile int stop;
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e6+t.tv_nsec/1e3;}
static void spin(int us){double e=now()+us; while(now()<e);}
struct st { long n, gt1ms, gt5ms; double max, sum; };
static void *run(void *a){ struct st *s=a;
	while(!stop){ double t0=now(); pthread_mutex_lock(&m); double d=now()-t0; spin(H); pthread_mutex_unlock(&m);
		s->n++; s->sum+=d; if(d>1000)s->gt1ms++; if(d>5000)s->gt5ms++; if(d>s->max)s->max=d; spin(W);} return 0; }
int main(int c,char**v){ int N=c>1?atoi(v[1]):4; H=c>2?atoi(v[2]):5; W=c>3?atoi(v[3]):20; S=c>4?atoi(v[4]):5;
	pthread_t t[64]; struct st s[64]={{0}};
	for(int i=0;i<N;i++) pthread_create(&t[i],0,run,&s[i]);
	struct timespec d={S,0}; nanosleep(&d,0); stop=1;
	long n=0,g1=0,g5=0; double mx=0,sum=0;
	for(int i=0;i<N;i++){ pthread_join(t[i],0); n+=s[i].n; g1+=s[i].gt1ms; g5+=s[i].gt5ms; sum+=s[i].sum; if(s[i].max>mx)mx=s[i].max; }
	printf("threads=%d hold=%dus work=%dus: %ld locks/s, avg wait %.1f us, max %.1f ms, >1ms %ld, >5ms %ld (time stalled >5ms: %.0f%%)\n",
		N,H,W,n/S,sum/n,mx/1000,g1,g5, 100.0*g5*7.5e3/(N*S*1e6));
	return 0; }
