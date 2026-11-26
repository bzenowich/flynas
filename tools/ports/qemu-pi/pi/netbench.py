#!/usr/bin/env python3
# Network stress for the arm64 NVMM IRQ path (docs/hypervisor.md, P8 net).
# Server (in the guest):   netbench.py server PORT
#   TCP: first byte picks the mode: 'S' sink to EOF, 'G' send zeros until
#   the peer closes, 'E' echo.  UDP on the same port: counted, and a line
#   "udp N pkts in T s" is printed after 2 s of silence.
# Client (on the Linux host):
#   netbench.py send HOST PORT SECS      TCP stream to the server, MB/s
#   netbench.py get  HOST PORT SECS      TCP stream from the server, MB/s
#   netbench.py rr   HOST PORT SECS      1-byte ping-pong, trans/s + latency
#   netbench.py udp  HOST PORT SECS SIZE UDP blast, packets sent
# A server that only speaks plain sink/echo (nc, inetd echo) works too:
# pass PROTO=raw in the environment and the mode byte is not sent.
import os, socket, sys, threading, time

RAW = os.environ.get("PROTO") == "raw"

def serve(port):
    ls = socket.socket(); ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("0.0.0.0", port)); ls.listen(8)
    us = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    us.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
    us.bind(("0.0.0.0", port))
    def udp():
        while True:
            us.settimeout(None); us.recv(65536); n = 1; t0 = time.time(); last = t0
            us.settimeout(2.0)
            try:
                while True:
                    us.recv(65536); n += 1; last = time.time()
            except socket.timeout:
                pass
            print("udp %d pkts in %.2f s = %.0f pps" % (n, last - t0, n / max(last - t0, 1e-6)), flush=True)
    threading.Thread(target=udp, daemon=True).start()
    def handle(c):
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        m = c.recv(1)
        if m == b"S":
            while c.recv(1 << 16): pass
        elif m == b"G":
            buf = bytes(1 << 16)
            try:
                while True: c.sendall(buf)
            except OSError: pass
        elif m == b"E":
            while True:
                d = c.recv(64)
                if not d: break
                c.sendall(d)
        c.close()
    print("listening", flush=True)
    while True:
        c, _ = ls.accept()
        threading.Thread(target=handle, args=(c,), daemon=True).start()

def conn(host, port, mode):
    s = socket.create_connection((host, port))
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    if not RAW: s.sendall(mode)
    return s

def main():
    m = sys.argv[1]
    if m == "server":
        serve(int(sys.argv[2])); return
    host, port, secs = sys.argv[2], int(sys.argv[3]), float(sys.argv[4])
    if m == "send":
        s = conn(host, port, b"S"); buf = bytes(1 << 16); n = 0
        t0 = time.time()
        while time.time() - t0 < secs:
            s.sendall(buf); n += len(buf)
        s.shutdown(socket.SHUT_WR); s.recv(1); dt = time.time() - t0
        print("send %.1f MB/s (%d MB in %.1f s)" % (n / dt / 1e6, n >> 20, dt))
    elif m == "get":
        s = conn(host, port, b"G"); n = 0; t0 = time.time()
        while time.time() - t0 < secs:
            d = s.recv(1 << 16)
            if not d: break
            n += len(d)
        dt = time.time() - t0; s.close()
        print("get %.1f MB/s (%d MB in %.1f s)" % (n / dt / 1e6, n >> 20, dt))
    elif m == "rr":
        s = conn(host, port, b"E"); lat = []; t0 = time.time()
        while time.time() - t0 < secs:
            a = time.perf_counter(); s.sendall(b"x")
            if not s.recv(1): break
            lat.append(time.perf_counter() - a)
        dt = time.time() - t0; s.close(); lat.sort()
        p = lambda q: lat[min(len(lat) - 1, int(q * len(lat)))] * 1e6
        print("rr %.0f trans/s; latency us: min %.0f p50 %.0f p99 %.0f max %.0f" %
              (len(lat) / dt, lat[0] * 1e6, p(.5), p(.99), lat[-1] * 1e6))
    elif m == "udp":
        size = int(sys.argv[5]); s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect((host, port)); buf = bytes(size); n = 0; t0 = time.time()
        while time.time() - t0 < secs:
            for _ in range(256):
                try: s.send(buf); n += 1
                except OSError: pass
        dt = time.time() - t0
        print("udp sent %d pkts of %d B in %.1f s = %.0f pps" % (n, size, dt, n / dt))

main()
