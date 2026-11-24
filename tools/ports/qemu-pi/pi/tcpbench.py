#!/usr/bin/env python3
# Guest-side TCP throughput helper (T6).
#   tcpbench.py recv PORT            accept one connection, read to EOF, print MB/s
#   tcpbench.py send HOST PORT MB    send MB of zeros, print TCP_INFO rtt/cwnd each second
#   tcpbench.py get HOST PORT        connect, read to EOF, print MB/s
import socket, struct, sys, time

def tcpinfo(s):
    b = s.getsockopt(socket.IPPROTO_TCP, socket.TCP_INFO, 104)
    u = struct.unpack("8B21I", b[:8 + 21 * 4])[8:]
    return {"rtt_us": u[15], "rttvar_us": u[16], "cwnd": u[18], "mss": u[2],
            "unacked": u[4], "retrans": u[7], "ssthresh": u[17]}

if sys.argv[1] in ("recv", "get"):
    if sys.argv[1] == "recv":
        ls = socket.socket(); ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        ls.bind(("0.0.0.0", int(sys.argv[2]))); ls.listen(1)
        print("listening", flush=True)
        c, a = ls.accept()
    else:
        c = socket.create_connection((sys.argv[2], int(sys.argv[3])))
    t0 = time.time(); n = 0
    while True:
        d = c.recv(1 << 16)
        if not d: break
        n += len(d)
    dt = time.time() - t0
    print("recv %d bytes in %.2f s = %.2f MB/s" % (n, dt, n / dt / 1e6), flush=True)
else:
    s = socket.create_connection((sys.argv[2], int(sys.argv[3])))
    total = int(sys.argv[4]) << 20; buf = b"\0" * (1 << 16); n = 0
    t0 = time.time(); last = t0
    while n < total:
        n += s.send(buf[: min(len(buf), total - n)])
        now = time.time()
        if now - last >= 1:
            print("%.0fs %.2f MB/s %s" % (now - t0, n / (now - t0) / 1e6, tcpinfo(s)), flush=True)
            last = now
    s.shutdown(socket.SHUT_WR); s.recv(1)
    dt = time.time() - t0
    print("sent %d bytes in %.2f s = %.2f MB/s" % (n, dt, n / dt / 1e6), flush=True)
