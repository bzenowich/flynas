"""drivelib.py: shared helpers for the Drive CLI and tests (stdlib only).

- FastCDC chunking + BLAKE3 through ctypes on a host build of the server's
  own C sources (src/fastcdc, src/blake3), so the client cuts and hashes
  exactly like the server (docs/drive-api.md §9). Built on first use into
  $DRIVELIB_DIR (default $TMPDIR/drivelib), under the host build lock.
- Client: a /drive/v1 HTTP client (keep-alive, Bearer token or session
  cookie + CSRF), with the negotiated upload of §6.1.
"""
import ctypes, http.client, json, os, ssl, subprocess, threading, urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.normpath(os.path.join(HERE, "../../overlay/usr/local/flynas/src"))
MIN, AVG, MAX = 262144, 1048576, 4194304
EMPTY_HASH = "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"

_lib = None
_lib_lock = threading.Lock()


def lib():
    """The host libdrivehost.so (fastcdc + portable BLAKE3), built once."""
    global _lib
    with _lib_lock:
        if _lib:
            return _lib
        d = os.environ.get("DRIVELIB_DIR") or os.path.join(os.environ.get("TMPDIR", "/tmp"), "drivelib")
        os.makedirs(d, exist_ok=True)
        so = os.path.join(d, "libdrivehost.so")
        srcs = [os.path.join(SRC, "fastcdc", "fastcdc.c")] + [
            os.path.join(SRC, "blake3", f) for f in ("blake3.c", "blake3_dispatch.c", "blake3_portable.c")]
        if not os.path.exists(so) or any(os.path.getmtime(s) > os.path.getmtime(so) for s in srcs):
            cmd = ["cc", "-O3", "-fPIC", "-shared", "-w", "-DBLAKE3_NO_SSE2", "-DBLAKE3_NO_SSE41",
                   "-DBLAKE3_NO_AVX2", "-DBLAKE3_NO_AVX512", "-o", so + ".tmp"] + srcs
            lock = "/tmp/claude-1000/build.lock"
            if os.path.isdir(os.path.dirname(lock)):
                cmd = ["flock", lock] + cmd
            subprocess.run(cmd, check=True)
            os.replace(so + ".tmp", so)
        L = ctypes.CDLL(so)
        L.fastcdc_state_size.restype = ctypes.c_size_t
        L.fastcdc_update.restype = ctypes.c_size_t
        L.fastcdc_update.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t,
                                     ctypes.c_void_p, ctypes.c_size_t]
        L.fastcdc_finish.restype = ctypes.c_uint64
        L.fastcdc_init.argtypes = [ctypes.c_void_p]
        L.fastcdc_finish.argtypes = [ctypes.c_void_p]
        L.blake3_hasher_init.argtypes = [ctypes.c_void_p]
        L.blake3_hasher_update.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t]
        L.blake3_hasher_finalize.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
        _lib = L
        return L


class Hasher:
    SIZE = 2048     # >= sizeof(blake3_hasher) (1912)

    def __init__(self):
        self.h = ctypes.create_string_buffer(self.SIZE)
        lib().blake3_hasher_init(self.h)

    def update(self, data, addr=None):
        if addr is None:
            data = bytes(data)
            lib().blake3_hasher_update(self.h, data, len(data))
        else:
            lib().blake3_hasher_update(self.h, addr, data)

    def hexdigest(self):
        out = ctypes.create_string_buffer(32)
        lib().blake3_hasher_finalize(self.h, out, 32)
        return out.raw.hex()


def blake3_hex(data):
    h = Hasher()
    h.update(data)
    return h.hexdigest()


class Chunker:
    """Streaming FastCDC: feed(data) -> completed chunks [(hex, len)]."""

    def __init__(self):
        L = lib()
        self.st = ctypes.create_string_buffer(L.fastcdc_state_size())
        L.fastcdc_init(self.st)
        self.cuts = (ctypes.c_size_t * 64)()
        self.h = Hasher()
        self.cur = 0

    def feed(self, data):
        L, out, off, n = lib(), [], 0, len(data)
        if n == 0:
            return out
        buf = (ctypes.c_char * n).from_buffer_copy(data)
        base = ctypes.addressof(buf)
        while off < n:
            k = L.fastcdc_update(self.st, base + off, n - off, self.cuts, 1)
            if k == 1:
                e = self.cuts[0]
                self.h.update(e, base + off)
                out.append((self.h.hexdigest(), self.cur + e))
                self.h, self.cur = Hasher(), 0
                off += e
            else:
                self.h.update(n - off, base + off)
                self.cur += n - off
                off = n
        return out

    def finish(self):
        last = lib().fastcdc_finish(self.st)
        if last:
            return [(self.h.hexdigest(), last)]
        return []


def chunk_bytes(data):
    c = Chunker()
    return c.feed(data) + c.finish()


def chunk_file(path, piece=8 << 20):
    """[(hex, len)] of a file, streaming."""
    c, out = Chunker(), []
    with open(path, "rb") as f:
        while True:
            b = f.read(piece)
            if not b:
                break
            out += c.feed(b)
    return out + c.finish()


def pack_manifest(chunks):
    return b"".join(bytes.fromhex(h) + n.to_bytes(4, "little") for h, n in chunks)


def manifest_hash(chunks):
    return blake3_hex(pack_manifest(chunks))


# ------------------------------------------------------------------ HTTP
CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE


class ApiError(Exception):
    def __init__(self, status, body, headers=None):
        self.status, self.body, self.headers = status, body, headers or {}
        try:
            self.err = json.loads(body)["error"]
        except Exception:
            self.err = {"tag": None, "message": body[:200].decode("utf-8", "replace") if body else ""}
        self.tag = self.err.get("tag")
        super().__init__("%d %s: %s" % (status, self.tag, self.err.get("message")))


class Client:
    """One keep-alive connection; not thread-safe (make one per thread)."""

    def __init__(self, base, token=None, cookie=None, timeout=300):
        u = urllib.parse.urlsplit(base)
        self.plain = u.scheme == "http"
        self.host, self.port = u.hostname, u.port or (80 if self.plain else 443)
        self.token, self.cookie, self.csrf, self.timeout = token, cookie, None, timeout
        self.conn = None
        self.sent = 0           # request body bytes sent (upload accounting)
        if cookie and not token:
            self.csrf = self.get_json("/drive/v1/session").get("csrf")

    def clone(self):
        c = Client.__new__(Client)
        c.__dict__.update(self.__dict__)
        c.conn, c.sent = None, 0
        return c

    def connect(self):
        if self.conn:
            self.conn.close()
        if self.plain:
            self.conn = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
        else:
            self.conn = http.client.HTTPSConnection(self.host, self.port, context=CTX, timeout=self.timeout)
        return self.conn

    def headers(self, extra=None, auth=True):
        h = {}
        if auth and self.token:
            h["Authorization"] = "Bearer " + self.token
        elif auth and self.cookie:
            h["Cookie"] = "flynas_session=" + self.cookie
            if self.csrf:
                h["X-CSRF-Token"] = self.csrf
        h.update(extra or {})
        return h

    def raw(self, method, path, body=None, headers=None, auth=True, stream=False):
        """-> (response, data); data is None with stream=True (read r yourself)."""
        h = self.headers(headers, auth)
        for attempt in (0, 1):
            if not self.conn:
                self.connect()
            try:
                self.conn.request(method, path, body=body, headers=h)
                r = self.conn.getresponse()
                if body:
                    self.sent += len(body)
                if stream:
                    return r, None
                return r, r.read()
            except (http.client.HTTPException, ConnectionError, ssl.SSLError, OSError):
                self.conn.close()
                self.conn = None
                if attempt:
                    raise

    def post(self, ep, obj=None, ok=(200,)):
        body = json.dumps(obj if obj is not None else {}).encode()
        r, d = self.raw("POST", "/drive/v1/" + ep, body, {"Content-Type": "application/json"})
        if r.status not in ok:
            raise ApiError(r.status, d, dict(r.getheaders()))
        return json.loads(d) if d else {}

    def get_json(self, path):
        r, d = self.raw("GET", path)
        if r.status != 200:
            raise ApiError(r.status, d)
        return json.loads(d)

    # ---- convenience
    def meta(self, path):
        return self.post("files/get_metadata", {"path": path})

    def list_all(self, path, recursive=False):
        r = self.post("files/list", {"path": path, "recursive": recursive})
        out = list(r["entries"])
        while r["has_more"]:
            r = self.post("files/list/continue", {"cursor": r["cursor"]})
            out += r["entries"]
        return out, r["cursor"]

    def download(self, id=None, path=None, rev=None, headers=None):
        q = {"id": id} if id else {"path": path}
        if rev:
            q["rev"] = rev
        r, d = self.raw("GET", "/drive/v1/files/content?" + urllib.parse.urlencode(q), headers=headers)
        if r.status not in (200, 206):
            raise ApiError(r.status, d)
        return r, d

    def put_small(self, path, data, mode="add", autorename=False, mtime=None):
        q = {"path": path, "mode": mode, "autorename": "1" if autorename else "0"}
        if mtime is not None:
            q["mtime"] = str(mtime)
        r, d = self.raw("PUT", "/drive/v1/files/content?" + urllib.parse.urlencode(q), data,
                        {"Content-Type": "application/octet-stream"})
        if r.status != 200:
            raise ApiError(r.status, d)
        return json.loads(d)

    def upload(self, files, parallel=4, batch=1000):
        """Negotiated upload. files: [{"path", "src" (bytes or local path),
        "mtime", "mode", "autorename", optional "chunks"}]. Returns the finish
        results in order. Sends only the chunks the server asks for."""
        results = []
        for b in range(0, len(files), batch):
            part = files[b:b + batch]
            specs, srcs = [], {}
            for f in part:
                src = f["src"]
                ch = f.get("chunks") or (chunk_bytes(src) if isinstance(src, (bytes, bytearray))
                                         else chunk_file(src))
                specs.append({"path": f["path"], "size": sum(n for _, n in ch), "mtime": f.get("mtime"),
                              "chunks": [[h, n] for h, n in ch], "mode": f.get("mode", "add"),
                              "autorename": f.get("autorename", False), "if_rev": f.get("if_rev")})
                off = 0
                for h, n in ch:
                    srcs.setdefault(h, (src, off, n))
                    off += n
            st = self.post("upload/start", {"files": specs})
            uid, need = st["upload_id"], list(st["need"])
            self.put_chunks(uid, need, srcs, parallel)
            fin = self.post("upload/%s/finish" % uid, {})
            byidx = {x["index"]: x for x in fin["files"]}
            for x in st["files"]:
                if x["status"] != "ok":
                    results.append({"index": x["index"], "tag": "error", "error": x["error"]})
                else:
                    results.append(byidx.get(x["index"]))
        return results

    def put_chunks(self, uid, need, srcs, parallel):
        if not need:
            return
        lock, errs = threading.Lock(), []
        todo = list(need)

        def read(src, off, n):
            if isinstance(src, (bytes, bytearray)):
                return bytes(src[off:off + n])
            with open(src, "rb") as fh:
                fh.seek(off)
                return fh.read(n)

        def worker():
            c = self.clone()
            while True:
                with lock:
                    if not todo or errs:
                        break
                    h = todo.pop()
                data = read(*srcs[h])
                r, d = c.raw("PUT", "/drive/v1/upload/%s/chunk/%s" % (uid, h), data,
                             {"Content-Type": "application/octet-stream"})
                if r.status != 204:
                    with lock:
                        errs.append(ApiError(r.status, d))
            with lock:
                self.sent += c.sent

        th = [threading.Thread(target=worker) for _ in range(min(parallel, len(need)))]
        for t in th:
            t.start()
        for t in th:
            t.join()
        if errs:
            raise errs[0]
