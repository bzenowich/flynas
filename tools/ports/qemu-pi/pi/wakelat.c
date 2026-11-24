/* Event wake-up latency: a thread waits in ppoll(pipe, timeout T); another
 * thread writes the pipe after D us. Prints how long after the write the
 * waiter woke, and timeout accuracy for long timeouts.
 *   wakelat [T_us] [D_us] [rounds] */
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e6+t.tv_nsec/1e3;}
static int pf[2]; static long D; static volatile double tw;
static void *writer(void *a){ (void)a; struct timespec d={D/1000000,(D%1000000)*1000}; nanosleep(&d,0); tw=now(); write(pf[1],"x",1); return 0; }
int main(int argc,char**argv){
	long T = argc>1?atol(argv[1]):1000000; D = argc>2?atol(argv[2]):2000; int R = argc>3?atoi(argv[3]):50;
	pipe(pf); double sum=0,mx=0; int late=0;
	for(int i=0;i<R;i++){
		pthread_t th; struct pollfd p={pf[0],POLLIN,0}; struct timespec ts={T/1000000,(T%1000000)*1000};
		pthread_create(&th,0,writer,0);
		int r=ppoll(&p,1,&ts,0); double tr=now(); char c;
		pthread_join(th,0);
		if(r>0){ read(pf[0],&c,1); double l=tr-tw; sum+=l; if(l>mx)mx=l; if(l>1000)late++; }
		else printf("round %d: ppoll returned %d (timeout) before the write\n",i,r);
	}
	printf("T=%ld us D=%ld us: wake after write avg %.1f us max %.1f us, >1ms: %d/%d\n",T,D,sum/R,mx,late,R);
	{ struct pollfd p={pf[0],POLLIN,0}; struct timespec ts={0,50000000}; double a=now(); ppoll(&p,1,&ts,0); printf("ppoll 50 ms timeout: %.2f ms\n",(now()-a)/1000);
	  ts.tv_sec=1; ts.tv_nsec=0; a=now(); ppoll(&p,1,&ts,0); printf("ppoll 1 s timeout: %.2f ms\n",(now()-a)/1000); }
	return 0;
}
