/* Wake-up latency of the two ways QEMU's nvmm WFI sleeps (target/arm/nvmm):
 *  ppoll: ppoll(NULL, 0, T, mask without SIG_IPI) ended by pthread_kill
 *  cond:  pthread_cond_wait ended by pthread_cond_broadcast
 * The waker acts D us after the waiter starts waiting.
 *   sigwake [D_us] [rounds] */
#include <pthread.h>
#include <signal.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#define SIG SIGUSR1
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e6+t.tv_nsec/1e3;}
static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t c = PTHREAD_COND_INITIALIZER;
static volatile int go, flag; static volatile double tw; static long D; static pthread_t waiter;
static void h(int s){(void)s;}
static void sl(long us){struct timespec d={us/1000000,(us%1000000)*1000};nanosleep(&d,0);}
static void *kicker(void *a){ long mode=(long)a; while(!go) ; sl(D); tw=now();
	if(mode==0) pthread_kill(waiter,SIG);
	else { pthread_mutex_lock(&m); flag=1; pthread_cond_broadcast(&c); pthread_mutex_unlock(&m); }
	return 0; }
static void stats(const char *n, double *v, int R){ double s=0,mx=0; int late=0;
	for(int i=0;i<R;i++){s+=v[i]; if(v[i]>mx)mx=v[i]; if(v[i]>500)late++;}
	/* median */ for(int i=1;i<R;i++){double x=v[i];int j=i-1;while(j>=0&&v[j]>x){v[j+1]=v[j];j--;}v[j+1]=x;}
	printf("%-6s D=%ld us: wake avg %.1f p50 %.1f max %.1f us, >500us %d/%d\n",n,D,s/R,v[R/2],mx,late,R); }
int main(int argc,char**argv){
	D=argc>1?atol(argv[1]):2000; int R=argc>2?atoi(argv[2]):200; double v[10000];
	struct sigaction sa={0}; sa.sa_handler=h; sigaction(SIG,&sa,0);
	sigset_t blk, wm; sigemptyset(&blk); sigaddset(&blk,SIG); pthread_sigmask(SIG_BLOCK,&blk,&wm); sigdelset(&wm,SIG);
	waiter=pthread_self();
	for(int i=0;i<R;i++){ pthread_t t; go=0; pthread_create(&t,0,kicker,(void*)0);
		struct timespec ts={1,0}; go=1; ppoll(NULL,0,&ts,&wm); v[i]=now()-tw; pthread_join(t,0); }
	stats("ppoll",v,R);
	for(int i=0;i<R;i++){ pthread_t t; go=0; flag=0; pthread_create(&t,0,kicker,(void*)1);
		pthread_mutex_lock(&m); go=1; while(!flag) pthread_cond_wait(&c,&m); pthread_mutex_unlock(&m);
		v[i]=now()-tw; pthread_join(t,0); }
	stats("cond",v,R);
	return 0; }
