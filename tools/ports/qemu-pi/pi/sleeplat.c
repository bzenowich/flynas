/* Wake-up latency of the waits QEMU uses, 1 ms timeout, 200 rounds each. */
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <sys/event.h>
#include <sys/select.h>
#include <unistd.h>
#include <sys/socket.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e3+t.tv_nsec/1e6;}
#define RUN(name, stmt) do{ double t0=now(),mx=0; for(int i=0;i<200;i++){double a=now(); stmt; double d=now()-a; if(d>mx)mx=d;} \
	printf("%-24s avg %.3f ms  max %.3f ms\n",name,(now()-t0)/200,mx);}while(0)
int main(int argc,char**argv){
	long us = argc>1 ? atol(argv[1]) : 1000;
	struct timespec ts={0,us*1000}; struct pollfd p; pthread_mutex_t m=PTHREAD_MUTEX_INITIALIZER; pthread_cond_t c=PTHREAD_COND_INITIALIZER;
	int kq=kqueue(); struct kevent ev;
	printf("timeout %ld us\n",us);
	RUN("nanosleep", nanosleep(&ts,0));
	RUN("ppoll(0 fds)", ppoll(&p,0,&ts,0));
	int pf[2], sp[2]; pipe(pf); socketpair(AF_UNIX,SOCK_STREAM,0,sp);
	struct pollfd fds[3]={{pf[0],POLLIN,0},{sp[0],POLLIN,0},{0,0,0}};
	RUN("ppoll(pipe+sock)", ppoll(fds,2,&ts,0));
	{ sigset_t ss; sigemptyset(&ss); RUN("ppoll(pipe+sock,mask)", ppoll(fds,2,&ts,&ss)); }
	RUN("poll(0 fds)", poll(&p,0,(int)(us/1000)));
	RUN("kevent", kevent(kq,0,0,&ev,1,&ts));
	RUN("select", ({struct timeval tv={0,us}; select(0,0,0,0,&tv);}));
	RUN("pthread_cond_timedwait", ({struct timespec a; clock_gettime(CLOCK_REALTIME,&a); a.tv_nsec+=us*1000; if(a.tv_nsec>=1000000000){a.tv_sec++;a.tv_nsec-=1000000000;}
		pthread_mutex_lock(&m); pthread_cond_timedwait(&c,&m,&a); pthread_mutex_unlock(&m);}));
	return 0;
}
