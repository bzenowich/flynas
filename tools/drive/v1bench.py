#!/usr/bin/env python3
"""v1bench.py: /drive/v1 throughput on the Pi (or h2dev): N clients upload
(negotiated: upload/start, chunk PUTs, finish) or download (files/content)
64 MB files for D seconds; prints MB/s and nginx CPU ms per MB (all nginx
processes, thread-pool threads included, read with ps over remote.sh).
Take the Pi lock first.

  v1bench.py up|down [--host pi|h2dev] [--base URL] [--clients 8]
             [--secs 40] [--size-mb 64] COOKIE_TOKEN

Uploads land in /bench-v1/ (deleted, trash emptied, at the end); downloads
read one /bench-v1/dl.bin made first.
"""
import argparse, os, subprocess, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drivelib as dl

HERE = os.path.dirname(os.path.abspath(__file__))


def nginx_cpu_ms(host):
    """Sum of TIME over every nginx process, in ms."""
    out = subprocess.run(["sh", os.path.join(HERE, "remote.sh"), host],
                         input="ps -axo time,comm | awk '$2 ~ /nginx/ {print $1}'",
                         capture_output=True, text=True, timeout=60).stdout
    ms = 0
    for t in out.split():
        m, s = t.split(":")
        ms += int(m) * 60000 + int(float(s) * 1000)
    return ms


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mode", choices=("up", "down"))
    ap.add_argument("token")
    ap.add_argument("--host", default="pi")
    ap.add_argument("--base", default="https://192.168.25.194")
    ap.add_argument("--clients", type=int, default=8)
    ap.add_argument("--secs", type=float, default=40)
    ap.add_argument("--size-mb", type=int, default=64)
    a = ap.parse_args()
    size = a.size_mb << 20
    c0 = dl.Client(a.base, cookie=a.token)
    try:
        c0.post("files/create_folder", {"path": "/bench-v1"})
    except dl.ApiError:
        pass
    if a.mode == "down":
        c0.upload([{"path": "/bench-v1/dl.bin", "src": os.urandom(size)}], parallel=4)
        dl_id = c0.meta("/bench-v1/dl.bin")["id"]
    lock, done, errs = threading.Lock(), [0], []
    stop = time.time() + a.secs

    def up(k):
        cl, i = c0.clone(), 0
        while time.time() < stop:
            data = os.urandom(size)
            try:
                cl.upload([{"path": "/bench-v1/c%d-%d.bin" % (k, i), "src": data}], parallel=2)
            except Exception as ex:     # noqa: BLE001 -- counted and reported
                errs.append(repr(ex))
                continue
            with lock:
                done[0] += size
            i += 1

    def down(k):
        cl = c0.clone()
        while time.time() < stop:
            try:
                r, _ = cl.raw("GET", "/drive/v1/files/content?id=" + dl_id, stream=True)
                n = 0
                while True:
                    b = r.read(1 << 20)
                    if not b:
                        break
                    n += len(b)
                    with lock:
                        done[0] += len(b)
                if r.status != 200 or n != size:
                    errs.append("status %d, %d bytes" % (r.status, n))
            except Exception as ex:     # noqa: BLE001
                errs.append(repr(ex))
                cl.conn = None

    cpu0, t0 = nginx_cpu_ms(a.host), time.time()
    ths = [threading.Thread(target=up if a.mode == "up" else down, args=(k,)) for k in range(a.clients)]
    for t in ths:
        t.start()
    for t in ths:
        t.join()
    dt, cpu1 = time.time() - t0, nginx_cpu_ms(a.host)
    mb = done[0] / 1048576
    print("== v1 %s: %.1f MB/s (%d clients, %d MB files), %.0f MB in %.1f s, nginx %.1f ms/MB, %d errors"
          % (a.mode, mb / dt, a.clients, a.size_mb, mb, dt, (cpu1 - cpu0) / max(mb, 1), len(errs)))
    for e in errs[:5]:
        print("  error: " + e)
    c0.post("files/delete", {"path": "/bench-v1"})
    c0.post("files/empty_trash", {})


if __name__ == "__main__":
    main()
