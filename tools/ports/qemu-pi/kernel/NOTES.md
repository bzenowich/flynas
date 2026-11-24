# qemu-pi: kernel findings (agent B, 2026-11-24)

## 1. ppoll()/kevent "precise" timeouts are rounded up to the next hardclock tick

**Symptom.** The QEMU main loop waits in `ppoll(fds, n, &ts, NULL)`, and every
QEMU timer is serviced from that loop: the guest's generic-timer IRQ, slirp,
virtio coalescing. With hz=100, a 1 ms timeout wakes after ~10 ms. Inside the
Alpine guest, `usleep 1000` costs ~6.7 ms each (100 runs, minus the fork
cost; `results/t6-timer-granularity.log`).

**Evidence.** `tools/ports/qemu-pi/pi/sleeplat.c`, run natively on the Pi
(kernel #63/#68, `kern.clockrate` hz=100), 200 rounds each:

```
timeout 1000 us
nanosleep                avg 1.012 ms  max 1.033 ms
ppoll(0 fds)             avg 1.030 ms  max 2.700 ms   <- dotimeout_only()
ppoll(pipe+sock)         avg 9.964 ms  max 13.532 ms  <- kern_kevent(), PRECISE
ppoll(pipe+sock,mask)    avg 9.923 ms  max 10.166 ms
poll(0 fds)              avg 1.022 ms
select (0 fds)           avg 1.021 ms
kevent (plain)           avg 19.959 ms                <- tick path, 2 ticks
pthread_cond_timedwait   avg 19.979 ms                <- umtx, tick path
timeout 300 us
ppoll(0 fds)             avg 0.305 ms
ppoll(pipe+sock)         avg 9.975 ms
```

**Cause** (read in `../dragonfly/sys/kern/kern_event.c`, at 0d98091a97).
`kern_kevent()` uses `getnanouptime()` twice: once to turn the relative
timeout into a target (line 871) and once to recompute the remaining time on
each pass through the loop (line 951). `getnanouptime()` reads
`gd_hardclock.time`, so it only advances on a hardclock tick. With
`KEVENT_TIMEOUT_PRECISE`, `precise_sleep()` arms a systimer for the remaining
time and does wake on time. Back at the top of the loop, though, the coarse
clock has not moved, so `atx` is still about the full timeout. The loop arms
another precise sleep, and keeps doing so until the next tick advances
`getnanouptime()` past the target. The net effect is that every "precise"
kevent/ppoll/pselect timeout with fds ends on a tick boundary, and
`kq_sleep_threshold` and the systimer buy nothing.

This is MI code, so x86 should behave the same way; that has not been
checked here. It hurts most at hz=100.

**Proposed patch** (not applied; agent B does not edit kernel sources):

```diff
--- a/sys/kern/kern_event.c
+++ b/sys/kern/kern_event.c
@@ kern_kevent()
 	if (tsp != NULL) {
 		if (tsp->tv_sec || tsp->tv_nsec) {
-			getnanouptime(&ats);
+			if (flags & KEVENT_TIMEOUT_PRECISE)
+				nanouptime(&ats);
+			else
+				getnanouptime(&ats);
 			timespecadd(tsp, &ats, tsp);	/* tsp = target time */
 		}
 	} else {
@@
 				struct timespec atx = *tsp;
 
-				getnanouptime(&ats);
+				if (flags & KEVENT_TIMEOUT_PRECISE)
+					nanouptime(&ats);
+				else
+					getnanouptime(&ats);
 				timespecsub(&atx, &ats, &atx);
```

`nanouptime()` reads the cputimer (the arm generic timer on the Pi), so each
call is a register read and no lock is taken.

**Verify after the fix.** Run `/vm/qemu-pi/bin/sleeplat 1000`:
`ppoll(pipe+sock)` should drop to ~1.0 ms. In the guest, run
`time sh -c 'for i in $(seq 100); do usleep 1000; done'` and subtract the
same loop with `true`; the difference should fall from ~0.67 s toward
~0.1 s. Rerun the T6 network numbers too, since slirp's timers and guest TCP
timers are on this path.

**QEMU-side workaround?** None. The kernel keeps looping inside the syscall
until the coarse clock passes the target, so userland cannot shorten the
wait. QEMU could work around it only by taking timers off the main loop
(a nanosleep thread that kicks the loop through `aio_notify`), and that is
too invasive to be worth doing instead of the two-line kernel fix.

`pthread_cond_timedwait` (umtx) is also tick-based (20 ms for 1 ms). QEMU uses
it only for long timeouts (thread pool idle, `qemu_sem_timedwait`), so it is
not on the hot path.
