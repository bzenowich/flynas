#!/usr/bin/env python3
"""tus.py: Drive data-path client (docs/drive.md), stdlib only.

  tus.py test BASE TOKEN [--b3sum PATH]
      Functional test: tus create/PATCH, an interrupted PATCH and resume
      (HEAD), offset conflict, the server's content hash (manifest of the
      server-side FastCDC chunks) against the local one, client blake3
      accepted and a wrong one rejected (460), download through /drive/v1
      + byte compare, Range requests, listing, termination, delete.

  tus.py load BASE TOKEN [--clients 8] [--chunk 8M] [--file 64M] [--secs 60]
          [--probe /api/session,/,/api/health] [--probe-conns 4]
          [--probe-every 0.1] [--probe-mode keep|new] [--json OUT]
      N tus clients upload random files back to back while probe threads
      time light requests; prints upload MB/s and probe p50/p90/p99/max.

--tls12-cipher CIPHER forces TLS 1.2 with that cipher (AES-GCM vs ChaCha20
costs differ a lot on the Pi, which has no AES instructions).

BASE is https://HOST[:PORT]; TOKEN a flynas_session (tools/drive/mksession.sh).
Certificates are not verified (FlyNAS uses a self-signed one).
"""
import argparse, base64, hashlib, http.client, json, os, random, socket
import ssl, subprocess, sys, threading, time, urllib.parse
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE
TUS = "/drive/api/tus"


def size(s):
    s = str(s).upper()
    m = {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30}.get(s[-1:])
    return int(float(s[:-1]) * m) if m else int(s)


class Client:
    def __init__(self, base, token):
        u = urllib.parse.urlsplit(base)
        self.plain = u.scheme == "http"   # measurement only: prices TLS
        self.host, self.port = u.hostname, u.port or (80 if self.plain else 443)
        self.cookie = "flynas_session=" + token
        self.conn = None

    def connect(self):
        if self.conn:
            self.conn.close()
        if self.plain:
            self.conn = http.client.HTTPConnection(self.host, self.port, timeout=120)
        else:
            self.conn = http.client.HTTPSConnection(self.host, self.port, context=CTX, timeout=120)
        self.conn.connect()
        return self.conn

    def req(self, method, path, body=None, headers=None, tus=True):
        h = {"Cookie": self.cookie}
        if tus:
            h["Tus-Resumable"] = "1.0.0"
        h.update(headers or {})
        for attempt in (0, 1):
            if not self.conn:
                self.connect()
            try:
                self.conn.request(method, path, body=body, headers=h)
                r = self.conn.getresponse()
                data = r.read()
                return r, data
            except (http.client.HTTPException, ConnectionError, ssl.SSLError, OSError):
                self.conn.close()
                self.conn = None
                if attempt:
                    raise

    def create(self, name, length, blake3=None):
        md = "filename " + base64.b64encode(name.encode()).decode()
        if blake3:
            md += ",blake3 " + base64.b64encode(blake3.encode()).decode()
        r, d = self.req("POST", TUS, headers={"Upload-Length": str(length), "Upload-Metadata": md})
        if r.status != 201:
            raise RuntimeError("create: %d %s" % (r.status, d[:200]))
        return r.getheader("Location"), r

    def patch(self, loc, offset, data):
        return self.req("PATCH", loc, body=data, headers={
            "Upload-Offset": str(offset), "Content-Type": "application/offset+octet-stream",
            "Content-Length": str(len(data))})

    def head(self, loc):
        r, _ = self.req("HEAD", loc)
        return r.status, int(r.getheader("Upload-Offset") or -1)


def b3_of(data, b3sum):
    return subprocess.run([b3sum], input=data, capture_output=True, check=True).stdout.split()[0].decode()


def build_b3sum(out):
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                       "../../overlay/usr/local/flynas/src/blake3")
    if not os.path.exists(out):
        subprocess.run(["cc", "-O2", "-DBLAKE3_NO_SSE2", "-DBLAKE3_NO_SSE41", "-DBLAKE3_NO_AVX2",
                        "-DBLAKE3_NO_AVX512", "-o", out] +
                       [os.path.join(src, f) for f in ("example.c", "blake3.c", "blake3_dispatch.c",
                                                      "blake3_portable.c")], check=True)
    return out


# ---------------------------------------------------------------- test
def cmd_test(a):
    b3sum = a.b3sum or build_b3sum(os.path.join(os.environ.get("TMPDIR", "/tmp"), "drive-b3sum"))
    ok = [0, 0]

    def check(cond, what):
        ok[0 if cond else 1] += 1
        print(("PASS " if cond else "FAIL ") + what, flush=True)
        return cond

    c = Client(a.base, a.token)
    assert b3_of(b"abc", b3sum).startswith("6437b3ac")
    r, _ = c.req("OPTIONS", TUS, tus=False)
    check(r.status == 204 and r.getheader("Tus-Version") == "1.0.0", "OPTIONS: tus 1.0.0 advertised")
    r, _ = Client(a.base, "nope").req("POST", TUS, headers={"Upload-Length": "1"})
    check(r.status == 401, "POST without a session -> 401 (%d)" % r.status)

    import drivelib
    api = drivelib.Client(a.base, cookie=a.token)
    data = random.randbytes(size(a.size))
    n, want = len(data), drivelib.manifest_hash(drivelib.chunk_bytes(data))
    name = "drive test %d é.bin" % os.getpid()
    loc, _ = c.create(name, n)
    check(loc.startswith(TUS + "/"), "create -> %s" % loc)
    st, off = c.head(loc)
    check(st == 200 and off == 0, "HEAD fresh upload: offset 0")

    first = 3 << 20
    r, _ = c.patch(loc, 0, data[:first])
    check(r.status == 204 and int(r.getheader("Upload-Offset")) == first, "PATCH 3 MB -> 204")
    r, _ = c.patch(loc, 0, data[:10])
    check(r.status == 409 and int(r.getheader("Upload-Offset")) == first, "PATCH at a stale offset -> 409")

    # Interrupted PATCH: announce 4 MB, send 1.5 MB, drop the connection.
    s = CTX.wrap_socket(socket.create_connection((c.host, c.port)), server_hostname=c.host)
    hdr = ("PATCH %s HTTP/1.1\r\nHost: %s\r\nCookie: %s\r\nTus-Resumable: 1.0.0\r\n"
           "Upload-Offset: %d\r\nContent-Type: application/offset+octet-stream\r\n"
           "Content-Length: %d\r\n\r\n" % (loc, c.host, c.cookie, first, 4 << 20))
    s.sendall(hdr.encode() + data[first:first + (3 << 19)])
    time.sleep(0.5)
    s.close()
    off = -1
    for _ in range(50):     # the server keeps what arrived once it sees the close
        time.sleep(0.2)
        st, off = c.head(loc)
        if st == 200 and off > first:
            break
    check(first < off <= first + (3 << 19), "interrupted PATCH kept %d of 1.5 MB" % (off - first))

    while off < n:
        r, _ = c.patch(loc, off, data[off:off + (4 << 20)])
        if r.status != 204:
            break
        off = int(r.getheader("Upload-Offset"))
    check(off == n and r.status == 204, "resume to the end (%d bytes)" % off)
    got = r.getheader("Drive-Content-Hash")
    check(got == want, "server content hash matches the local chunking (%s)" % (got or "")[:16])
    fid = r.getheader("Drive-File-Id")
    check(fid is not None, "file id %s" % fid)
    r, _ = c.req("HEAD", loc)
    check(r.status == 404, "finished upload is gone (HEAD -> %d)" % r.status)

    content = "/drive/v1/files/content?id=%s" % fid
    r, body = api.raw("GET", content)
    check(r.status == 200 and hashlib.sha256(body).digest() == hashlib.sha256(data).digest(),
          "download: 200, %d bytes, identical" % len(body))
    check(r.getheader("Drive-Content-Hash") == want, "download Drive-Content-Hash header")
    cd = r.getheader("Content-Disposition") or ""
    check(urllib.parse.quote(name, safe="") in cd or urllib.parse.quote(name) in cd,
          "Content-Disposition carries the name: %s" % cd)
    r, body = api.raw("GET", content, headers={"Range": "bytes=1000000-1999999"})
    check(r.status == 206 and body == data[1000000:2000000], "Range bytes=1000000-1999999 -> 206, exact")
    r, body = api.raw("GET", content, headers={"Range": "bytes=-100"})
    check(r.status == 206 and body == data[-100:], "suffix Range bytes=-100 -> 206, exact")
    files, _ = api.list_all("/")
    check(any(f["id"] == fid and f["size"] == n and f["content_hash"] == want for f in files),
          "listing has the file with size and content hash")

    # Client-computed hash: right one accepted, wrong one rejected.
    small = random.randbytes(100000)
    sb3 = b3_of(small, b3sum)
    loc2, _ = c.create("claimed-ok.bin", len(small), blake3=sb3)
    r, _ = c.patch(loc2, 0, small)
    check(r.status == 204 and r.getheader("Drive-Blake3") == sb3, "client blake3 verified -> 204")
    fid2 = r.getheader("Drive-File-Id")
    loc3, _ = c.create("claimed-bad.bin", len(small), blake3="0" * 64)
    r, _ = c.patch(loc3, 0, small)
    check(r.status == 460, "wrong client blake3 -> 460 (%d)" % r.status)

    _, r = c.create("empty-%d.bin" % os.getpid(), 0)
    fid3 = r.getheader("Drive-File-Id")
    e = api.post("files/get_metadata", {"id": fid3})
    check(e["size"] == 0 and e["content_hash"] == drivelib.EMPTY_HASH,
          "zero-length upload stored at creation")
    loc5, _ = c.create("terminated.bin", 1000)
    r, _ = c.req("DELETE", loc5)
    st, _ = c.head(loc5)
    check(r.status == 204 and st == 404, "termination: DELETE -> 204, then HEAD -> 404")

    for f in (fid, fid2, fid3):
        api.post("files/delete", {"id": f})
    try:
        api.post("files/get_metadata", {"id": fid})
        gone = False
    except drivelib.ApiError as e:
        gone = e.status == 404
    check(gone, "file deleted")
    print("%d passed, %d failed" % tuple(ok))
    return 1 if ok[1] else 0


# ---------------------------------------------------------------- load
def pct(v, p):
    if not v:
        return float("nan")
    v = sorted(v)
    return v[min(len(v) - 1, int(p / 100.0 * len(v)))]


def cmd_load(a):
    chunk, fsize = size(a.chunk), size(a.file)
    stop = time.time() + a.secs
    t_start = time.time() + a.warmup
    lock = threading.Lock()
    up = {"bytes": 0, "files": 0, "errors": 0, "patch_s": []}
    pool = random.randbytes(64 << 20)

    def uploader(i):
        c = Client(a.base, a.token)
        rnd = random.Random(i)
        while time.time() < stop:
            try:
                loc, _ = c.create("load-%d-%d.bin" % (os.getpid(), i), fsize)
                off = 0
                while off < fsize and time.time() < stop:
                    n = min(chunk, fsize - off)
                    o = rnd.randrange(0, len(pool) - n)
                    body = bytearray(pool[o:o + n])
                    body[:16] = os.urandom(16)      # no two chunks alike (dedup)
                    t0 = time.time()
                    r, d = c.patch(loc, off, bytes(body))
                    t1 = time.time()
                    if r.status != 204:
                        raise RuntimeError("PATCH %d %s" % (r.status, d[:100]))
                    off += n
                    if t0 >= t_start:
                        with lock:
                            up["bytes"] += n
                            up["patch_s"].append(t1 - t0)
                if off == fsize:
                    with lock:
                        up["files"] += 1
                else:
                    c.req("DELETE", loc)
            except Exception as e:
                with lock:
                    up["errors"] += 1
                print("uploader %d: %s" % (i, e), file=sys.stderr)
                c.conn = None
                time.sleep(0.5)

    probes = {p: [] for p in a.probe.split(",")}
    perr = {p: 0 for p in probes}

    def prober(path, k):
        c = Client(a.base, a.token)
        time.sleep(k * a.probe_every / a.probe_conns)
        while time.time() < stop:
            t0 = time.time()
            try:
                if a.probe_mode == "new":
                    c.connect()
                r, _ = c.req("GET", path, tus=False)
                ok = r.status == 200
            except Exception:
                ok = False
                c.conn = None
            t1 = time.time()
            if t0 >= t_start:
                with lock:
                    if ok:
                        probes[path].append(t1 - t0)
                    else:
                        perr[path] += 1
            time.sleep(max(0, a.probe_every - (t1 - t0)))

    th = [threading.Thread(target=uploader, args=(i,), daemon=True) for i in range(a.clients)]
    th += [threading.Thread(target=prober, args=(p, k), daemon=True)
           for p in probes for k in range(a.probe_conns)]
    for t in th:
        t.start()
    for t in th:
        t.join(a.secs + 120)
    dur = a.secs - a.warmup
    res = {"label": a.label, "clients": a.clients, "chunk": chunk, "file": fsize, "secs": dur,
           "mbps": up["bytes"] / dur / 1e6, "files": up["files"], "errors": up["errors"],
           "patch_p50": pct(up["patch_s"], 50), "patch_p99": pct(up["patch_s"], 99), "probes": {}}
    print("== %s: upload %.1f MB/s (%d clients, chunk %d MB), %d files, %d errors, PATCH p50 %.2fs p99 %.2fs"
          % (a.label, res["mbps"], a.clients, chunk >> 20, up["files"], up["errors"],
             res["patch_p50"], res["patch_p99"]))
    for p, v in probes.items():
        ms = [x * 1000 for x in v]
        d = {"n": len(ms), "err": perr[p], "p50": pct(ms, 50), "p90": pct(ms, 90),
             "p99": pct(ms, 99), "max": max(ms) if ms else float("nan")}
        res["probes"][p] = d
        print("   probe %-14s n=%4d err=%d  p50 %7.1f  p90 %7.1f  p99 %7.1f  max %7.1f ms"
              % (p, d["n"], d["err"], d["p50"], d["p90"], d["p99"], d["max"]))
    if a.json:
        with open(a.json, "w") as f:
            json.dump(res, f, indent=1)
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd", required=True)
    t = sp.add_parser("test")
    t.add_argument("base"); t.add_argument("token")
    t.add_argument("--b3sum"); t.add_argument("--size", default="11M")
    l = sp.add_parser("load")
    l.add_argument("base"); l.add_argument("token")
    l.add_argument("--label", default="run")
    l.add_argument("--clients", type=int, default=8)
    l.add_argument("--chunk", default="8M"); l.add_argument("--file", default="64M")
    l.add_argument("--secs", type=float, default=60); l.add_argument("--warmup", type=float, default=5)
    l.add_argument("--probe", default="/api/session,/,/api/health")
    l.add_argument("--probe-conns", type=int, default=4)
    l.add_argument("--probe-every", type=float, default=0.1)
    l.add_argument("--probe-mode", choices=("keep", "new"), default="keep")
    l.add_argument("--json")
    for x in (t, l):
        x.add_argument("--tls12-cipher", help="force TLS 1.2 with this OpenSSL cipher string, "
                       "e.g. ECDHE-RSA-CHACHA20-POLY1305 (default: TLS 1.3, which picks AES-GCM)")
    a = ap.parse_args()
    if a.tls12_cipher:
        CTX.maximum_version = ssl.TLSVersion.TLSv1_2
        CTX.set_ciphers(a.tls12_cipher)
    sys.exit(cmd_test(a) if a.cmd == "test" else cmd_load(a))


if __name__ == "__main__":
    main()
