#!/usr/bin/env python3
"""test_crash.py: Drive crash safety on h2dev (storage-design §10 phase 1
exit criteria).

  test_crash.py [--only race,kill,power,gc]

  kill   SIGKILL every nginx worker three times while negotiated, small
         and tus uploads run; the clients retry; then drive-fsck must
         report no errors and every acknowledged file must download
         intact.
  power  hard-reset the h2dev guest (QMP system_reset via bin/qmp, the
         guest loses RAM and unflushed writes) in the middle of the same
         workload; after the reboot: drive-fsck has no errors, every file
         whose commit was acknowledged before the cut is intact, an
         interrupted negotiated upload and an interrupted tus upload
         resume and complete.
  race   delete vs upload of the same chunks with a zero-grace sweeper:
         a session's chunks are pinned from upload/start to finish, held
         unswept chunks are offered as present, swept ones are needed
         again; then 35 s of two writers uploading/deleting files from a
         shared chunk pool while the sweeper runs back to back.
  gc     hard-reset the guest while the sweeper deletes thousands of
         unreferenced chunks; after the reboot: no errors (rows without
         files are garbage, never the reverse), live files intact,
         drive-fsck --fix leaves the store clean.

Runs as the throwaway user drive-apitest (its drive is wiped). Resets
h2dev: FlyNAS is down for the reboot (about a minute).
"""
import argparse, base64, http.client, os, random, subprocess, sys, threading, time, urllib.parse
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drivelib as dl
from drivelib import ApiError

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "../.."))
PORT = int(os.environ.get("DRIVE_PORT", "19447"))
BASE = "https://localhost:%d" % PORT
PASS = FAIL = 0


def check(cond, msg):
    global PASS, FAIL
    PASS, FAIL = PASS + bool(cond), FAIL + (not cond)
    print(("PASS " if cond else "FAIL ") + msg, flush=True)
    return cond


def log(msg):
    print("  " + msg, flush=True)


def remote(script, timeout=600):
    p = subprocess.run(["sh", os.path.join(HERE, "remote.sh"), "h2dev"], input=script, capture_output=True,
                       text=True, timeout=timeout)
    return p.stdout + p.stderr


def fsck(*args):
    p = subprocess.run([os.path.join(REPO, "bin/drive-fsck"), "h2dev"] + list(args), capture_output=True,
                       text=True, timeout=1800)
    out = p.stdout + p.stderr
    errs = garbage = None
    for line in out.splitlines():
        if " errors, " in line and line.startswith("drive-fsck:"):
            w = line.split()
            errs, garbage = int(w[1]), int(w[3])
    return p.returncode, errs, garbage, out


class Tunnel:
    def __init__(self):
        self.p = None

    def start(self):
        opts, target = ssh_env()
        self.stop()
        self.p = subprocess.Popen(["ssh"] + opts + ["-o", "ExitOnForwardFailure=yes", "-N", "-L",
                                                    "%d:localhost:443" % PORT, target],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(60):
            time.sleep(1)
            try:
                h = http.client.HTTPSConnection("localhost", PORT, context=dl.CTX, timeout=5)
                h.request("GET", "/drive/v1/")
                if h.getresponse().status < 500:
                    return True
            except Exception:
                pass
        return False

    def stop(self):
        if self.p:
            self.p.terminate()
            self.p.wait()
            self.p = None


def ssh_env():
    out = subprocess.run(["sh", "-c", '. "$REPO/bin/_common.sh"; printf "%s\\n%s\\n" "$VM_SSH_OPTS" "$VM_TARGET"'],
                         capture_output=True, text=True, env=dict(os.environ, REPO=REPO)).stdout.split("\n")
    return out[0].split(), out[1]


def session():
    return subprocess.run(["sh", os.path.join(HERE, "mksession.sh"), "h2dev"], capture_output=True, text=True,
                          env=dict(os.environ, DRIVE_USER="drive-apitest")).stdout.strip()


# ------------------------------------------------------------------ workload
class Work:
    """Upload threads that record what the server acknowledged."""

    def __init__(self, cookie, tag):
        self.cookie, self.tag = cookie, tag
        self.acked = []            # (id, path, content_hash)
        self.lock = threading.Lock()
        self.stop = threading.Event()
        self.errors = 0
        self.threads = []
        self.n = 0

    def ack(self, e):
        with self.lock:
            self.acked.append((e["id"], e["path"], e["content_hash"]))

    def next(self):
        with self.lock:
            self.n += 1
            return self.n

    def negotiated(self, k):
        c = dl.Client(BASE, cookie=self.cookie, timeout=20)
        while not self.stop.is_set():
            i = self.next()
            data = random.randbytes(random.choice((300000, 2 << 20, 5 << 20, 9 << 20)))
            ch = dl.chunk_bytes(data)
            for attempt in range(30):
                if self.stop.is_set():
                    return
                try:
                    r = c.upload([{"path": "/%s/n%d-%d.bin" % (self.tag, k, i), "src": data, "chunks": ch,
                                   "mode": "overwrite"}], parallel=3)[0]
                    if r and r.get("tag") == "ok":
                        self.ack(r["entry"])
                    break
                except Exception:
                    self.errors += 1
                    c.conn = None
                    time.sleep(0.5)

    def small(self):
        c = dl.Client(BASE, cookie=self.cookie, timeout=20)
        while not self.stop.is_set():
            i = self.next()
            for attempt in range(30):
                if self.stop.is_set():
                    return
                try:
                    e = c.put_small("/%s/small/s%d.txt" % (self.tag, i), random.randbytes(random.randint(1, 20000)),
                                    mode="overwrite")
                    self.ack(e)
                    break
                except Exception:
                    self.errors += 1
                    c.conn = None
                    time.sleep(0.5)

    def tus(self):
        while not self.stop.is_set():
            i = self.next()
            data = random.randbytes(random.choice((3 << 20, 7 << 20)))
            try:
                e = tus_upload(self.cookie, "%s-t%d.bin" % (self.tag, i), data, self.stop)
                if e:
                    self.ack(e)
            except Exception:
                self.errors += 1
                time.sleep(0.5)

    def start(self):
        fns = [lambda: self.negotiated(0), lambda: self.negotiated(1), self.small, self.tus]
        self.threads = [threading.Thread(target=f, daemon=True) for f in fns]
        for t in self.threads:
            t.start()

    def finish(self, wait=60):
        self.stop.set()
        for t in self.threads:
            t.join(wait)


def tus_upload(cookie, name, data, stop=None, resume=None):
    """tus upload with resume (HEAD) on errors; returns the entry-ish dict."""
    hdr = {"Cookie": "flynas_session=" + cookie, "Tus-Resumable": "1.0.0"}

    def conn():
        return http.client.HTTPSConnection("localhost", PORT, context=dl.CTX, timeout=20)

    h = conn()
    loc = resume
    if not loc:
        md = "filename " + base64.b64encode(name.encode()).decode()
        h.request("POST", "/drive/api/tus", headers=dict(hdr, **{"Upload-Length": str(len(data)), "Upload-Metadata": md}))
        r = h.getresponse()
        r.read()
        if r.status != 201:
            raise RuntimeError("tus create %d" % r.status)
        loc = urllib.parse.urlsplit(r.getheader("Location")).path
    off, piece = 0, 1 << 20
    for attempt in range(60):
        if stop is not None and stop.is_set():
            return None
        try:
            h.request("HEAD", loc, headers=hdr)
            r = h.getresponse()
            r.read()
            if r.status != 200:
                raise RuntimeError("tus HEAD %d" % r.status)
            off = int(r.getheader("Upload-Offset"))
            while off < len(data):
                body = data[off:off + piece]
                h.request("PATCH", loc, body=body, headers=dict(hdr, **{
                    "Upload-Offset": str(off), "Content-Type": "application/offset+octet-stream"}))
                r = h.getresponse()
                r.read()
                if r.status != 204:
                    raise RuntimeError("tus PATCH %d" % r.status)
                off = int(r.getheader("Upload-Offset"))
                if off == len(data):
                    return {"id": r.getheader("Drive-File-Id"), "path": "/" + name,
                            "content_hash": r.getheader("Drive-Content-Hash")}
            return None
        except Exception:
            h.close()
            time.sleep(0.5)
            h = conn()
    raise RuntimeError("tus: gave up")


def verify(c, acked, what):
    """Every acknowledged file is there (by id) with the same content."""
    bad = 0
    last = {}
    for nid, path, h in acked:
        last[nid] = (path, h)            # overwrite mode: the last ack per id wins
    for nid, (path, h) in last.items():
        try:
            e = c.post("files/get_metadata", {"id": nid})
            r, d = c.download(id=nid)
            got = dl.manifest_hash(dl.chunk_bytes(d))
            if e["content_hash"] != h or got != h:
                # a later, unacknowledged commit of the same path may have landed
                revs = [x["content_hash"] for x in c.post("files/list_revisions", {"id": nid})["entries"]]
                if h not in revs or got != e["content_hash"]:
                    bad += 1
                    log("lost/corrupt: %s %s" % (nid, path))
        except ApiError as ex:
            bad += 1
            log("missing: %s %s (%s)" % (nid, path, ex))
    return check(bad == 0, "%s: all %d acknowledged files intact" % (what, len(last)))


def wipe(c):
    es, _ = c.list_all("/")
    if es:
        c.post("files/delete_batch", {"entries": [{"id": e["id"]} for e in es]})
    c.post("files/empty_trash", {})


def sweep0(loops=1, secs=0, slow_ms=0):
    """Stage /tmp/drive-sweep0.lua on the guest: the sweeper with no grace
    period, `loops` times (or for `secs` seconds); run_sweep() runs it as www.
    slow_ms: sleep that long after each chunk unlink, so a power cut lands
    mid-sweep (same code path, just slower)."""
    return remote("""cat > /tmp/drive-sweep0.lua <<'LUA'
package.path = "/usr/local/flynas/lua/?.lua;" .. package.path
local s = require("drive.store")
local cfg = require("drive.config")
local slow = %d
if slow > 0 then
    local ffi, fsio = require("ffi"), require("drive.fsio")
    ffi.cdef("int poll(void *fds, unsigned long n, int timeout);")
    local unlink = fsio.unlink_chunk
    fsio.unlink_chunk = function(...)
        local ok, err = unlink(...)
        ffi.C.poll(nil, 0, slow)
        return ok, err
    end
end
local t, n, swept, loops, secs = os.time(), 0, 0, %d, %d
repeat
    local r, e = s.sweep(cfg.db, { grace_ms = 0, trash_days = 30, version_days = 30, max_versions = 100 })
    if not r then print(e) break end
    n, swept = n + 1, swept + r.chunks
until (secs > 0 and os.time() - t >= secs) or (secs == 0 and n >= loops)
print(swept .. " chunks swept in " .. n .. " sweeps, " .. (os.time() - t) .. " s")
LUA
""" % (slow_ms, loops, secs))


def run_sweep():
    return remote("su -m www -c '/usr/local/bin/luajit /tmp/drive-sweep0.lua'").strip()


def chunk_exists(h):
    return "yes" in remote("test -f /var/db/flynas-drive/chunks/%s/%s/%s && echo yes" % (h[:2], h[2:4], h))


def chunk_counts():
    out = remote("su -m www -c \"sqlite3 -cmd '.timeout 5000' /var/db/flynas-drive/drive.db "
                 "'SELECT count(*), sum(refs = 0) FROM chunks'\"").strip().split("|")
    try:
        return int(out[0]), int(out[1] or 0)
    except (ValueError, IndexError):
        return None, None


def boottime():
    out = remote("sysctl -n kern.boottime", timeout=60)
    return out.split("sec = ")[1].split(",")[0] if "sec = " in out else None


H2 = os.path.normpath(os.path.join(REPO, "../hammer2-raid6"))


def serial(cmds):
    """Type commands on the guest's serial console; returns what came back."""
    import socket
    so = socket.socket(socket.AF_UNIX)
    so.connect(os.path.join(H2, "run/serial.sock"))
    so.settimeout(0.5)
    out = b""
    for cmd, wait, until in cmds:
        for ch in cmd:
            so.send(ch.encode())
            time.sleep(0.03)
        end = time.time() + wait
        while time.time() < end and not (until and until.encode() in out[-4000:]):
            try:
                out += so.recv(65536)
            except socket.timeout:
                pass
    so.close()
    return out.decode(errors="replace")


def console_tail(n=4000):
    try:
        with open(os.path.join(H2, "logs/console.log"), "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - n))
            return f.read().decode(errors="replace")
    except OSError:
        return ""


def vm_wait(secs):
    return subprocess.run([os.path.join(REPO, "bin/vm"), "wait", str(secs)], capture_output=True, text=True,
                          timeout=secs + 60).returncode == 0


def power_cut():
    """QMP system_reset (the sandbox cannot see the host's QEMU pid, so not
    bin/vm reset), then wait for ssh; true when the guest really rebooted.
    The guest's root is UFS with soft updates: when the boot-time fsck -p
    gives up (single-user prompt), run fsck -y / over the serial console and
    reboot, as an operator would."""
    b0 = boottime()
    t = time.time()
    p = subprocess.run([os.path.join(H2, "bin/qmp"), "system_reset"], capture_output=True, text=True, timeout=60)
    time.sleep(5)
    up = False
    for _ in range(60):
        if vm_wait(10):
            up = True
            break
        if "Enter full pathname of shell" in console_tail():
            log("root fs needs a manual fsck (UFS soft updates): fsck -y / over serial, reboot")
            out = serial([("\r", 3, "# "), ("fsck -y / ; printf 'FS%sRC=%s\\n' CK $?\r", 600, "FSCKRC="), ("reboot\r", 5, None)])
            log("guest fsck: " + ("FILE SYSTEM MARKED CLEAN" if "MARKED CLEAN" in out else "?") +
                " " + out[out.rfind("FSCKRC="):][:8])
            time.sleep(10)
    b1 = boottime() if up else None
    log("qmp system_reset rc %d, ssh back after %.0f s, boottime %s -> %s" % (p.returncode, time.time() - t, b0, b1))
    return p.returncode == 0 and b0 is not None and b1 is not None and b0 != b1


# ------------------------------------------------------------------ scenarios
def t_kill(cookie, tun):
    c = dl.Client(BASE, cookie=cookie)
    w = Work(cookie, "kill")
    w.start()
    killed = 0
    for k in range(3):
        time.sleep(4)
        out = remote("P=$(pgrep -f 'openresty: worker' | tr '\\n' ' '); kill -9 $P; sleep 1; "
                     "echo \"$P\"; pgrep -f 'openresty: worker' | tr '\\n' ' '").strip().split("\n")
        before, after = set(out[0].split()), set(out[-1].split()) if len(out) > 1 else set()
        killed += len(before) if before and not (before & after) else 0
        log("round %d: SIGKILL workers %s -> new %s" % (k + 1, sorted(before), sorted(after)))
    check(killed >= 6, "nginx workers were really killed (%d kills)" % killed)
    time.sleep(6)
    w.finish()
    log("%d files acknowledged, %d client-side retries" % (len(w.acked), w.errors))
    check(len(w.acked) > 5, "uploads went on across worker kills")
    rc, errs, garbage, out = fsck()
    check(errs == 0, "kill: drive-fsck reports no errors (%s garbage)" % garbage)
    if errs:
        print(out)
    verify(c, w.acked, "kill")
    # a torn tus state file (what a power cut left behind once): the upload
    # restarts at the end of its last stored chunk and completes
    data = random.randbytes(9 << 20)
    hdr = {"Cookie": "flynas_session=" + cookie, "Tus-Resumable": "1.0.0"}
    h = http.client.HTTPSConnection("localhost", PORT, context=dl.CTX, timeout=30)
    h.request("POST", "/drive/api/tus", headers=dict(hdr, **{"Upload-Length": str(len(data)),
              "Upload-Metadata": "filename " + base64.b64encode(b"torn.bin").decode()}))
    r = h.getresponse(); r.read()
    loc = urllib.parse.urlsplit(r.getheader("Location")).path
    h.request("PATCH", loc, body=data[:6000000], headers=dict(hdr, **{
        "Upload-Offset": "0", "Content-Type": "application/offset+octet-stream"}))
    r = h.getresponse(); r.read()
    tid = loc.rsplit("/", 1)[1]
    out = remote("R=$(sed -n 's/^ *root *= *//p' /usr/local/flynas/conf/drive.conf); R=${R:-/var/db/flynas-drive}; "
                 ": > $R/tmp/%s.st; awk '{s+=$2} END {print s+0}' $R/tmp/%s.lst" % (tid, tid)).strip()
    h.request("HEAD", loc, headers=hdr)
    r = h.getresponse(); r.read()
    check(r.status == 200 and r.getheader("Upload-Offset") == out,
          "torn tus state file: HEAD restarts at the last stored chunk (%s, offset %s, listed %s)"
          % (r.status, r.getheader("Upload-Offset"), out))
    try:
        e = tus_upload(cookie, "torn.bin", data, resume=loc)
        check(c.download(id=e["id"])[1] == data, "torn tus state file: the upload resumes and completes")
    except Exception as ex:
        check(False, "torn tus resume: %r" % ex)


def t_power(cookie, tun):
    c = dl.Client(BASE, cookie=cookie)
    # an upload session left half done, to resume after the cut
    big = random.randbytes(12 << 20)
    ch = dl.chunk_bytes(big)
    st = c.post("upload/start", {"files": [{"path": "/power/resume.bin", "size": len(big),
                                             "chunks": [list(x) for x in ch]}]})
    off, srcs = 0, {}
    for h, n in ch:
        srcs[h] = (big, off, n)
        off += n
    c.put_chunks(st["upload_id"], st["need"][:len(st["need"]) // 2], srcs, 2)
    # a tus upload left half done
    tdata = random.randbytes(6 << 20)
    h = http.client.HTTPSConnection("localhost", PORT, context=dl.CTX, timeout=20)
    hdr = {"Cookie": "flynas_session=" + cookie, "Tus-Resumable": "1.0.0"}
    h.request("POST", "/drive/api/tus", headers=dict(hdr, **{"Upload-Length": str(len(tdata)),
              "Upload-Metadata": "filename " + base64.b64encode(b"power-tus.bin").decode()}))
    r = h.getresponse(); r.read()
    tloc = urllib.parse.urlsplit(r.getheader("Location")).path
    h.request("PATCH", tloc, body=tdata[:2500000], headers=dict(hdr, **{
        "Upload-Offset": "0", "Content-Type": "application/offset+octet-stream"}))
    r = h.getresponse(); r.read()
    check(r.status == 204, "tus: 2.5 MB of 6 MB sent before the cut")
    w = Work(cookie, "power")
    w.start()
    time.sleep(8)
    log("power cut with %d files acknowledged" % len(w.acked))
    ok = power_cut()
    w.finish(5)
    acked = list(w.acked)
    check(ok, "guest rebooted")
    check(tun.start(), "FlyNAS answers after the reboot")
    cookie2 = cookie
    c = dl.Client(BASE, cookie=cookie2)
    rc, errs, garbage, out = fsck()
    check(errs == 0, "power: drive-fsck reports no errors (%s garbage)" % garbage)
    if errs:
        print(out)
    verify(c, acked, "power")
    # resume the negotiated upload: the session survived (it was committed)
    try:
        s = c.get_json("/drive/v1/upload/" + st["upload_id"])
        c.put_chunks(st["upload_id"], s["need"], srcs, 2)
        fin = c.post("upload/%s/finish" % st["upload_id"], {})
        e = fin["files"][0]["entry"]
        r, d = c.download(id=e["id"])
        check(d == big, "interrupted negotiated upload resumed after the cut (%d chunks were still needed)" % len(s["need"]))
    except ApiError as ex:
        check(False, "resume negotiated upload: %s" % ex)
    try:
        e = tus_upload(cookie2, "power-tus.bin", tdata, resume=tloc)
        r, d = c.download(id=e["id"])
        check(d == tdata, "interrupted tus upload resumed after the cut")
    except Exception as ex:
        check(False, "resume tus upload: %r" % ex)
    rc, errs, garbage, out = fsck()
    check(errs == 0, "power: still no errors after the resumes")


def t_gc(cookie, tun):
    c = dl.Client(BASE, cookie=cookie)
    keep = []
    for i in range(5):
        data = random.randbytes(3 << 20)
        keep.append(c.upload([{"path": "/gc/keep%d.bin" % i, "src": data}])[0]["entry"])
    files = [{"path": "/gc/junk/f%05d" % i, "src": random.randbytes(random.randint(100, 6000))} for i in range(6000)]
    t = time.time()
    c.upload(files)
    for i in range(20):
        c.upload([{"path": "/gc/junk/big%d" % i, "src": random.randbytes(2 << 20)}])
    c.post("files/delete", {"path": "/gc/junk"})
    c.post("files/empty_trash", {})
    total, unref = chunk_counts()
    log("garbage: %s unreferenced of %s chunk rows (made in %.0f s)" % (unref, total, time.time() - t))
    sweep0(slow_ms=1)
    # start the sweep and cut the power while it runs (~1 ms per chunk)
    opts, target = ssh_env()
    sw = subprocess.Popen(["ssh"] + opts + [target, "sh -c 'su -m www -c \"/usr/local/bin/luajit /tmp/drive-sweep0.lua\"'"],
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    time.sleep(float(os.environ.get("GC_CUT_DELAY", "3")))
    ok = power_cut()
    try:   # slirp keeps the dead guest's connection open: don't wait long
        out = sw.communicate(timeout=5)[0]
    except subprocess.TimeoutExpired:
        sw.kill()
        out = sw.communicate()[0]
    log("sweeper output before the cut: %r" % out.strip()[:200])
    check(ok and tun.start(), "guest rebooted, FlyNAS answers")
    total2, unref2 = chunk_counts()
    log("after the cut: %s unreferenced of %s chunk rows" % (unref2, total2))
    partial = ("chunks swept" not in out and unref2 is not None and unref is not None
               and 0 < unref2 < unref)
    if not partial:
        log("note: the cut did not land mid-sweep (try GC_CUT_DELAY); checks still apply")
    check(partial, "cut landed mid-sweep (%s of %s unreferenced rows left)" % (unref2, unref))
    rc, errs, garbage, out = fsck()
    check(errs == 0, "gc: drive-fsck reports no errors (%s garbage)" % garbage)
    if errs:
        print(out)
    for e in keep:
        r, d = c.download(id=e["id"])
        if not check(dl.manifest_hash(dl.chunk_bytes(d)) == e["content_hash"], "live file %s intact" % e["path"]):
            break
    rc, errs, garbage, out = fsck("--fix", "--grace", "0")
    log(out.strip().splitlines()[-1] if out.strip() else "")
    rc, errs, garbage, out = fsck()
    check(errs == 0 and garbage == 0, "after drive-fsck --fix: clean, no garbage")


def t_race(cookie, tun):
    """Delete vs upload of the same chunks, with a zero-grace sweeper."""
    c = dl.Client(BASE, cookie=cookie)
    sweep0()
    # 1. start pins: Y's chunks are unreferenced (Y deleted, trash emptied)
    #    while an open session for X lists them as present; a sweep must
    #    skip them and X's finish must succeed.
    data = random.randbytes(3 << 20)
    ch = dl.chunk_bytes(data)
    c.upload([{"path": "/race/y.bin", "src": data}])
    st = c.post("upload/start", {"files": [{"path": "/race/x.bin", "size": len(data), "chunks": [list(x) for x in ch]}]})
    check(st["need"] == [], "start: chunks of a live file are not needed")
    c.post("files/delete", {"path": "/race/y.bin"})
    c.post("files/empty_trash", {})
    log("sweep: " + run_sweep())
    check(all(chunk_exists(h) for h, _ in ch), "sweep skipped the chunks pinned by the open session")
    fin = c.post("upload/%s/finish" % st["upload_id"], {})["files"][0]
    ok = fin.get("tag") == "ok"
    check(ok and c.download(id=fin["entry"]["id"])[1] == data, "finish after delete + sweep: ok, content intact")
    # 2. delete first: unreferenced chunks the user holds are still offered
    #    as present (no re-upload) and pinned from then on.
    c.post("files/delete", {"path": "/race/x.bin"})
    c.post("files/empty_trash", {})
    st = c.post("upload/start", {"files": [{"path": "/race/x2.bin", "size": len(data), "chunks": [list(x) for x in ch]}]})
    check(st["need"] == [], "start after delete: held, unswept chunks are not needed")
    log("sweep: " + run_sweep())
    fin = c.post("upload/%s/finish" % st["upload_id"], {})["files"][0]
    check(fin.get("tag") == "ok" and c.download(id=fin["entry"]["id"])[1] == data, "finish: ok, content intact")
    # 3. swept first: once the files are gone the chunks are needed again
    c.post("files/delete", {"path": "/race/x2.bin"})
    c.post("files/empty_trash", {})
    log("sweep: " + run_sweep())
    check(not any(chunk_exists(h) for h, _ in ch), "unpinned unreferenced chunks swept")
    st = c.post("upload/start", {"files": [{"path": "/race/x3.bin", "size": len(data), "chunks": [list(x) for x in ch]}]})
    check(sorted(st["need"]) == sorted(set(h for h, _ in ch)), "start after the sweep: every chunk needed again")
    # 4. stress: two writers upload and delete files sharing a pool of
    #    chunks while the sweeper runs back to back with no grace.
    pool = [random.randbytes(random.choice((300000, 1 << 20))) for _ in range(12)]
    sweep0(secs=40)
    opts, target = ssh_env()
    sw = subprocess.Popen(["ssh"] + opts + [target, "sh -c 'su -m www -c \"/usr/local/bin/luajit /tmp/drive-sweep0.lua\"'"],
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    live, lock, stop = {}, threading.Lock(), time.time() + 35
    stats = {"up": 0, "del": 0, "miss": 0, "err": 0, "busy": 0}

    def retry(fn, *args, **kw):
        """Retry 503 (the store write-locked by the back-to-back sweeper), as
        drive-api.md §12 tells clients to."""
        for attempt in range(30):
            try:
                return fn(*args, **kw)
            except ApiError as ex:
                if ex.status != 503 or attempt == 29:
                    raise
                stats["busy"] += 1
                time.sleep(0.2)

    def writer(k):
        cl = dl.Client(BASE, cookie=cookie, timeout=30)
        r = random.Random(k)
        i = 0
        while time.time() < stop:
            i += 1
            if r.random() < 0.6 or not live:
                parts = r.sample(pool, r.randint(1, 3))
                d = b"".join(parts)
                try:
                    res = retry(cl.upload, [{"path": "/race/s/w%d-%d" % (k, i), "src": d}], parallel=2)[0]
                except ApiError as ex:
                    stats["err"] += 1
                    log("upload error %s" % ex)
                    continue
                if res.get("tag") == "ok":
                    with lock:
                        live[res["entry"]["id"]] = d
                    stats["up"] += 1
                elif res.get("error", {}).get("tag") == "missing_chunks":
                    stats["miss"] += 1      # a chunk swept although the session pinned it
                else:
                    stats["err"] += 1
                    log("finish: %r" % res)
            else:
                with lock:
                    nid = r.choice(list(live))
                    live.pop(nid)
                try:
                    retry(cl.post, "files/delete", {"id": nid})
                    retry(cl.post, "files/empty_trash", {})
                except ApiError as ex:
                    stats["err"] += 1
                    log("delete error %s" % ex)
                    continue
                stats["del"] += 1

    th = [threading.Thread(target=writer, args=(k,)) for k in range(2)]
    for t in th:
        t.start()
    for t in th:
        t.join()
    log("sweeper: " + sw.communicate(timeout=120)[0].strip())
    log("stress: %(up)d uploads, %(del)d deletes, %(miss)d missing_chunks finishes, %(err)d errors, "
        "%(busy)d 503 retries" % stats)
    check(stats["err"] == 0 and stats["miss"] == 0 and stats["up"] > 10, "stress: no errors, no missing chunks")
    bad = sum(1 for nid, d in live.items() if c.download(id=nid)[1] != d)
    check(bad == 0, "stress: all %d live files intact" % len(live))
    rc, errs, garbage, out = fsck()
    check(errs == 0, "race: drive-fsck reports no errors (%s garbage)" % garbage)
    if errs:
        print(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="race,kill,power,gc")
    a = ap.parse_args()
    tun = Tunnel()
    if not tun.start():
        sys.exit("no tunnel to h2dev")
    cookie = session()
    try:
        c = dl.Client(BASE, cookie=cookie)
        wipe(c)
        for name in a.only.split(","):
            print("== " + name, flush=True)
            {"kill": t_kill, "power": t_power, "gc": t_gc, "race": t_race}[name](cookie, tun)
            wipe(dl.Client(BASE, cookie=cookie))
    finally:
        subprocess.run(["sh", os.path.join(HERE, "mksession.sh"), "h2dev", "del", cookie], capture_output=True)
        remote("rm -f /tmp/drive-sweep0.lua")
        tun.stop()
    print("%d passed, %d failed" % (PASS, FAIL))
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
