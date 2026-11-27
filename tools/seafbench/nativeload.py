#!/usr/bin/env python3
"""Client for nativesrv.c: N parallel TCP streams for SECS seconds.
  nativeload.py HOST PORT MODE N SECS
MODE S/W/H send incompressible data (a random 4 MB buffer, repeated);
G/R receive.  Prints total MB/s."""
import os, socket, sys, threading, time

host, port, mode, n, secs = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4]), float(sys.argv[5])
buf = os.urandom(4 << 20)
tot = [0] * n

def run(i):
    s = socket.create_connection((host, port))
    s.sendall(mode.encode())
    end = time.time() + secs
    if mode in "SWH":
        mv = memoryview(buf)
        while time.time() < end:
            s.sendall(mv); tot[i] += len(buf)
        s.shutdown(socket.SHUT_WR); s.recv(1)
    else:
        while time.time() < end:
            k = s.recv(1 << 20)
            if not k: break
            tot[i] += len(k)
    s.close()

t0 = time.time()
th = [threading.Thread(target=run, args=(i,)) for i in range(n)]
for t in th: t.start()
for t in th: t.join()
print("%s x%d: %.1f MB/s" % (mode, n, sum(tot) / (time.time() - t0) / 1e6))
