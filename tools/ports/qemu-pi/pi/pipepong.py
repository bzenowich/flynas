#!/usr/bin/env python3
# In-guest wake latency: two processes ping-pong a byte over pipes, pinned
# to vCPUs A and B.  Same vCPU = no IPI; different vCPUs = a reschedule IPI
# (an SGI through the emulated GIC) per hop.   pipepong.py A B [N]
import os, sys, time
a, b = int(sys.argv[1]), int(sys.argv[2]); n = int(sys.argv[3]) if len(sys.argv) > 3 else 2000
r1, w1 = os.pipe(); r2, w2 = os.pipe()
if os.fork() == 0:
    os.sched_setaffinity(0, {b})
    for _ in range(n):
        os.read(r1, 1); os.write(w2, b"x")
    os._exit(0)
os.sched_setaffinity(0, {a}); time.sleep(0.2); lat = []
for _ in range(n):
    t = time.perf_counter(); os.write(w1, b"x"); os.read(r2, 1); lat.append(time.perf_counter() - t)
os.wait(); lat.sort()
print("cpu%d<->cpu%d round trip us: p50 %.0f p90 %.0f p99 %.0f" % (a, b, lat[n//2]*1e6, lat[n*9//10]*1e6, lat[n*99//100]*1e6))
