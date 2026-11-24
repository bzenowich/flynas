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

## 2. After the §1 fix (kernel #69): QEMU guests got 2–3× SLOWER (libthr mutex stalls)

**Symptom** (2026-11-24, kernel #69 = fork b2b8e346dd, same QEMU binary,
same guest disks; logs in `results/k69-boot.log`, `results/k69-rerun.log`):

| smp 4, Alpine kept disk, cloud-init off | #63/#68 | #69 | #69 + `ppollq.so` |
|---|---|---|---|
| launch → ssh (1 GB, loop4) | 196–205 s | 607, 623 s (3rd boot hit the outer timeout) | 205 s |
| launch → ssh (2 GB, bench + tap) | ~200 s | 643 s | 211 s |
| guest `Mounting root: ok` | ~40 s | 165 s | 41 s |
| xz -6 -T1 (10 MB vmlinuz) | 105.4 s | 219.4 s | 128.2 s |
| gzip -6 | 16.55 s | 24.41 s | 14.52 s |

The slowdown is not in ppoll: `pi/wakelat.c`, native on #69, shows a pipe
event wakes a ppoll waiter in about 12 µs (max 64 µs), and 50 ms and 1 s
timeouts are exact.

**Experiment.** `pi/ppollq.c` is an LD_PRELOAD shim that ends every ppoll
timeout on the next 10 ms boundary of CLOCK_MONOTONIC, which is roughly
what #63 did by accident. Loaded into the same QEMU on the same #69 kernel,
it restores the old speed (last column above). So precise main-loop
timeouts are what make QEMU slow.

**Mechanism** (`pi/ktlat.sh`: ktrace of the running QEMU for 3 s, then
umtx_sleep durations per address):
- #69, no shim, guest mounting root:
  - BQL (`qemu_global_mutex`, 0x8021e03e0): **21841 umtx_sleeps in 3 s, 407
    of them longer than 9 ms** (max 20 ms);
  - main loop: 3261 ppolls, avg 729 µs.
- With precise timeouts, the main loop wakes about 1000 times a second
  instead of at most 100, and takes the BQL each time. vCPU threads take the
  BQL for every MMIO exit; on `virt` that includes every GICv2 IRQ ack/EOI.
  So BQL contention goes up about tenfold.
- libthr's contended lock path (`lib/libc/thread/thr_umtx.c`,
  `__thr_umtx_lock`) loses waiters:
  - a waiter sets 0x40000000 and sleeps;
  - unlock wakes one waiter;
  - the next owner takes the lock with a plain `fcmpset(0 → id)`, which
    **clears the waiter bit while other threads are still asleep**, so the
    next unlock wakes nobody;
  - the stranded threads wake only when their `umtx_sleep(…, 1000 µs)`
    times out.
- The comment in that file accepts this ("sleeps are limited to 1mS before
  we retry"). But `sys_umtx_sleep` turns 1000 µs into one hardclock tick, so
  at hz=100 each lost wakeup costs a vCPU 10–20 ms.

Native reproduction: `pi/mutexlat.c` runs 5 threads on one pthread mutex.
Holding it for 20 µs and working 200 µs outside gives a max lock wait of
**155 ms**, with 46 waits over 5 ms in 5 s. With 2–4 threads the max is
1–2.5 ms. (With 5 threads on 4 cores, preemption of the lock holder adds to
this; the QEMU trace above has only 5 busy threads on 4 cores as well.)

**Proposed fixes** (not applied; agent B does not edit kernel or libc):
1. libc, the real fix: a thread that slept must take the lock with the
   waiter bit set, so the next unlock wakes the next sleeper (Drepper's
   "mutex type 2"):
   ```diff
   --- a/lib/libc/thread/thr_umtx.c   __thr_umtx_lock()
   +	int slept = 0;
    	for (;;) {
    		cpu_pause();
    		if (v == 0) {
   -			if (atomic_fcmpset_int(mtx, &v, id))
   +			if (atomic_fcmpset_int(mtx, &v,
   +			    slept ? (id | 0x40000000) : id))
    				break;
    			continue;
    		}
   …
    			if (timo == 0) {
    				_umtx_sleep_err(mtx, v|0x40000000, 1000);
   +				slept = 1;
   ```
   `__thr_umtx_unlock` already masks 0x40000000 before its owner assert,
   and wakes one waiter when the bit is set. The cost is one spurious
   `umtx_wakeup` when the last waiter unlocks.
2. Kernel: make `sys_umtx_sleep` timeouts shorter than a tick precise (a
   systimer, as `kern_kevent` does for KEVENT_TIMEOUT_PRECISE), so libthr's
   1 ms safety-net retry really is 1 ms. This also fixes
   `pthread_cond_timedwait` (20 ms for 1 ms, §1).
3. Stopgap: `options HZ=1000` (or `kern.hz=1000` in loader.conf) on the Pi
   kernel, which cuts every stall to 1–2 ms.

Until one of these lands, QEMU on the Pi is 2–3× faster on #63 than on #69.
FlyNAS app VMs (T8) see the same slowdown. A QEMU-side mitigation would be
to round main-loop timeouts up (what `ppollq.so` does), but that gives back
the timer precision §1 bought, and it would not fix other libthr users.
